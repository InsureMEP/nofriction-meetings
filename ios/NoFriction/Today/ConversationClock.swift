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

/// Quiet hours (E6): `"off"` or `"HH:MM-HH:MM"`, 00:00 to 23:59, start ≠ end.
enum QuietHours {
    struct Invalid: Error, Equatable {}

    static let off = "off"
    static let defaultSpan = "21:00-07:00"

    /// nil for "off"; minutes of the day for the start and the end.
    static func parse(_ value: String) throws -> (start: Int, end: Int)? {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if v == off { return nil }
        guard let dash = v.firstIndex(of: "-") else { throw Invalid() }
        func minutes(_ s: Substring) throws -> Int {
            let s = s.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let colon = s.firstIndex(of: ":") else { throw Invalid() }
            let h = s[..<colon], m = s[s.index(after: colon)...]
            guard h.utf8.count == 2, m.utf8.count == 2, let hh = UInt(h), let mm = UInt(m), hh < 24, mm < 60 else { throw Invalid() }
            return Int(hh) * 60 + Int(mm)
        }
        let start = try minutes(v[..<dash]), end = try minutes(v[v.index(after: dash)...])
        guard start != end else { throw Invalid() }
        return (start, end)
    }

    /// Is `now` inside quiet hours? Spans can cross midnight ("21:00-07:00");
    /// the start minute is inside, the end minute isn't.
    static func contains(_ value: String, now: Date, timeZone: TimeZone = .current) throws -> Bool {
        guard let span = try parse(value) else { return false }
        let (start, end) = span
        let c = TodayPlan.gregorian(timeZone).dateComponents([.hour, .minute, .second], from: now)
        // Seconds of the day against whole minutes, as the Mac compares NaiveTimes
        let t = (c.hour ?? 0) * 3600 + (c.minute ?? 0) * 60 + (c.second ?? 0)
        let (a, b) = (start * 60, end * 60)
        return a < b ? (t >= a && t < b) : (t >= a || t < b)
    }

    /// The next moment quiet hours end after `now` (for "Quiet hours are over").
    static func nextEnd(_ value: String, after now: Date, timeZone: TimeZone = .current) -> Date? {
        guard let parsed = (try? parse(value)) ?? nil else { return nil }
        let end = parsed.end
        let cal = TodayPlan.gregorian(timeZone)
        return cal.nextDate(after: now, matching: DateComponents(hour: end / 60, minute: end % 60, second: 0), matchingPolicy: .nextTime)
    }
}
