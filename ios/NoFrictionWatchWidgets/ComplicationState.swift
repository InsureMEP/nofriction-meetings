import Foundation

// Compiled into the Apple Watch app (which writes it) and the watch widget
// extension (which reads it): what the complication shows
// (docs/AUTO_RECORDING.md §8.6). No titles: the watch face is visible to
// others. No network, no speech (policy guard check 1).

/// Always on on or off, and when the next meeting recorded on the watch starts.
struct ComplicationState: Equatable, Sendable {
    var alwaysOn: Bool
    /// The next watch Today item's start (Rectangular only: "Next 10:00")
    var next: Date?

    /// Shared by the watch app and its widget extension
    static let appGroup = "group.com.nofriction.meetings.watch"
    /// Opens the app at Always on (its start confirmation when it is off)
    static let url = URL(string: "nofriction-watch://always-on")!

    enum Key {
        static let alwaysOn = "complicationAlwaysOn"
        static let next = "complicationNext"
    }

    static var defaults: UserDefaults? { UserDefaults(suiteName: appGroup) }

    static func read(_ defaults: UserDefaults? = ComplicationState.defaults) -> ComplicationState {
        let next = defaults?.object(forKey: Key.next) as? Double
        return ComplicationState(alwaysOn: defaults?.bool(forKey: Key.alwaysOn) ?? false,
                                 next: next.map(Date.init(timeIntervalSince1970:)))
    }

    /// Write it; true when it changed (the widget timelines are reloaded then).
    @discardableResult
    func write(_ defaults: UserDefaults? = ComplicationState.defaults) -> Bool {
        guard let defaults, Self.read(defaults) != self else { return false }
        defaults.set(alwaysOn, forKey: Key.alwaysOn)
        if let next {
            defaults.set(next.timeIntervalSince1970, forKey: Key.next)
        } else {
            defaults.removeObject(forKey: Key.next)
        }
        return true
    }

    /// "Next 10:00", in the watch's time format
    func nextText(timeZone: TimeZone = .current) -> String? {
        guard let next else { return nil }
        let f = DateFormatter()
        f.timeZone = timeZone
        f.timeStyle = .short
        f.dateStyle = .none
        return "Next \(f.string(from: next))"
    }
}
