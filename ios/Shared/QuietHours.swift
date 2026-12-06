import Foundation

// Compiled into the iPhone app and the Apple Watch app: the watch stops
// Always on at quiet hours too (docs/AUTO_RECORDING.md §5.5, §8.1); the
// iPhone sends the setting in the application context.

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
        let c = gregorian(timeZone).dateComponents([.hour, .minute, .second], from: now)
        // Seconds of the day against whole minutes, as the Mac compares NaiveTimes
        let t = (c.hour ?? 0) * 3600 + (c.minute ?? 0) * 60 + (c.second ?? 0)
        let (a, b) = (start * 60, end * 60)
        return a < b ? (t >= a && t < b) : (t >= a || t < b)
    }

    static func gregorian(_ timeZone: TimeZone) -> Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = timeZone
        return c
    }

    /// The next moment quiet hours end after `now` (for "Quiet hours are over").
    static func nextEnd(_ value: String, after now: Date, timeZone: TimeZone = .current) -> Date? {
        guard let parsed = (try? parse(value)) ?? nil else { return nil }
        let end = parsed.end
        let cal = gregorian(timeZone)
        return cal.nextDate(after: now, matching: DateComponents(hour: end / 60, minute: end % 60, second: 0), matchingPolicy: .nextTime)
    }
}
