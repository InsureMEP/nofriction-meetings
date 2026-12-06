import AVFoundation
import Foundation
import Observation
import UserNotifications
import WatchKit

/// Always on on the watch (docs/AUTO_RECORDING.md §8.1): an `AVAudioEngine`
/// input tap writing `AVAudioFile`s in the watch format (AAC, mono, 16 kHz,
/// 32 kbit/s), a new file every 5 minutes without stopping the engine
/// (watchOS doesn't let an app start recording from the background, so the
/// microphone never stops between parts). Each closed part goes to the
/// iPhone at once, while listening continues; the iPhone transcribes it.
/// Parts are deleted only after the iPhone's ack (`WatchTransferQueue`).
///
/// Start only in the foreground (the Always on row, the complication, a
/// notification tap). A call or Siri, battery under 15%, more than 24 hours
/// waiting for the iPhone or under 500 MB free, and quiet hours stop it with
/// a message, a haptic and a notification; starting again needs a tap.
@MainActor
@Observable
final class AlwaysOnRecorder {
    private(set) var machine = AlwaysOnStateMachine()
    /// Why it stopped, or why it couldn't start (shown until dismissed)
    private(set) var notice: String?
    /// The latest mark, for its brief confirmation
    private(set) var lastMark: WatchMarker?
    /// Listening with the Discreet display (§8.1: Discreet works as it does
    /// for recordings; the remembered Discreet choice at the start)
    private(set) var discreet = false

    private let store: WatchRecordingStore
    private let queue: WatchTransferQueue
    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private let writer = AlwaysOnPartWriter()
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var starting = false

    /// Injectable for tests and the spike
    @ObservationIgnored var clock: () -> Date = Date.init
    @ObservationIgnored var timeZone: () -> TimeZone = { .current }
    /// 0…1; nil when unknown
    @ObservationIgnored var battery: () -> Float? = {
        let level = WKInterfaceDevice.current().batteryLevel
        return level >= 0 ? level : nil
    }
    @ObservationIgnored var freeBytes: () -> Int64? = {
        let attributes = try? FileManager.default.attributesOfFileSystem(forPath: URL.applicationSupportDirectory.path(percentEncoded: false))
        return (attributes?[.systemFreeSize] as? NSNumber)?.int64Value
    }
    /// The iPhone's quiet hours (application context)
    @ObservationIgnored var quietHours: () -> String = { QuietHours.off }
    /// The microphone permission, and the microphone writing parts from the
    /// session's first part file (nil: the engine and its tap). Tests replace them.
    @ObservationIgnored var requestMicrophone: () async -> Bool = { await AVAudioApplication.requestRecordPermission() }
    @ObservationIgnored var startMicrophone: ((_ session: UUID, _ url: URL) throws -> Void)?
    /// Every closed part (the §13.1 spike logs them)
    @ObservationIgnored var onPartClosed: ((AlwaysOnStateMachine.ClosedPart, Double) -> Void)?
    /// Listening started or stopped (the complication's state)
    @ObservationIgnored var onChange: (() -> Void)?
    /// Every periodic check while it listens (Today's start haptic)
    @ObservationIgnored var onTick: (() -> Void)?
    /// How often battery, storage and quiet hours are checked
    static let tickInterval: Duration = .seconds(5)

    init(store: WatchRecordingStore, queue: WatchTransferQueue) {
        self.store = store
        self.queue = queue
    }

    var isListening: Bool { machine.isListening }
    var elapsed: TimeInterval { machine.elapsed(at: clock()) }

    // MARK: Start and stop

    /// Turn on (in the foreground only). False with `notice` saying why not.
    @discardableResult
    func start(discreet: Bool = DiscreetSetting.isOn()) async -> Bool {
        guard !machine.isListening, !starting else { return machine.isListening }
        starting = true
        defer { starting = false }
        notice = nil
        self.discreet = discreet
        let now = clock()
        if (try? QuietHours.contains(quietHours(), now: now, timeZone: timeZone())) == true {
            notice = "It's quiet hours. Always on doesn't listen until they're over."
            return false
        }
        if let reason = AlwaysOnStateMachine.stopReason(battery: battery(), freeBytes: freeBytes(),
                                                        waitingSeconds: store.alwaysOnWaitingSeconds, inQuietHours: false) {
            notice = reason.message
            return false
        }
        guard await requestMicrophone() else {
            notice = "Microphone access is off. Turn it on in the Watch app on your iPhone → Privacy → Microphone."
            WatchHaptics.play(.failure, discreet: discreet)
            return false
        }
        let session = UUID()
        let url = store.beginAlwaysOn(session: session, startedAt: now)
        do {
            if let startMicrophone {
                try startMicrophone(session, url)
            } else {
                try startEngine(session: session, url: url)
            }
            try machine.start(session: session, at: now)
        } catch {
            engine?.stop()
            engine = nil
            _ = writer.finish()
            store.discardAlwaysOn(session)
            try? AVAudioSession.sharedInstance().setActive(false)
            machine.reset()
            notice = "Always on couldn't start. \(error.localizedDescription)"
            WatchHaptics.play(.failure, discreet: discreet)
            return false
        }
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = true
        observe()
        startTicking()
        lastMark = nil
        WatchHaptics.play(.start, discreet: discreet)
        onChange?()
        return true
    }

