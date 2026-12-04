import Foundation
import UserNotifications

/// The watch's Today notifications (docs/AUTO_RECORDING.md §8.4): for each
/// of today's meetings on the watch, "<title> is starting" / "Tap to record
/// it." at start − 1 minute, scheduled as soon as the plan arrives. A tap
/// opens the app and starts an ordinary recording for it. None while Always
/// on listens: then the iPhone gives that stretch to the meeting by itself.
@MainActor
enum WatchTodayNotifier {
    nonisolated static let category = "WATCH_TODAY"
    nonisolated static let idPrefix = "watch-today-"
    nonisolated static let itemKey = "item"
    /// How long before the start it arrives
    nonisolated static let lead: TimeInterval = 60

    /// The meetings that get one: on the watch, ticked, still planned, and
    /// not yet past start − 1 minute.
    nonisolated static func due(_ items: [WatchTodayItem], now: Date) -> [WatchTodayItem] {
        items.filter { $0.onWatch && $0.record && $0.state == "planned" && $0.start.addingTimeInterval(-lead) > now }
    }

    /// Plan them again from the latest list (only with permission already granted).
    static func plan(_ items: [WatchTodayItem], alwaysOnListening: Bool, now: Date = Date()) async {
        let center = UNUserNotificationCenter.current()
        let pending = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(idPrefix) }
        center.removePendingNotificationRequests(withIdentifiers: pending)
        guard !alwaysOnListening else { return }
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional else { return }
        for item in due(items, now: now) {
            let content = UNMutableNotificationContent()
            content.title = "\(item.title) is starting"
            content.body = "Tap to record it."
            content.categoryIdentifier = category
            content.userInfo = [itemKey: item.id]
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: max(1, item.start.addingTimeInterval(-lead).timeIntervalSince(now)),
                                                            repeats: false)
            try? await center.add(UNNotificationRequest(identifier: idPrefix + item.id, content: content, trigger: trigger))
        }
    }

    /// Meetings on the watch that started between two checks (the haptic
    /// "Recording <title>" under Always on).
    nonisolated static func started(_ items: [WatchTodayItem], after: Date, upTo now: Date) -> [WatchTodayItem] {
        items.filter { $0.onWatch && $0.record && $0.state == "planned" && $0.start > after && $0.start <= now }
    }

    /// The next one's start, for the complication ("Next 10:00").
    nonisolated static func next(_ items: [WatchTodayItem], now: Date) -> Date? {
        items.filter { $0.onWatch && $0.record && $0.state == "planned" && $0.start > now }.map(\.start).min()
    }
}
