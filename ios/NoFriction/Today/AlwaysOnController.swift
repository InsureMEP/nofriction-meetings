import AVFoundation
import Foundation
import Observation
import SwiftData
import UIKit
import UserNotifications

/// The microphone as Always on uses it (`AudioCapture` live; a fake in tests).
protocol AlwaysOnCapturing: AnyObject {
    var inputFormat: AVAudioFormat { get }
    var level: Float { get }
    func startListening(parts: PartWriter) throws
    func resumeParts(_ writer: PartWriter)
    func rotatePart()
    func stopParts()
    @discardableResult func swapHandler(_ new: (@Sendable (AVAudioPCMBuffer) -> Void)?) -> Double
    func restartEngine() throws
    func stop()
}

extension AudioCapture: AlwaysOnCapturing {}

/// Always on on iPhone and iPad (docs/AUTO_RECORDING.md §5.5, §7.5): the
/// microphone stays on, everything said is transcribed on the device as it
/// is said (Apple speech), and each conversation becomes an ordinary
/// Personal recording in the **Always on** notebook.
///
/// - One `AudioCapture` engine writes rotating 5-minute part files (the
///   watch's format) to `Storage.audio/always-on/<session>/p<N>.m4a` and
///   feeds the transcriber. A new transcriber session starts per
///   conversation, so memory stays bounded over a day.
/// - `ConversationClock` (the rules shared with the Mac) opens a
///   conversation at the first kept line and finishes it 10 minutes after
///   the last. Nothing is stored while nobody speaks: no row, no line, no
///   audio (parts nobody spoke in are deleted).
/// - A conversation's audio is its whole parts, listed in `audioPartsJSON`
///   while it is open and joined into one file when it finishes. Its lines'
///   `audioOffset`s are joined-file seconds, so Delete and Strike silence
///   exactly.
/// - A recording start takes the running engine (`yieldForRecording`) and
///   gives it back at stop. iOS doesn't let the app start the microphone
///   from the background, so an interruption that can't resume, low
///   battery, low storage and quiet hours stop it with a notification and
///   one tap to start again.
///
/// Logs and notifications never carry transcript text.
@MainActor
@Observable
final class AlwaysOnController {
    enum StopReason: Equatable, Sendable {
        case owner, interruption, battery, disk, quietHours
        case failed(String)

        var label: String {
            switch self {
            case .owner: "Off"
            case .interruption: "Stopped for a call"
            case .battery: "Stopped: battery low"
            case .disk: "Stopped: storage almost full"
            case .quietHours: "Off for quiet hours"
            case .failed(let why): "Stopped: \(why)"
            }
        }
    }

    enum Status: Equatable, Sendable {
        case off
        case starting
        case listening
        /// A recording has the microphone; Always on carries on after it
        case yielded
        case stopped(StopReason)
    }

