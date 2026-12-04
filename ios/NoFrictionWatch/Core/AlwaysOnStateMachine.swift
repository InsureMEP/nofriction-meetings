import Foundation

/// Always on on the watch (docs/AUTO_RECORDING.md §8.1), with no audio in
/// it, so it can be tested on its own (NoFrictionWatchTests).
///
///     off ──start──▶ listening(part 0) ──rotate──▶ listening(part 1) … ──stop(reason)──▶ stopped(reason)
///
/// The microphone never stops between parts (watchOS doesn't let an app
/// start recording from the background): a rotation closes the part and
/// opens the next at the same moment. Every stop closes the current part as
/// the session's final one, so nothing heard before it is lost. Each closed
/// part goes to the iPhone at once, while listening continues.
struct AlwaysOnStateMachine: Equatable {
    enum StopReason: String, Codable, Equatable, Sendable {
        /// Turn off
        case user
        /// A call or Siri took the microphone
        case interruption
        case battery
        /// Too much waiting for the iPhone, or the watch is almost full
        case disk
        case quietHours = "quiet_hours"
        /// watchOS ended the app (found at the next launch)
        case endedBySystem = "ended_by_system"

        /// What the watch shows and notifies (no title or text: the watch face is public)
        var message: String {
            switch self {
            case .user: "Always on is off."
            case .interruption: "Always on stopped for a call. Tap to turn it back on."
            case .battery: "Always on stopped: battery low"
            case .disk: "Always on stopped: waiting for your iPhone"
            case .quietHours: "Always on is off for quiet hours."
            case .endedBySystem: "Always on stopped when watchOS closed the app. Tap to turn it back on."
            }
        }
    }

    enum Phase: Equatable {
        case off
        case listening(part: Int)
        case stopped(StopReason)
    }

    enum TransitionError: Error, Equatable {
        case notAllowed(from: Phase, event: String)
    }

    /// A part that was just closed: what the iPhone needs besides the file.
    struct ClosedPart: Equatable, Sendable {
        var session: UUID
        var seq: Int
        var start: Date
        var end: Date
        var final: Bool
        /// The marks made during this part
        var markers: [WatchMarker]
    }

    /// A part is closed after this much audio (the iPhone's `PartWriter.partSeconds`)
    static let partSeconds: TimeInterval = 300
    /// Below this battery level Always on stops (§8.1; §13.1 S4 may raise it to 30%)
    static let batteryStopBelow: Float = 0.15
    /// Below this free space on the watch it stops
    static let diskStopBelow: Int64 = 500_000_000
    /// More than this much audio waiting for the iPhone stops it
    static let maxWaiting: TimeInterval = 24 * 3600

    private(set) var phase: Phase = .off
    private(set) var session: UUID?
    /// When this run started (the screen's elapsed time)
    private(set) var startedAt: Date?
    /// When the open part started
    private(set) var partStart: Date?
    /// Marks made in the open part
    private(set) var markers: [WatchMarker] = []
    /// Marks this run, at most `WatchTransfer.maxMarkers`
    private var markCount = 0

    var isListening: Bool {
        if case .listening = phase { return true }
        return false
    }

    /// The open part's number
    var seq: Int? {
        if case .listening(let n) = phase { return n }
        return nil
    }

    var stopReason: StopReason? {
        if case .stopped(let reason) = phase { return reason }
        return nil
    }

    func elapsed(at now: Date) -> TimeInterval {
        guard isListening, let startedAt else { return 0 }
        return max(0, now.timeIntervalSince(startedAt))
    }

    mutating func start(session: UUID, at now: Date) throws {
        guard !isListening else { throw TransitionError.notAllowed(from: phase, event: "start") }
        self = AlwaysOnStateMachine()
        phase = .listening(part: 0)
        self.session = session
        startedAt = now
        partStart = now
    }

    /// The open part holds `partSeconds` of audio.
    func rotationDue(audioInPart seconds: TimeInterval) -> Bool {
        isListening && seconds >= Self.partSeconds
    }

    /// Close the open part and open the next one at the same moment.
    mutating func rotate(at now: Date) throws -> ClosedPart {
        guard case .listening(let n) = phase else { throw TransitionError.notAllowed(from: phase, event: "rotate") }
        let closed = close(n, at: now, final: false)
        phase = .listening(part: n + 1)
        partStart = closed.end
        markers = []
        return closed
    }

    /// Every stop closes the open part as the session's last.
    mutating func stop(_ reason: StopReason, at now: Date) throws -> ClosedPart {
        guard case .listening(let n) = phase else { throw TransitionError.notAllowed(from: phase, event: "stop") }
        let closed = close(n, at: now, final: true)
        phase = .stopped(reason)
        partStart = nil
        return closed
    }

    /// Mark this moment (into the open part). nil when not listening, at the
    /// cap, or a repeat of the same kind within `RecorderStateMachine.markDebounce`.
    @discardableResult
    mutating func mark(_ kind: MarkerKind = .default, at now: Date, id: UUID = UUID()) -> WatchMarker? {
        guard isListening, let partStart, markCount < WatchTransfer.maxMarkers else { return nil }
        if let last = markers.last, last.kind == kind, abs(now.timeIntervalSince(last.at)) < RecorderStateMachine.markDebounce { return nil }
        let marker = WatchMarker(id: id, kind: kind, at: now, offset: max(0, now.timeIntervalSince(partStart)))
        markers.append(marker)
        markCount += 1
        return marker
    }

    /// Back to off (after a failed start, or once the stop was shown).
    mutating func reset() {
        self = AlwaysOnStateMachine()
    }

    /// What stops a run that is listening, checked every few seconds:
    /// battery under 15%, more than 24 hours waiting for the iPhone or under
    /// 500 MB free, quiet hours. nil = carry on. Unknown values never stop it.
    static func stopReason(battery: Float?, freeBytes: Int64?, waitingSeconds: TimeInterval,
                           inQuietHours: Bool, batteryStop: Float = batteryStopBelow) -> StopReason? {
        if let battery, battery >= 0, battery < batteryStop { return .battery }
        if waitingSeconds > maxWaiting { return .disk }
        if let freeBytes, freeBytes < diskStopBelow { return .disk }
        if inQuietHours { return .quietHours }
        return nil
    }

    private func close(_ seq: Int, at now: Date, final: Bool) -> ClosedPart {
        let start = partStart ?? now
        // The iPhone needs partStart < partEnd (§12)
        let end = max(now, start.addingTimeInterval(0.001))
        return ClosedPart(session: session ?? UUID(), seq: seq, start: start, end: end, final: final, markers: markers)
    }
}
