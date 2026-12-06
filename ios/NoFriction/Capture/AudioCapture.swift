import AVFoundation
import Foundation

/// Microphone capture. Every buffer goes to the transcriber and to an AAC
/// file, so the meeting's audio is kept and can be re-transcribed later.
/// Keeps running with the screen locked (UIBackgroundModes: audio).
///
/// Always on (docs/AUTO_RECORDING.md §7.5) keeps one engine running: it
/// writes rotating 5-minute part files (`PartWriter`) while feeding the
/// transcriber, and hands the same engine to a recording (`record(to:)`)
/// and takes it back after, so iOS never has to start the microphone again
/// from the background.
final class AudioCapture: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private var file: AVAudioFile?
    private let lock = NSLock()
    private var paused = false
    /// Always on's part files, while it listens
    private var parts: PartWriter?
    /// Input frames seen since the engine started (Always on's timeline)
    private var framesSeen: Int64 = 0
    private var handler: (@Sendable (AVAudioPCMBuffer) -> Void)?
    private(set) var isRunning = false

    /// Called on the audio thread for every buffer.
    var onBuffer: (@Sendable (AVAudioPCMBuffer) -> Void)? {
        get { lock.withLock { handler } }
        set { lock.withLock { handler = newValue } }
    }
    /// Input level 0…1, for the live meter.
    private(set) var level: Float = 0
    /// Screen capture is on: keep Bluetooth headphones in high-quality playback (A2DP, not HFP)
    var keepsPlaybackQuality = false

    var inputFormat: AVAudioFormat {
        #if DEBUG
        if let f = testAudioFormat { return f }
        #endif
        return engine.inputNode.outputFormat(forBus: 0)
    }

    static func requestPermission() async -> Bool {
        await AVAudioApplication.requestRecordPermission()
    }

    func configureSession() throws {
        #if DEBUG
        if testAudioFormat != nil { return }
        #endif
        let session = AVAudioSession.sharedInstance()
        // .spokenAudio + voice processing off: meetings are far-field speech,
        // and echo cancellation would suppress the other side on speaker
        let options = Self.categoryOptions(keepsPlaybackQuality: keepsPlaybackQuality)
        try session.setCategory(.playAndRecord, mode: .spokenAudio, options: options)
        try session.setActive(true, options: [])
    }

    /// .mixWithOthers: another app's audio (a video watched while the screen
    /// is captured) keeps playing; noFriction never interrupts or ducks it
    /// (no .duckOthers). .defaultToSpeaker keeps that audio on the speaker,
    /// not the earpiece. docs/SCREEN_CAPTURE_IOS.md "Audio session".
    static func categoryOptions(keepsPlaybackQuality: Bool) -> AVAudioSession.CategoryOptions {
        var options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .mixWithOthers]
        if keepsPlaybackQuality {
            // Capturing the screen: Bluetooth headphones stay in high-quality
            // playback (A2DP); the hands-free profile would turn the video's
            // sound into call quality. The iPhone's own mic records.
            options.insert(.allowBluetoothA2DP)
        } else if #available(iOS 26.0, *) {
            options.insert(.allowBluetoothHFP)
        } else {
            options.insert(.allowBluetooth)
        }
        return options
    }

    func start(recordingTo url: URL) throws {
        #if DEBUG
        // Test hook: NF_TEST_AUDIO=<file> plays a file through the pipeline in
        // real time instead of using the microphone (simulator testing)
        if let url = Self.testAudioURL {
            try startFromFile(url)
            return
        }
        #endif
        try configureSession()
        let file = try Self.meetingFile(url, format: inputFormat)
        lock.withLock { self.file = file; paused = false }
        try startEngine()
    }

    private static func meetingFile(_ url: URL, format: AVAudioFormat) throws -> AVAudioFile {
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
        ]
        return try AVAudioFile(forWriting: url, settings: settings,
                               commonFormat: format.commonFormat, interleaved: format.isInterleaved)
    }

    /// The tap and the engine. Each buffer goes, under one lock, to the
    /// recording's file, Always on's part, and the transcriber.
    private func startEngine() throws {
        let format = inputFormat
        engine.inputNode.removeTap(onBus: 0)
        engine.inputNode.installTap(onBus: 0, bufferSize: 4096, format: format) { [weak self] buffer, _ in
            guard let self else { return }
            let handler: (@Sendable (AVAudioPCMBuffer) -> Void)? = self.lock.withLock {
                self.framesSeen += Int64(buffer.frameLength)
                guard !self.paused else { return nil }
                try? self.file?.write(from: buffer)
                self.parts?.write(buffer, endingAt: self.seconds(self.framesSeen, format: format))
                return self.handler
            }
            guard let handler else { return }
            self.level = Self.rms(buffer)
            handler(buffer)
        }
        engine.prepare()
        try engine.start()
        isRunning = true
    }

    private func seconds(_ frames: Int64, format: AVAudioFormat) -> Double {
        format.sampleRate > 0 ? Double(frames) / format.sampleRate : 0
    }

    // MARK: Always on

    /// Start the microphone for Always on: no recording file, parts in `writer`.
    func startListening(parts writer: PartWriter) throws {
        try configureSession()
        lock.withLock {
            parts = writer
            file = nil
            paused = false
            framesSeen = 0
        }
        writer.open(at: 0)
        try startEngine()
    }

    /// Parts again after a recording gave the engine back.
    func resumeParts(_ writer: PartWriter) {
        lock.withLock {
            writer.open(at: seconds(framesSeen, format: inputFormat))
            parts = writer
        }
    }

    /// Close the part being written now and open the next one.
    func rotatePart() {
        lock.withLock { parts?.rotate(at: seconds(framesSeen, format: inputFormat)) }
    }

    /// Close the part being written and write no more parts.
    func stopParts() {
        lock.withLock {
            parts?.close()
            parts = nil
        }
    }

    /// Who gets the buffers from now on. Returns the seconds of input heard
    /// so far: where the new transcriber's timeline starts.
    @discardableResult
    func swapHandler(_ new: (@Sendable (AVAudioPCMBuffer) -> Void)?) -> Double {
        lock.withLock {
            handler = new
            return seconds(framesSeen, format: inputFormat)
        }
    }

    /// A recording takes the running engine: from this buffer on, the
    /// meeting's file and its transcriber get the audio. nil: give it back.
    func record(to url: URL?, onBuffer new: (@Sendable (AVAudioPCMBuffer) -> Void)?) throws {
        let file = try url.map { try Self.meetingFile($0, format: inputFormat) }
        lock.withLock {
            self.file = file
            handler = new
            paused = false
        }
    }

    /// After an interruption ended with "should resume": the engine again.
    func restartEngine() throws {
        try AVAudioSession.sharedInstance().setActive(true, options: [])
        if !engine.isRunning {
            engine.prepare()
            try engine.start()
        }
    }

    func setPaused(_ value: Bool) {
        lock.withLock { paused = value }
        if value { level = 0 }
    }

    func stop() {
        #if DEBUG
        fileFeed?.cancel()
        #endif
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        isRunning = false
        lock.withLock {
            file = nil
            parts?.close()
            parts = nil
        }
        level = 0
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    #if DEBUG
    private var fileFeed: Task<Void, Never>?

    /// Absolute path, or a file name inside the app's Documents (devices)
    static var testAudioURL: URL? {
        guard let value = ProcessInfo.processInfo.environment["NF_TEST_AUDIO"] else { return nil }
        return value.hasPrefix("/") ? URL(fileURLWithPath: value) : Storage.documents.appending(path: value)
    }

    var testAudioFormat: AVAudioFormat? {
        Self.testAudioURL.flatMap { try? AVAudioFile(forReading: $0).processingFormat }
    }

    private func startFromFile(_ url: URL) throws {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let chunk = AVAudioFrameCount(format.sampleRate / 10)
        fileFeed = Task.detached { [weak self] in
            while !Task.isCancelled {
                guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: chunk) else { return }
                do { try file.read(into: buffer, frameCount: chunk) } catch { break }
                if buffer.frameLength == 0 { break }
                self?.level = Self.rms(buffer)
                self?.onBuffer?(buffer)
                try? await Task.sleep(for: .milliseconds(100))
            }
            self?.level = 0
        }
    }
    #endif

    static func rms(_ buffer: AVAudioPCMBuffer) -> Float {
        guard let data = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return 0 }
        let n = Int(buffer.frameLength)
        var sum: Float = 0
        for i in 0..<n { sum += data[i] * data[i] }
        // Map roughly -50…0 dBFS to 0…1
        let db = 20 * log10(max(sqrt(sum / Float(n)), 1e-6))
        return max(0, min(1, (db + 50) / 50))
    }
}

