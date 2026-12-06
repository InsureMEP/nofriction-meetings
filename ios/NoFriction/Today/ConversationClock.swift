import Foundation

/// Always on (docs/AUTO_RECORDING.md §5.5, §6.7): splits what is heard into
/// conversations. The pure twin of the Mac's `always_on::ConversationClock`
/// (the same rules on every device; `TodayFixtureTests` replays the Rust
/// fixtures). A conversation opens at the first kept line and ends 10
/// minutes after the last, at local midnight, after 3 hours, or when Always
/// on yields, pauses or stops. Filtered lines never open one. Every input
/// carries its time and the time zone it is read in.
struct ConversationClock: Equatable, Sendable {
    /// A conversation ends this long after the last line that passed the filter
    static let silenceEnd: TimeInterval = 10 * 60
    /// …or after this long
    static let maxConversation: TimeInterval = 3 * 60 * 60
    /// A finished conversation ends this long after its last speech
    static let endPad: TimeInterval = 5
    /// A tick this long after the previous one: the device slept (or the app was held)
    static let sleepGap: TimeInterval = 30

    enum Mode: String, Codable, Sendable {
        case listening
        /// A recording took the microphone
        case yielded
        case paused
        case stopped
    }

    enum State: Equatable, Sendable {
        case idle
        /// `id`: the recording's id once its row exists
        case open(id: String?, started: Date, lastSpeech: Date)
    }

    enum Event: Equatable, Sendable {
        /// A conversation starts at this line
        case opened(started: Date)
        /// Finish it (end the recording at `endedAt`)
        case finished(id: String?, started: Date, endedAt: Date)
        /// The clock jumped
        case slept
    }

    var mode: Mode = .listening
    var state: State = .idle
    var lastTick: Date?

    /// The open conversation's id, if its row exists.
    var conversation: String? {
        if case .open(let id, _, _) = state { return id }
        return nil
    }

    var isOpen: Bool { if case .open = state { true } else { false } }

    /// The row for the open conversation was made.
    mutating func setID(_ newID: String) {
        if case .open(_, let started, let last) = state { state = .open(id: newID, started: started, lastSpeech: last) }
    }

    /// The open conversation `deleted` was deleted: drop it without
    /// finishing it, so the next kept line opens a new one. True when it was
    /// the open one (the Mac's `ConversationClock::forget`).
    @discardableResult
    mutating func forget(_ deleted: String) -> Bool {
        guard conversation == deleted else { return false }
        state = .idle
        return true
    }

    private static func endsAt(started: Date, last: Date, now: Date, timeZone: TimeZone) -> Bool {
        now.timeIntervalSince(last) >= silenceEnd
            || !TodayPlan.gregorian(timeZone).isDate(now, inSameDayAs: started)
            || now.timeIntervalSince(started) >= maxConversation
    }

    private mutating func finish() -> Event? {
        guard case .open(let id, let started, let last) = state else { return nil }
        state = .idle
        return .finished(id: id, started: started, endedAt: last.addingTimeInterval(Self.endPad))
    }

    /// A final segment at `at`; `kept` = it passed the transcript filter.
    mutating func segment(at: Date, kept: Bool, timeZone: TimeZone = .current) -> [Event] {
        var out: [Event] = []
        guard kept, mode == .listening else { return out }
        if case .open(_, let started, let last) = state, Self.endsAt(started: started, last: last, now: at, timeZone: timeZone) {
            if let e = finish() { out.append(e) }
        }
        switch state {
        case .open(let id, let started, let last):
            if at > last { state = .open(id: id, started: started, lastSpeech: at) }
        case .idle:
            state = .open(id: nil, started: at, lastSpeech: at)
            out.append(.opened(started: at))
        }
        return out
    }

    /// The periodic tick. A jump of more than 30 s since the last one: the
    /// conversation finishes at its last speech.
    mutating func tick(_ now: Date, timeZone: TimeZone = .current) -> [Event] {
        var out: [Event] = []
        let slept = lastTick.map { now.timeIntervalSince($0) > Self.sleepGap } ?? false
        lastTick = now
        if slept {
            if let e = finish() { out.append(e) }
            out.append(.slept)
            return out
        }
        if case .open(_, let started, let last) = state, Self.endsAt(started: started, last: last, now: now, timeZone: timeZone) {
            if let e = finish() { out.append(e) }
        }
        return out
    }

    /// The end rules at `now` with no sleep check: a watch session's clock
    /// runs on its parts' own time (docs/AUTO_RECORDING.md §8.3), so the
    /// time between two parts is never a jump.
    mutating func settle(_ now: Date, timeZone: TimeZone = .current) -> [Event] {
        guard case .open(_, let started, let last) = state,
              Self.endsAt(started: started, last: last, now: now, timeZone: timeZone) else { return [] }
        return finish().map { [$0] } ?? []
    }

    /// A kept line ended at `at`: the open conversation lasts at least until
    /// then. Never opens or splits one.
    mutating func extend(_ at: Date, timeZone: TimeZone = .current) {
        guard mode == .listening, case .open(let id, let started, let last) = state else { return }
        if at > last && at >= started && !Self.endsAt(started: started, last: last, now: at, timeZone: timeZone) {
            state = .open(id: id, started: started, lastSpeech: at)
        }
    }

    /// A recording takes the microphone.
    mutating func yieldNow() -> [Event] { setMode(.yielded) }
    mutating func pause() -> [Event] { setMode(.paused) }
    mutating func stop() -> [Event] { setMode(.stopped) }
    /// Listening again (after a recording, or turned back on).
    mutating func resume() { mode = .listening }

    private mutating func setMode(_ mode: Mode) -> [Event] {
        self.mode = mode
        return finish().map { [$0] } ?? []
    }
}