    private func startEngine(session: UUID, url: URL) throws {
        let audio = AVAudioSession.sharedInstance()
        try audio.setCategory(.record, mode: .default, options: [])
        try audio.setActive(true)
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        try writer.begin(directory: store.directory, session: session, url: url, inputFormat: format,
                         partSeconds: AlwaysOnStateMachine.partSeconds)
        let writer = self.writer
        input.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            // The audio thread: write, and on a rotation tell the main actor
            if writer.write(buffer) {
                Task { @MainActor in self?.drainClosedParts() }
            }
        }
        engine.prepare()
        try engine.start()
        self.engine = engine
    }

    /// Every stop: Turn off, a call, battery, storage, quiet hours. The part
    /// being written is closed as the session's last and sent.
    func stop(_ reason: AlwaysOnStateMachine.StopReason) {
        guard machine.isListening else { return }
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        // Rotations the main actor hasn't seen yet, then the open part
        drainClosedParts()
        let frames = writer.finish()
        let now = clock()
        if let part = try? machine.stop(reason, at: now) {
            let seconds = frames.map { Double($0) / WatchTransfer.sampleRate }
            store.closeAlwaysOnPart(part, duration: seconds)
            onPartClosed?(part, seconds ?? 0)
        }
        queue.sendPending()
        tickTask?.cancel()
        tickTask = nil
        removeObservers()
        WKInterfaceDevice.current().isBatteryMonitoringEnabled = false
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        lastMark = nil
        if reason == .user {
            notice = nil
            WatchHaptics.play(.stop, discreet: discreet)
        } else {
            notice = reason.message
            WatchHaptics.play(.interrupted, discreet: discreet)
            AlwaysOnNotifier.stopped(reason)
            if reason == .quietHours, let end = QuietHours.nextEnd(quietHours(), after: now, timeZone: timeZone()) {
                AlwaysOnNotifier.quietHoursOver(at: end)
            }
        }
        machine.reset()
        discreet = false
        onChange?()
    }

    /// At launch: a run watchOS ended is closed and its parts sent; Always
    /// on is off until tapped (§15).
    func recoverAtLaunch() {
        if store.recoverAlwaysOn(appVersion: WatchRecorder.appVersion, audioLength: WatchRecorder.audioLength(of:)) > 0 {
            notice = AlwaysOnStateMachine.StopReason.endedBySystem.message
        }
    }

    func dismissNotice() { notice = nil }

    /// Mark this moment (into the part being written).
    @discardableResult
    func mark(_ kind: MarkerKind = .default) -> WatchMarker? {
        guard let marker = machine.mark(kind, at: clock()) else { return nil }
        lastMark = marker
        WatchHaptics.play(.mark, discreet: discreet)
        return marker
    }

    /// The periodic check: battery, storage, quiet hours.
    func tick() {
        guard machine.isListening else { return }
        onTick?()
        let now = clock()
        let quiet = (try? QuietHours.contains(quietHours(), now: now, timeZone: timeZone())) == true
        if let reason = AlwaysOnStateMachine.stopReason(battery: battery(), freeBytes: freeBytes(),
                                                        waitingSeconds: store.alwaysOnWaitingSeconds, inQuietHours: quiet) {
            stop(reason)
        }
    }

    // MARK: Internals

    /// Parts the writer closed on the audio thread, in order: each one is
    /// recorded and queued for the iPhone at once.
    private func drainClosedParts() {
        for closed in writer.takeClosed() {
            guard machine.seq == closed.seq, let part = try? machine.rotate(at: closed.at) else { continue }
            let seconds = Double(closed.frames) / WatchTransfer.sampleRate
            store.closeAlwaysOnPart(part, duration: seconds)
            onPartClosed?(part, seconds)
        }
        queue.sendPending()
    }

    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.tickInterval)
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    private func observe() {
        removeObservers()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let began = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:)) == .began
            MainActor.assumeIsolated { if began { self?.stop(.interruption) } }
        })
        // The input changed under the engine (it stops): start it again, or
        // stop like an interruption if watchOS refuses
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.machine.isListening, let engine = self.engine, !engine.isRunning else { return }
                do { try engine.start() } catch { self.stop(.interruption) }
            }
        })
    }

    private func removeObservers() {
        for o in observers { NotificationCenter.default.removeObserver(o) }
        observers = []
    }
}