/// Always on's audio (docs/AUTO_RECORDING.md §7.5): 5-minute part files in
/// the watch's format (AAC, mono, 16 kHz, 32 kbit/s) named `p<N>.m4a` in one
/// session folder. Used from the audio thread under `AudioCapture`'s lock;
/// tells its owner when a part opens and when it is closed (finished on
/// disk). Times are seconds of input heard since the microphone started.
final class PartWriter: @unchecked Sendable {
    struct Part: Equatable, Sendable {
        var index: Int
        var url: URL
        /// Where it starts on the session's timeline
        var start: Double
        /// Seconds of audio in it (known once closed)
        var duration: Double
    }

    static let partSeconds: Double = 300

    let directory: URL
    let partSeconds: Double
    private let onOpen: @Sendable (Part) -> Void
    private let onClose: @Sendable (Part) -> Void
    private let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: WatchTransfer.sampleRate,
                                       channels: AVAudioChannelCount(WatchTransfer.channels), interleaved: false)!
    private var converter: AVAudioConverter?
    private var converterInput: AVAudioFormat?
    private var file: AVAudioFile?
    private var current: Part?
    private var nextIndex: Int
    private var framesInPart: AVAudioFramePosition = 0

    init(directory: URL, firstIndex: Int = 0, partSeconds: Double = PartWriter.partSeconds,
         onOpen: @escaping @Sendable (Part) -> Void, onClose: @escaping @Sendable (Part) -> Void) {
        self.directory = directory
        self.partSeconds = partSeconds
        self.nextIndex = firstIndex
        self.onOpen = onOpen
        self.onClose = onClose
    }

    var nextPartIndex: Int { nextIndex }

    static func fileName(_ index: Int) -> String { "p\(index).\(WatchTransfer.fileExtension)" }

    func open(at start: Double) {
        guard current == nil else { return }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appending(path: Self.fileName(nextIndex))
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: WatchTransfer.sampleRate,
            AVNumberOfChannelsKey: WatchTransfer.channels,
            AVEncoderBitRateKey: WatchTransfer.bitRate,
        ]
        file = try? AVAudioFile(forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false)
        let part = Part(index: nextIndex, url: url, start: start, duration: 0)
        current = part
        nextIndex += 1
        framesInPart = 0
        onOpen(part)
    }

    /// One input buffer; the part rotates once it holds `partSeconds`.
    func write(_ buffer: AVAudioPCMBuffer, endingAt end: Double) {
        guard current != nil, let out = convert(buffer) else { return }
        try? file?.write(from: out)
        framesInPart += AVAudioFramePosition(out.frameLength)
        if Double(framesInPart) / target.sampleRate >= partSeconds { rotate(at: end) }
    }

    func rotate(at start: Double) {
        close()
        open(at: start)
    }

    /// Finish the part on disk (the file is closed when released).
    func close() {
        guard var part = current else { return }
        file = nil
        current = nil
        part.duration = Double(framesInPart) / target.sampleRate
        onClose(part)
    }

    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        let input = buffer.format
        if input.sampleRate == target.sampleRate && input.channelCount == target.channelCount
            && input.commonFormat == target.commonFormat && !input.isInterleaved {
            return buffer
        }
        if converterInput != input {
            converter = AVAudioConverter(from: input, to: target)
            converterInput = input
        }
        guard let converter else { return nil }
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * target.sampleRate / input.sampleRate).rounded(.up)) + 64
        guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return nil }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return buffer
        }
        return error == nil ? out : nil
    }
}