    enum AlwaysOnError: LocalizedError, Equatable {
        case noticeRequired, micDenied, quietHours
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .noticeRequired: "Accept the Always on notice in noFriction first."
            case .micDenied: "Microphone access is off. Turn it on in Settings → noFriction."
            case .quietHours: "It's quiet hours. Always on doesn't listen until they're over."
            case .failed(let why): "Always on couldn't start: \(why)"
            }
        }
    }

    enum Keys {
        static let enabled = "alwaysOnEnabled"
        static let noticeAccepted = "alwaysOnNoticeAccepted"
        /// "iphone" | "watch"
        static let listenOn = "alwaysOnListenOn"
        /// "forever" | "365" | "90" | "30" | "7"
        static let keep = "alwaysOnKeep"
        /// "off" or "HH:MM-HH:MM"
        static let quietHours = "quietHours"
        /// When the pending "Quiet hours are over" reminder fires (seconds since 1970)
        static let quietOverAt = "alwaysOnQuietOverAt"
        /// The morning plan's title riding on that reminder (A-5), kept when it moves
        static let quietOverTitle = "alwaysOnQuietOverTitle"
    }

    /// Every conversation's notebook (the Mac's `always_on::NOTEBOOK`)
    nonisolated static let notebook = "Always on"
    nonisolated static let partsFolder = "always-on"
    static let keepValues = ["unused_90", "forever", "365", "90", "30", "7"]
    /// Keep Always on for, never chosen: 90 days for conversations never
    /// opened, marked, typed into or used in Your day (D10, amended 1b)
    static let defaultKeep = "unused_90"
    /// Below this battery level, not charging: stop (§7.5)
    static let batteryStopBelow: Float = 0.20
    /// Below this free space: stop
    static let diskStopBelow: Int64 = 1_000_000_000
    /// A part nobody spoke in goes once it is this old (a late line may still need it)
    static let lateLineGrace: TimeInterval = 60
    nonisolated static let notificationCategory = "ALWAYS_ON"
    nonisolated static let quietOverID = "always-on-quiet-over"
    nonisolated static let resumeAction = "resume"
    /// Listening on the watch (§8): a paired Apple Watch with the app
    static var watchListeningAvailable: Bool { PhoneWatchLink.shared.isPaired && PhoneWatchLink.shared.isWatchAppInstalled }

    /// Everything outside this class it uses, so tests can script it.
    struct Env {
        var makeCapture: @MainActor () -> AlwaysOnCapturing
        var makeEngine: @MainActor () -> TranscriptionEngine
        /// Join part files into one (off the main actor)
        var join: @Sendable ([URL], URL) throws -> Void
        var now: () -> Date
        var timeZone: () -> TimeZone
        /// Level 0…1 and charging; nil when unknown
        var battery: @MainActor () -> (level: Float, charging: Bool)?
        var freeBytes: () -> Int64?
        var requestMicrophone: () async -> Bool
        /// A local notification now (`at` nil) or at a moment
        var notify: @MainActor (_ id: String, _ title: String, _ body: String, _ at: Date?) -> Void
        var audioDirectory: URL
        var partSeconds: Double = PartWriter.partSeconds
        var defaults: UserDefaults = .standard
        var tickInterval: Duration = .seconds(5)
        /// Remove a pending local notification
        var cancelNotification: @MainActor (_ id: String) -> Void = {
            UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [$0])
        }

        static func live() -> Env {
            Env(makeCapture: { AudioCapture() },
                makeEngine: { TranscriptionEngines.best() },
                join: { try AudioChunks.join($0, to: $1) },
                now: Date.init,
                timeZone: { .current },
                battery: {
                    let device = UIDevice.current
                    device.isBatteryMonitoringEnabled = true
                    guard device.batteryLevel >= 0 else { return nil }
                    return (device.batteryLevel, device.batteryState == .charging || device.batteryState == .full)
                },
                freeBytes: {
                    let values = try? Storage.documents.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
                    return values?.volumeAvailableCapacityForImportantUsage
                },
                requestMicrophone: { await AudioCapture.requestPermission() },
                notify: { id, title, body, at in AlwaysOnController.post(id: id, title: title, body: body, at: at) },
                audioDirectory: Storage.audio)
        }
    }

    private(set) var status: Status = .off
    /// Words being spoken right now (not yet final)
    private(set) var partial = ""
    /// The open conversation's recording
    private(set) var conversationID: UUID?
    /// Since when it listens (the Live Activity's clock)
    private(set) var listeningSince: Date?

    var isListening: Bool { status == .listening }
    /// The microphone is Always on's or lent to a recording
    var isRunning: Bool { status == .listening || status == .yielded }
    var level: Float { status == .listening ? (capture?.level ?? 0) : 0 }

    @ObservationIgnored var env: Env
    @ObservationIgnored private let context: ModelContext
    /// A conversation finished (its recording is complete): automatic notes
    @ObservationIgnored var onConversationFinished: ((Meeting) -> Void)?
    /// Quiet hours started and Always on stopped for them (automatic Your day, §5.7)
    @ObservationIgnored var onQuietHoursStarted: ((Date) -> Void)?
    /// A recording is running: Always on waits for it to give the microphone back
    @ObservationIgnored var recordingIsActive: () -> Bool = { false }

    // MARK: Session state

    private final class EngineSession {
        let engine: TranscriptionEngine
        /// Where its audio starts on the session timeline (seconds)
        var base: Double = 0
        var startedAt = Date()
        var lastKeptText: String?
        /// The conversation its lines went to, and where that conversation's
        /// audio starts on the session timeline (for lines that arrive after
        /// it was retired)
        var conversation: (id: UUID, origin: Double)?
        var task: Task<Void, Never>?
        init(_ engine: TranscriptionEngine) { self.engine = engine }
    }

    private struct Conversation {
        var meetingID: UUID
        var firstPart: Int
        var lastPart: Int
        /// Where its first part starts on the session timeline
        var origin: Double
    }

    private struct PartInfo {
        var index: Int
        /// Under `env.audioDirectory`
        var file: String
        var start: Double
        var duration: Double = 0
        var closedAt: Date?
    }

    @ObservationIgnored private var capture: AlwaysOnCapturing?
    @ObservationIgnored private var clock = ConversationClock()
    @ObservationIgnored private var current: EngineSession?
    @ObservationIgnored private var open: Conversation?
    /// Every part opened this session, by index (deleted ones are removed)
    @ObservationIgnored private var parts: [Int: PartInfo] = [:]
    /// Part starts in order, for mapping a time to its part (kept after a delete)
    @ObservationIgnored private var partStarts: [(index: Int, start: Double)] = []
    @ObservationIgnored private var openPart: Int?
    /// Parts a finished conversation is being joined from
    @ObservationIgnored private var held: [UUID: ClosedRange<Int>] = [:]
    @ObservationIgnored private var joins: [Task<Void, Never>] = []
    @ObservationIgnored private var sessionFolder: String?
    @ObservationIgnored private var nextPartIndex = 0
    @ObservationIgnored private var tickTask: Task<Void, Never>?
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    /// When the open conversation was deleted: lines said before it (the
    /// recognizer hands them over a moment late) go with it
    @ObservationIgnored private var forgotAt: Date?

    init(context: ModelContext, env: Env = .live()) {
        self.context = context
        self.env = env
    }

    // MARK: Settings

    var isEnabled: Bool { env.defaults.bool(forKey: Keys.enabled) }
    var noticeAccepted: Bool { env.defaults.bool(forKey: Keys.noticeAccepted) }
    var quietHours: String { env.defaults.string(forKey: Keys.quietHours) ?? QuietHours.off }

    // MARK: On and off

    /// The Always on button, the Control Center toggle, Settings. Refuses
    /// until the Always on notice was accepted on this device (§5.6).
    func turnOn(noticeAccepted accepted: Bool = false) async throws {
        if accepted { env.defaults.set(true, forKey: Keys.noticeAccepted) }
        guard noticeAccepted else { throw AlwaysOnError.noticeRequired }
        if (try? QuietHours.contains(quietHours, now: env.now(), timeZone: env.timeZone())) == true { throw AlwaysOnError.quietHours }
        guard await env.requestMicrophone() else { throw AlwaysOnError.micDenied }
        env.defaults.set(true, forKey: Keys.enabled)
        dropQuietOverReminder()
        try start()
    }

    /// Turn off: the conversation finishes and the microphone stops.
    func turnOff() {
        env.defaults.set(false, forKey: Keys.enabled)
        if status == .yielded {
            // A recording has the engine: it stops when that recording gives it back
            status = .off
            listeningSince = nil
            RecordingActivityCenter.shared.alwaysOnEnded()
            return
        }
        stop(.owner)
    }

    /// At a launch (§7.5): back on only in the foreground; a background
    /// launch can't start the microphone, so it says so.
    func resumeAtLaunch(foreground: Bool) async {
        guard isEnabled, !isRunning else { return }
        guard foreground else {
            env.notify("always-on-off", "Always on is off", "Tap to turn it back on.", nil)
            return
        }
        do {
            try await turnOn()
            env.notify("always-on-listening", "Always on is listening", "Turn it off in noFriction when you don't want it.", nil)
        } catch {
            env.defaults.set(false, forKey: Keys.enabled)
        }
    }

    private func start() throws {
        guard !isRunning else { return }
        if recordingIsActive() {
            // A recording has the microphone: listen once it stops
            status = .yielded
            return
        }
        status = .starting
        let capture = env.makeCapture()
        let folder = "\(Self.partsFolder)/\(UUID().uuidString)"
        sessionFolder = folder
        nextPartIndex = 0
        parts = [:]
        partStarts = []
        openPart = nil
        clock = ConversationClock()
        do {
            try capture.startListening(parts: makeWriter())
        } catch {
            capture.stop()
            status = .stopped(.failed(error.localizedDescription))
            env.defaults.set(false, forKey: Keys.enabled)
            throw AlwaysOnError.failed(error.localizedDescription)
        }
        self.capture = capture
        status = .listening
        listeningSince = env.now()
        RecordingDeletion.alwaysOn = self
        observeInterruptions()
        RecordingActivityCenter.shared.alwaysOnStarted(at: listeningSince ?? .now)
        Task { await startEngineSession() }
        startTicking()
    }

    /// Stop listening (turned off, or a reason that iOS won't let it get past).
    func stop(_ reason: StopReason) {
        guard let capture else {
            if status != .yielded { status = reason == .owner ? .off : .stopped(reason) }
            return
        }
        capture.stopParts()
        handle(clock.stop(), restart: false)
        retireEngine()
        capture.stop()
        self.capture = nil
        tickTask?.cancel()
        tickTask = nil
        partial = ""
        conversationID = nil
        listeningSince = nil
        status = reason == .owner ? .off : .stopped(reason)
        if reason != .owner { env.defaults.set(false, forKey: Keys.enabled) }
        RecordingActivityCenter.shared.alwaysOnEnded()
        sweepParts(force: true)
        switch reason {
        case .owner: break
        case .interruption: env.notify("always-on-stopped", "Always on stopped for a call", "Tap to turn it back on.", nil)
        case .battery: env.notify("always-on-stopped", "Always on stopped: battery low", "Tap to turn it back on.", nil)
        case .disk: env.notify("always-on-stopped", "Always on stopped: storage almost full", "Free some space, then tap to turn it back on.", nil)
        case .quietHours:
            onQuietHoursStarted?(env.now())
            env.notify("always-on-stopped", "Always on is off for quiet hours", "You'll get a reminder when they're over.", nil)
            if let end = QuietHours.nextEnd(quietHours, after: env.now(), timeZone: env.timeZone()) {
                env.notify(Self.quietOverID, "Quiet hours are over", "Tap to turn Always on back on.", end)
                env.defaults.set(end.timeIntervalSince1970, forKey: Keys.quietOverAt)
                env.defaults.removeObject(forKey: Keys.quietOverTitle)
            }
        case .failed: env.notify("always-on-stopped", "Always on stopped", "Tap to turn it back on.", nil)
        }
    }

    /// The morning's plan notice (A-5): with "Quiet hours are over" still to
    /// come, that reminder (same id, same moment) carries the plan's title
    /// instead, and the plan posts nothing of its own. false: none pending.
    func mergePlanNotice(title: String) -> Bool {
        let at = env.defaults.double(forKey: Keys.quietOverAt)
        guard at > 0, Date(timeIntervalSince1970: at) > env.now() else { return false }
        env.notify(Self.quietOverID, title, "Tap to turn Always on back on.", Date(timeIntervalSince1970: at))
        env.defaults.set(title, forKey: Keys.quietOverTitle)
        return true
    }

    /// Always on is back on: the pending "Quiet hours are over" reminder no
    /// longer applies, so it goes and the morning plan posts its own notice again.
    private func dropQuietOverReminder() {
        guard env.defaults.double(forKey: Keys.quietOverAt) > 0 else { return }
        env.defaults.removeObject(forKey: Keys.quietOverAt)
        env.defaults.removeObject(forKey: Keys.quietOverTitle)
        env.cancelNotification(Self.quietOverID)
    }

    /// Quiet hours were changed in Settings. Stopped for them with the
    /// reminder still to come (the key outlives a relaunch, the status
    /// doesn't), it is the only way back, so it moves to the new end, or
    /// comes now when the new quiet hours are already over.
    func quietHoursChanged() {
        let at = env.defaults.double(forKey: Keys.quietOverAt)
        guard at > 0 else { return }
        let pending = Date(timeIntervalSince1970: at) > env.now()
        let planTitle = env.defaults.string(forKey: Keys.quietOverTitle)
        let title = planTitle ?? "Quiet hours are over"
        dropQuietOverReminder()
        guard pending, !isEnabled else { return }
        let now = env.now()
        if (try? QuietHours.contains(quietHours, now: now, timeZone: env.timeZone())) == true,
           let end = QuietHours.nextEnd(quietHours, after: now, timeZone: env.timeZone()) {
            env.notify(Self.quietOverID, title, "Tap to turn Always on back on.", end)
            env.defaults.set(end.timeIntervalSince1970, forKey: Keys.quietOverAt)
            env.defaults.set(planTitle, forKey: Keys.quietOverTitle)
        } else {
            env.notify(Self.quietOverID, title, "Tap to turn Always on back on.", nil)
        }
    }

    // MARK: Recordings take the microphone

    /// A recording is starting: the conversation finishes and the running
    /// engine is handed over (nil when Always on isn't listening).
    func yieldForRecording() async -> AudioCapture? {
        guard status == .listening, let capture else { return nil }
        capture.stopParts()
        handle(clock.yieldNow(), restart: false)
        let old = retireEngine()
        await old?.engine.stop()
        tickTask?.cancel()
        tickTask = nil
        partial = ""
        status = .yielded
        return capture as? AudioCapture
    }

    /// The recording stopped and gave the engine back: listening again.
    func resumeAfterRecording(_ shared: AudioCapture) {
        guard status == .yielded, isEnabled, let capture, capture === shared else {
            if capture === shared { self.capture = nil }
            shared.stop()
            if status == .yielded { status = .off }
            return
        }
        clock.resume()
        capture.resumeParts(makeWriter())
        status = .listening
        Task { await startEngineSession() }
        startTicking()
    }

    /// A recording that had its own microphone stopped: Always on, turned on
    /// meanwhile, starts now (the app is in front: the recording was).
    func recordingEnded() {
        guard status == .yielded, capture == nil, isEnabled else { return }
        status = .off
        try? start()
    }

    // MARK: Transcriber sessions

    private func makeWriter() -> PartWriter {
        let folder = sessionFolder ?? Self.partsFolder
        let directory = env.audioDirectory.appending(path: folder, directoryHint: .isDirectory)
        let first = nextPartIndex
        return PartWriter(directory: directory, firstIndex: first, partSeconds: env.partSeconds,
                          onOpen: { [weak self] part in Self.onMain { self?.partOpened(part, folder: folder) } },
                          onClose: { [weak self] part in Self.onMain { self?.partClosed(part) } })
    }

    /// Part callbacks come from the audio thread live, and synchronously in tests.
    nonisolated private static func onMain(_ work: @escaping @MainActor () -> Void) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { work() }
        } else {
            Task { @MainActor in work() }
        }
    }

    private func startEngineSession() async {
        guard let capture, status == .listening else { return }
        let engine = env.makeEngine()
        let session = EngineSession(engine)
        do {
            let events = try await engine.start(format: capture.inputFormat, vocabulary: [])
            guard status == .listening, self.capture === capture, current == nil else {
                await engine.stop()
                return
            }
            session.base = capture.swapHandler { [weak engine] buffer in engine?.append(buffer) }
            session.startedAt = env.now()
            current = session
            session.task = Task { [weak self, weak session] in
                for await event in events {
                    guard let self, let session else { return }
                    self.receive(event, from: session)
                }
            }
        } catch {
            stop(.failed(error.localizedDescription))
        }
    }

    /// The current transcriber stops getting audio. Lines it still finishes
    /// go to the conversation they were said in.
    @discardableResult
    private func retireEngine() -> EngineSession? {
        guard let old = current else { return nil }
        capture?.swapHandler(nil)
        current = nil
        if old.conversation == nil, let open { old.conversation = (open.meetingID, open.origin) }
        return old
    }

    private func restartEngine() {
        guard status == .listening, let old = retireEngine() else { return }
        Task {
            await old.engine.stop()
            await startEngineSession()
        }
    }

    // MARK: Lines

    /// Test hook: an event from the current transcriber.
    func hear(_ event: TranscriptEvent) {
        guard let current else { return }
        receive(event, from: current)
    }

    private func receive(_ event: TranscriptEvent, from session: EngineSession) {
        switch event {
        case .partial(let text):
            if session === current { partial = text }
        case .status:
            break
        case .final(let text, let start, let duration, let audioOffset, let words):
            appendFinal(text, start: start, duration: duration, audioOffset: audioOffset, words: words, from: session)
        }
    }

    private func appendFinal(_ raw: String, start: Date, duration: TimeInterval, audioOffset: TimeInterval?,
                             words rawWords: [WordTiming], from session: EngineSession) {
        let text: String, words: [WordTiming]
        switch TranscriptFilter.clean(raw, words: rawWords, nearSilence: false, previous: session.lastKeptText) {
        case .drop:
            if session === current { _ = clock.segment(at: start, kept: false, timeZone: env.timeZone()) }
            return
        case .keep(let cleaned, let cleanedWords, _):
            text = cleaned
            words = cleanedWords
        }
        session.lastKeptText = text
        let at = session.base + (audioOffset ?? max(0, start.timeIntervalSince(session.startedAt)))
        let meetingID: UUID, origin: Double
        if session === current, status == .listening {
            if let forgotAt, start < forgotAt { return }
            handle(clock.segment(at: start, kept: true, timeZone: env.timeZone()), restart: false, openingAt: at)
            clock.extend(start.addingTimeInterval(max(0, duration)), timeZone: env.timeZone())
            guard let open else { return }
            (meetingID, origin) = (open.meetingID, open.origin)
            session.conversation = (meetingID, origin)
            extendOpen(to: partIndex(at: at + max(0, duration)))
        } else if let late = session.conversation {
            (meetingID, origin) = late
        } else {
            return
        }
        guard let meeting = fetch(meetingID) else { return }
        let shift = session.base - origin
        let segment = Segment(text: text, start: start, duration: duration, audioOffset: max(0, at - origin),
                              wordTimings: words.map { WordTiming(location: $0.location, length: $0.length,
                                                                  start: max(0, $0.start + shift), end: max(0, $0.end + shift)) })
        context.insert(segment)
        segment.meeting = meeting
        try? context.save()
    }

    /// Type a note: into the open conversation, starting one if none is open.
    @discardableResult
    func addNote(_ text: String) -> MomentMarker? {
        guard status == .listening, MomentMarker.clean(text, kind: .note) != nil else { return nil }
        let now = env.now()
        if open == nil {
            handle(clock.segment(at: now, kept: true, timeZone: env.timeZone()), restart: false, openingAt: partStarts.last?.start ?? 0)
        }
        guard let id = open?.meetingID, let meeting = fetch(id) else { return nil }
        let marker = MomentMarker(at: now, kind: .note, note: text)
        context.insert(marker)
        marker.meeting = meeting
        guard (try? context.save()) != nil else {
            context.delete(marker)
            return nil
        }
        return marker
    }

    /// Mark (the Live Activity's button): ★ now in the open conversation,
    /// starting one if none is open.
    @discardableResult
    func addMark() -> MomentMarker? {
        guard status == .listening else { return nil }
        let now = env.now()
        if open == nil {
            handle(clock.segment(at: now, kept: true, timeZone: env.timeZone()), restart: false, openingAt: partStarts.last?.start ?? 0)
        }
        guard let id = open?.meetingID, let meeting = fetch(id) else { return nil }
        let marker = MomentMarker(at: now, kind: .default)
        context.insert(marker)
        marker.meeting = meeting
        guard (try? context.save()) != nil else {
            context.delete(marker)
            return nil
        }
        return marker
    }

    // MARK: The clock

    private func startTicking() {
        tickTask?.cancel()
        tickTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.env.tickInterval else { return }
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                self.tick()
            }
        }
    }

    /// The periodic check: the clock, then battery, storage and quiet hours.
    func tick() {
        guard status == .listening else { return }
        let now = env.now()
        handle(clock.tick(now, timeZone: env.timeZone()), restart: true)
        if let battery = env.battery(), battery.level < Self.batteryStopBelow, !battery.charging {
            return stop(.battery)
        }
        if let free = env.freeBytes(), free < Self.diskStopBelow {
            return stop(.disk)
        }
        if (try? QuietHours.contains(quietHours, now: now, timeZone: env.timeZone())) == true {
            return stop(.quietHours)
        }
        sweepParts(force: false)
    }

    private func handle(_ events: [ConversationClock.Event], restart: Bool, openingAt at: Double? = nil) {
        for event in events {
            switch event {
            case .opened(let started):
                openConversation(started: started, at: at ?? partStarts.last?.start ?? 0)
            case .finished(_, _, let endedAt):
                guard let conversation = open else { continue }
                finish(conversation, endedAt: endedAt)
                if restart { restartEngine() }
            case .slept:
                break
            }
        }
    }

    private func openConversation(started: Date, at: Double) {
        let meeting = Meeting(title: Self.conversationTitle(started, timeZone: env.timeZone()), startedAt: started)
        meeting.kind = .personal
        meeting.courseName = Self.notebook
        meeting.startedBy = Meeting.StartedBy.alwaysOn
        context.insert(meeting)
        let first = partIndex(at: at) ?? openPart ?? 0
        let origin = partStarts.first { $0.index == first }?.start ?? at
        open = Conversation(meetingID: meeting.id, firstPart: first, lastPart: first, origin: origin)
        clock.setID(meeting.id.uuidString)
        conversationID = meeting.id
        RecordingActivityCenter.shared.alwaysOnConversation(startedAt: started)
        writeParts(meeting)
        try? context.save()
    }

    private func extendOpen(to index: Int?) {
        guard var conversation = open, let index, index > conversation.lastPart else { return }
        conversation.lastPart = index
        open = conversation
        if let meeting = fetch(conversation.meetingID) {
            writeParts(meeting)
            try? context.save()
        }
    }

    /// `audioPartsJSON` while the conversation is open: its parts and where each starts
    private func writeParts(_ meeting: Meeting) {
        guard let conversation = open, conversation.meetingID == meeting.id else { return }
        meeting.audioParts = (conversation.firstPart...conversation.lastPart).compactMap { i in
            parts[i].map { Meeting.AudioPart(file: $0.file, offset: max(0, $0.start - conversation.origin)) }
        }
    }

    /// The conversation is complete: its parts become one audio file.
    private func finish(_ conversation: Conversation, endedAt: Date) {
        open = nil
        conversationID = nil
        RecordingActivityCenter.shared.alwaysOnConversation(startedAt: nil)
        guard let meeting = fetch(conversation.meetingID) else { return }
        meeting.endedAt = endedAt
        if meeting.calendarEventID == nil, CalendarService.shared.isAuthorized {
            let events = CalendarService.shared.events(from: meeting.startedAt.addingTimeInterval(-3600), to: endedAt.addingTimeInterval(3600))
            if let event = CalendarMatching.bestEvent(start: meeting.startedAt, end: endedAt, in: events) {
                MeetingLinker.link(meeting, to: event, in: context)
            }
        }
        // The part with its last line still being written: close it now
        if openPart.map({ $0 <= conversation.lastPart }) == true { capture?.rotatePart() }
        let range = conversation.firstPart...conversation.lastPart
        held[meeting.id] = range
        let urls = range.compactMap { parts[$0] }.map { env.audioDirectory.appending(path: $0.file) }
        try? context.save()
        let name = "\(meeting.id.uuidString).\(WatchTransfer.fileExtension)"
        let destination = env.audioDirectory.appending(path: name)
        let join = env.join
        let id = meeting.id
        joins.append(Task { [weak self] in
            // A Delete or Strike that silenced the parts while they were being
            // read: join again from the silenced parts (AlwaysOnPartsLedger)
            var ok = false
            for _ in 0..<3 {
                let before = AlwaysOnPartsLedger.count(id)
                ok = await Task.detached(priority: .utility) { () -> Bool in
                    guard !urls.isEmpty else { return false }
                    try? FileManager.default.removeItem(at: destination)
                    return (try? join(urls, destination)) != nil
                }.value
                if AlwaysOnPartsLedger.count(id) == before { break }
            }
            guard let self else { return }
            if let meeting = self.fetch(id) {
                if ok {
                    meeting.audioFileName = name
                    meeting.audioParts = []
                    self.held[id] = nil
                } else if urls.isEmpty {
                    meeting.audioParts = []
                    self.held[id] = nil
                }
                try? self.context.save()
                self.onConversationFinished?(meeting)
            } else {
                // Deleted while joining: its audio goes too
                try? FileManager.default.removeItem(at: destination)
                self.held[id] = nil
            }
            self.sweepParts(force: false)
        })
    }

    /// Recording `id` was deleted (its Delete, or the Mac's through Sync;
    /// `RecordingDeletion` calls this before removing its files). When it is
    /// the open conversation it is dropped without finishing: the part being
    /// written is always closed, a part past its range (opened by a rotation
    /// since its last line, so holding its tail) is removed here, the Delete
    /// removes the parts in its range, lines said before now are dropped,
    /// and the next kept line opens a new one.
    func forget(_ id: UUID) {
        guard let conversation = open, conversation.meetingID == id else { return }
        open = nil
        conversationID = nil
        RecordingActivityCenter.shared.alwaysOnConversation(startedAt: nil)
        clock.forget(id.uuidString)
        forgotAt = env.now()
        if current?.conversation?.id == id { current?.conversation = nil }
        if openPart != nil { capture?.rotatePart() }
        // Parts past its range hold its tail: removed now
        for i in parts.keys where i > conversation.lastPart && i != openPart && parts[i]?.closedAt != nil {
            if let part = parts[i] { try? FileManager.default.removeItem(at: env.audioDirectory.appending(path: part.file)) }
            parts[i] = nil
        }
        // Its parts are the recording's: the Delete removes them
        for i in conversation.firstPart...conversation.lastPart { parts[i] = nil }
    }

    /// Test hook: every join started so far is done.
    func settle() async {
        while !joins.isEmpty {
            let pending = joins
            joins = []
            for task in pending { await task.value }
        }
    }

    // MARK: Parts

    private func partOpened(_ part: PartWriter.Part, folder: String) {
        let info = PartInfo(index: part.index, file: "\(folder)/\(PartWriter.fileName(part.index))", start: part.start)
        parts[part.index] = info
        partStarts.append((part.index, part.start))
        openPart = part.index
        nextPartIndex = max(nextPartIndex, part.index + 1)
    }

    private func partClosed(_ part: PartWriter.Part) {
        parts[part.index]?.duration = part.duration
        parts[part.index]?.closedAt = env.now()
        if openPart == part.index { openPart = nil }
    }

    /// The part a moment of the session timeline falls in.
    private func partIndex(at seconds: Double) -> Int? {
        partStarts.last { $0.start <= seconds + 0.000_1 }?.index ?? partStarts.first?.index
    }

    /// Delete parts nobody spoke in: closed, before the open conversation
    /// (or with none open), not being joined, and old enough that no late
    /// line can still need them. `force`: Always on stopped, no grace.
    private func sweepParts(force: Bool) {
        let now = env.now()
        let limit = open?.firstPart ?? Int.max
        let heldParts = held.values.reduce(into: Set<Int>()) { $0.formUnion($1) }
        for (i, part) in parts {
            guard let closed = part.closedAt, i < limit, !heldParts.contains(i),
                  force || now.timeIntervalSince(closed) >= Self.lateLineGrace else { continue }
            try? FileManager.default.removeItem(at: env.audioDirectory.appending(path: part.file))
            parts[i] = nil
        }
        if force, parts.isEmpty, held.isEmpty, let folder = sessionFolder {
            try? FileManager.default.removeItem(at: env.audioDirectory.appending(path: folder))
        }
    }

    /// The part files still on disk (tests and Storage).
    var partFilesOnDisk: [String] { parts.values.sorted { $0.index < $1.index }.map(\.file) }

    // MARK: Interruptions (a call, Siri)

    private func observeInterruptions() {
        guard interruptionObserver == nil else { return }
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let info = note.userInfo ?? [:]
            let type = (info[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = AVAudioSession.InterruptionOptions(rawValue: info[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
            MainActor.assumeIsolated {
                self?.handleInterruption(ended: type == .ended, shouldResume: options.contains(.shouldResume))
            }
        }
    }

    /// `.ended` with `.shouldResume`: the engine again; if iOS refuses (in
    /// the background it may), or the interruption can't resume, Always on
    /// stops and says so.
    func handleInterruption(ended: Bool, shouldResume: Bool) {
        guard ended, status == .listening, let capture else { return }
        guard shouldResume else { return stop(.interruption) }
        do {
            try capture.restartEngine()
        } catch {
            stop(.interruption)
        }
    }

    // MARK: Recovery (a crash or kill while conversations were in parts)

    /// At launch: a conversation left in parts is joined (it ends at its
    /// last line), and part files no recording lists are deleted.
    func recover() async {
        let inParts = ((try? context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.audioPartsJSON != nil })))) ?? []
        var keep = Set<String>()
        // A watch conversation still in parts is AlwaysOnImporter's (its own folder)
        for meeting in inParts where !meeting.audioParts.contains(where: { $0.file.hasPrefix(AlwaysOnImporter.folder + "/") }) {
            let files = meeting.audioParts.map(\.file)
            if meeting.endedAt == nil {
                meeting.endedAt = meeting.orderedSegments.last.map { $0.start.addingTimeInterval($0.duration) } ?? meeting.startedAt
            }
            let urls = files.map { env.audioDirectory.appending(path: $0) }
                .filter { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }
            let name = "\(meeting.id.uuidString).\(WatchTransfer.fileExtension)"
            let destination = env.audioDirectory.appending(path: name)
            let join = env.join
            let ok = await Task.detached(priority: .utility) { () -> Bool in
                guard !urls.isEmpty else { return false }
                return (try? join(urls, destination)) != nil
            }.value
            if ok || urls.isEmpty {
                if ok { meeting.audioFileName = name }
                meeting.audioParts = []
            } else {
                keep.formUnion(files)
            }
        }
        try? context.save()
        let root = env.audioDirectory.appending(path: Self.partsFolder, directoryHint: .isDirectory)
        let fm = FileManager.default
        for folder in (try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for file in (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] {
                let rel = "\(Self.partsFolder)/\(folder.lastPathComponent)/\(file.lastPathComponent)"
                if !keep.contains(rel) { try? fm.removeItem(at: file) }
            }
            if ((try? fm.contentsOfDirectory(atPath: folder.path(percentEncoded: false))) ?? []).isEmpty {
                try? fm.removeItem(at: folder)
            }
        }
    }

    // MARK: Helpers

    private func fetch(_ id: UUID) -> Meeting? {
        (try? context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })))?.first
    }

    /// "Always on — Dec 3, 9:14 AM", in English like every made-up title
    /// (a calendar event it overlaps names it instead).
    static func conversationTitle(_ started: Date, timeZone: TimeZone = .current) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.calendar = Calendar(identifier: .gregorian)
        f.timeZone = timeZone
        f.dateFormat = "MMM d, h:mm a"
        return "Always on — " + f.string(from: started)
    }

    static func post(id: String, title: String, body: String, at: Date?) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = notificationCategory
        content.userInfo = ["action": resumeAction]
        content.sound = .default
        let trigger = at.map {
            UNCalendarNotificationTrigger(dateMatching: Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: $0),
                                          repeats: false)
        }
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: trigger))
    }
}

/// Delete and Strike silencing an Always on conversation's parts
/// (docs/AUTO_RECORDING.md §10.1) count here, so a join that read the parts
/// before they were silenced is made again.
@MainActor
enum AlwaysOnPartsLedger {
    private static var edits: [UUID: Int] = [:]
    static func silenced(_ id: UUID) { edits[id, default: 0] += 1 }
    static func count(_ id: UUID) -> Int { edits[id] ?? 0 }
}