/// Writes the input tap's buffers into rotating part files, on the audio
/// thread. A rotation closes the file and opens the next at once (no buffer
/// is dropped between parts); the main actor collects the closed parts with
/// `takeClosed()`.
final class AlwaysOnPartWriter: @unchecked Sendable {
    struct Closed: Equatable {
        var seq: Int
        var frames: AVAudioFramePosition
        var at: Date
    }

    private let lock = NSLock()
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: WatchTransfer.sampleRate,
                                       channels: AVAudioChannelCount(WatchTransfer.channels), interleaved: false)!
    private var directory: URL?
    private var session: UUID?
    private var seq = 0
    private var file: AVAudioFile?
    private var converter: AVAudioConverter?
    private var frames: AVAudioFramePosition = 0
    private var partFrames: AVAudioFramePosition = .max
    private var closed: [Closed] = []

    static func settings() -> [String: Any] {
        [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: WatchTransfer.sampleRate,
            AVNumberOfChannelsKey: WatchTransfer.channels,
            AVEncoderBitRateKey: WatchTransfer.bitRate,
        ]
    }

    func begin(directory: URL, session: UUID, url: URL, inputFormat: AVAudioFormat, partSeconds: TimeInterval) throws {
        lock.lock()
        defer { lock.unlock() }
        self.directory = directory
        self.session = session
        seq = 0
        closed = []
        frames = 0
        partFrames = AVAudioFramePosition(partSeconds * WatchTransfer.sampleRate)
        converter = AVAudioConverter(from: inputFormat, to: target)
        file = try AVAudioFile(forWriting: url, settings: Self.settings(), commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    /// One input buffer. True when a part was closed (the main actor should collect it).
    func write(_ buffer: AVAudioPCMBuffer) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard file != nil, let out = convert(buffer) else { return false }
        try? file?.write(from: out)
        frames += AVAudioFramePosition(out.frameLength)
        guard frames >= partFrames, let directory, let session else { return false }
        // Rotate: the next file opens before the next buffer arrives
        closed.append(Closed(seq: seq, frames: frames, at: Date()))
        file = nil
        seq += 1
        frames = 0
        file = try? AVAudioFile(forWriting: directory.appending(path: WatchRecordingStore.partName(session, seq)),
                                settings: Self.settings(), commonFormat: .pcmFormatFloat32, interleaved: false)
        return true
    }

    func takeClosed() -> [Closed] {
        lock.lock()
        defer { lock.unlock() }
        let out = closed
        closed = []
        return out
    }

    /// Close the part being written; its frames (nil when nothing was open).
    func finish() -> AVAudioFramePosition? {
        lock.lock()
        defer { lock.unlock() }
        guard file != nil else { return nil }
        file = nil
        converter = nil
        let written = frames
        frames = 0
        return written
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        if buffer.format.sampleRate == target.sampleRate, buffer.format.channelCount == target.channelCount,
           buffer.format.commonFormat == target.commonFormat {
            return buffer
        }
        guard let converter else { return nil }
        let ratio = target.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 16
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if fed {
                status.pointee = .noDataNow
                return nil
            }
            fed = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil && out.frameLength > 0 ? out : nil
    }
}

/// Always on's notifications on the watch: why it stopped, and the end of
/// quiet hours. Only when notification permission is already granted (asked
/// in context, §8.5). No titles or text.
@MainActor
enum AlwaysOnNotifier {
    nonisolated static let category = "WATCH_ALWAYS_ON"
    nonisolated static let stoppedID = "watch-always-on-stopped"
    nonisolated static let quietOverID = "watch-always-on-quiet-over"

    static func stopped(_ reason: AlwaysOnStateMachine.StopReason) {
        post(id: stoppedID, title: "Always on stopped", body: reason.message, at: nil)
    }

    static func quietHoursOver(at date: Date) {
        post(id: quietOverID, title: "Quiet hours are over", body: "Tap to turn Always on back on.", at: date)
    }

    private static func post(id: String, title: String, body: String, at: Date?) {
        Task {
            let center = UNUserNotificationCenter.current()
            let status = await center.notificationSettings().authorizationStatus
            guard status == .authorized || status == .provisional else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.categoryIdentifier = category
            content.sound = .default
            let trigger = at.map { UNTimeIntervalNotificationTrigger(timeInterval: max(1, $0.timeIntervalSinceNow), repeats: false) }
            try? await center.add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
        }
    }
}
