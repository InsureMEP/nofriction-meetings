import BackgroundTasks
import Foundation
import Observation
import UserNotifications

/// Today starting by itself on iPhone and iPad (docs/AUTO_RECORDING.md
/// §7.3). iOS doesn't let an app start the microphone from the background,
/// so an item starts:
/// 1. by itself when the app is in front at its start (a check every 15 s
///    while active, and at every `scenePhase` change);
/// 2. by itself under Always on (the microphone is already on: the
///    recording takes the same engine);
/// 3. with one tap otherwise: a time-sensitive notification at start − 1
///    min, whose tap starts it with no sheet.
/// An item still not started at its end − 5 min is Missed. The plan is
/// also made by a background refresh task at 04:00 (best effort).
@MainActor
@Observable
final class TodayScheduler {
    nonisolated static let refreshTaskID = "com.nofriction.meetings.today"
    nonisolated static let category = "TODAY_START"
    nonisolated static let startedCategory = "TODAY_RECORDING"
    nonisolated static let idPrefix = "today-start-"
    nonisolated static let itemKey = "planItem"
    /// iOS keeps 64 pending notifications per app: Today takes at most 30,
    /// the routine's reminders keep their 24, and 10 stay free
    nonisolated static let maxNotifications = 30

    struct Env {
        var now: () -> Date
        var isInFront: @MainActor () -> Bool
        /// What is recording now, as Today sees it
        var active: @MainActor () -> TodayPlan.ActiveRecording
        var alwaysOnListening: @MainActor () -> Bool
        /// Start the item's recording: its meeting, or why not
        var start: @MainActor (TodayPlan.Item) async -> Result<UUID, RecordingSession.StartFailure>
        /// Stop the recording that runs (back to back)
        var stop: @MainActor () async -> Void
        /// Replace the pending Today notifications with these
        var schedule: @MainActor ([UNNotificationRequest]) async -> Void
        var notify: @MainActor (_ id: String, _ title: String, _ body: String) -> Void
        /// A tap started it: the app is in front, so the reminder shows in it, not as a second notification
        var remind: @MainActor (_ text: String) -> Void = { _ in }
        var tickInterval: Duration = .seconds(15)
        /// Settings → Quiet hours ("off" or "HH:MM-HH:MM")
        var quietHours: @MainActor () -> String = {
            UserDefaults.standard.string(forKey: AlwaysOnController.Keys.quietHours) ?? QuietHours.off
        }
        var timeZone: () -> TimeZone = { .current }
    }

    let store: TodayStore
    @ObservationIgnored var env: Env
    @ObservationIgnored private var lastTick: Date?
    @ObservationIgnored private var loop: Task<Void, Never>?
    @ObservationIgnored private var ticking = false
    /// Quiet hours started (automatic Your day, §5.7), whether Always on listens or not
    @ObservationIgnored var onQuietHoursStarted: ((Date) -> Void)?
    /// Whether the last check was in quiet hours (nil before the first)
    @ObservationIgnored private var wasQuiet: Bool?
    init(store: TodayStore, env: Env) {
        self.store = store
        self.env = env
        store.onChange = { [weak self] in
            guard let self else { return }
            Task { await self.replanNotifications() }
        }
    }

    // MARK: The check

    /// Once: what's due, then act on it.
    func tick() async {
        noticeQuietHours()
        guard store.isEnabled, !ticking else { return }
        ticking = true
        defer { ticking = false }
        let now = env.now()
        if store.items.first.map({ $0.day != store.today }) ?? true { store.reload() }
        let actions = TodayPlan.dueAction(store.items.map(\.value), now: now, active: env.active(),
                                          device: TodayStore.device, lastTick: lastTick)
        lastTick = now
        let canStart = env.isInFront() || env.alwaysOnListening()
        for action in actions {
            switch action {
            case .start(let id):
                guard canStart else { continue }
                await start(id)
            case .switchTo(_, let to):
                guard canStart else { continue }
                await env.stop()
                await start(to)
            case .miss(let id, let reason, let with):
                let title = store.item(id)?.title ?? "a meeting"
                store.miss(id, reason: reason)
                switch reason {
                case .busyUser:
                    env.notify("today-missed-\(id)", "Didn't record \(title)", "You were recording.")
                case .overlap:
                    let other = with.flatMap { store.item($0)?.title } ?? "Another meeting"
                    env.notify("today-missed-\(id)", "Didn't record \(title)", "\(other) was recording.")
                case .asleep, .startFailed, .mic, .model:
                    break
                }
            case .hardStop:
                // The recording's end detector shows the countdown at the event's end + 30 min
                break
            }
        }
    }

    /// Quiet hours starting, seen at every check (the Mac's
    /// `day_notes::auto::tick_app`). A launch already in quiet hours isn't a start.
    private func noticeQuietHours() {
        let now = env.now()
        let quiet = (try? QuietHours.contains(env.quietHours(), now: now, timeZone: env.timeZone())) == true
        if wasQuiet == false, quiet { onQuietHoursStarted?(now) }
        wasQuiet = quiet
    }

    /// A notification's tap, or a due check: start this item now (no sheet).
    /// `fromTap`: the tap's notification already said to tell people, so
    /// the reminder shows in the app and no "Recording …" notification follows (A-5).
    func start(_ id: String, fromTap: Bool = false) async {
        guard let item = store.beginStart(id) else { return }
        switch await env.start(item) {
        case .success(let meetingID):
            store.started(id, meetingID: meetingID)
            if fromTap {
                env.remind("Tell people you're recording.")
            } else {
                env.notify("today-started", "Recording \(item.title)", "Tell people you're recording. Tap to open noFriction.")
            }
        case .failure(let failure):
            let reason: TodayPlan.MissReason = switch failure {
            case .microphone: .mic
            case .busy: .busyUser
            case .failed: .startFailed
            }
            store.miss(id, reason: reason)
            env.notify("today-failed-\(id)", "Couldn't record \(item.title)", reason.label)
        }
    }

    /// The `TODAY_START` notification was tapped: the app is in front now.
    func notificationTapped(itemID: String) async {
        guard let item = store.item(itemID), item.itemState == .planned else { return }
        if case .owner = env.active() { return }
        if case .today = env.active() { await env.stop() }
        await start(itemID, fromTap: true)
    }

    // MARK: When it checks

    /// `scenePhase` changed: plan if it's the first time today, check at
    /// once, and keep checking every 15 s while in front (or under Always on).
    func sceneChanged(active: Bool) async {
        if active { store.planIfDue(.front, inFront: true) }
        await tick()
        if active || env.alwaysOnListening() { startLoop() } else { stopLoop() }
        await replanNotifications()
    }

    func startLoop() {
        guard loop == nil else { return }
        loop = Task { [weak self] in
            while !Task.isCancelled {
                guard let interval = self?.env.tickInterval else { return }
                try? await Task.sleep(for: interval)
                guard let self, !Task.isCancelled else { return }
                // Under Always on in the background the app keeps running; otherwise stop when away
                guard self.env.isInFront() || self.env.alwaysOnListening() else {
                    self.stopLoop()
                    return
                }
                await self.tick()
            }
        }
    }

    func stopLoop() {
        loop?.cancel()
        loop = nil
    }

    // MARK: Notifications

    /// Plan the one-tap notifications again (after every change).
    func replanNotifications() async {
        let requests = store.isEnabled ? Self.requests(store.items.map(\.value), now: env.now()) : []
        await env.schedule(requests)
    }

    /// "<title> is starting" / "Tap to record it. Tell people you're recording." at start − 1 min, for the
    /// planned items this device records, soonest first, at most 30.
    nonisolated static func requests(_ items: [TodayPlan.Item], now: Date, calendar: Calendar = .current) -> [UNNotificationRequest] {
        items
            .filter { $0.state == .planned && $0.record && $0.recordOn == TodayStore.device
                && $0.startAt.addingTimeInterval(-TodayPlan.startEarly) > now }
            .sorted { $0.startAt < $1.startAt }
            .prefix(maxNotifications)
            .map { item in
                let content = UNMutableNotificationContent()
                content.title = "\(item.title) is starting"
                content.body = Self.startBody(item)
                content.categoryIdentifier = category
                content.userInfo = [itemKey: item.id]
                content.sound = .default
                content.interruptionLevel = .timeSensitive
                let fire = item.startAt.addingTimeInterval(-TodayPlan.startEarly)
                let parts = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: fire)
                return UNNotificationRequest(identifier: idPrefix + item.id, content: content,
                                             trigger: UNCalendarNotificationTrigger(dateMatching: parts, repeats: false))
            }
    }

    /// What a start notification says: the tap records, and to tell people (A-13)
    nonisolated static func startBody(_ item: TodayPlan.Item) -> String {
        let body = "Tap to record it. Tell people you're recording."
        return item.screens == .ask ? body + " Capture screen is on the Record screen." : body
    }

    /// Live: all Today start notifications removed, these added.
    static func liveSchedule(_ requests: [UNNotificationRequest]) async {
        let center = UNUserNotificationCenter.current()
        let ids = await center.pendingNotificationRequests().map(\.identifier).filter { $0.hasPrefix(idPrefix) }
        if !ids.isEmpty { center.removePendingNotificationRequests(withIdentifiers: ids) }
        let status = await center.notificationSettings().authorizationStatus
        guard status == .authorized || status == .provisional || status == .ephemeral else { return }
        for r in requests { try? await center.add(r) }
    }

    static func postNow(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.categoryIdentifier = startedCategory
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    // MARK: Background refresh at 04:00 (best effort: iOS decides)

    /// Before the app finishes launching.
    static func registerRefresh(_ handler: @escaping @MainActor () async -> Void) {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: refreshTaskID, using: nil) { task in
            let work = Task { @MainActor in
                await handler()
                scheduleRefresh()
                task.setTaskCompleted(success: true)
            }
            task.expirationHandler = { work.cancel() }
        }
    }

    /// The next 04:00. The Simulator refuses; nothing else depends on it.
    static func scheduleRefresh(now: Date = .now, calendar: Calendar = .current) {
        let request = BGAppRefreshTaskRequest(identifier: refreshTaskID)
        request.earliestBeginDate = calendar.nextDate(after: now, matching: DateComponents(hour: TodayPlan.planHour, minute: 0),
                                                      matchingPolicy: .nextTime)
        try? BGTaskScheduler.shared.submit(request)
    }
}
