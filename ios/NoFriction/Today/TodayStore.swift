import Foundation
import Observation
import SwiftData
import UserNotifications

/// Today on iPhone and iPad (docs/AUTO_RECORDING.md §5.1-5.4, §7.2): the
/// day's plan in SwiftData. The only writer of `PlanItem` and `TodayRule`,
/// on the main actor: planning is one synchronous step (read the calendar,
/// `TodayPlan.makePlan`, write), so a launch and a foreground at the same
/// moment make one plan, and an item starts at most once (`beginStart`
/// checks its state and moves it in the same step).
@MainActor
@Observable
final class TodayStore {
    enum Keys {
        static let enabled = "todayEnabled"
        static let noticeAccepted = "todayNoticeAccepted"
        static let lastPlanDay = "todayLastPlanDay"
    }

    enum TodayError: LocalizedError, Equatable {
        case noticeRequired, notFound, alreadyStarted, calendarDenied
        case invalid(String)
        case limit(String)

        var errorDescription: String? {
            switch self {
            case .noticeRequired: "Accept the Today notice first."
            case .notFound: "That meeting isn't on today's list."
            case .alreadyStarted: "That meeting already started."
            case .calendarDenied: "noFriction can't read your calendar."
            case .invalid(let what): "That \(what) can't be used."
            case .limit: "You have \(TodayPlan.maxRules) rules. Delete one first."
            }
        }
    }

    /// What the store reads outside itself (tests script it).
    struct Env {
        var calendarAuthorized: @MainActor () -> Bool
        /// The day's timed events (at most 40) and how many more there were
        var readDay: @MainActor (_ start: Date, _ end: Date) -> (events: [TodayPlan.Event], more: Int)
        var now: () -> Date
        var timeZone: () -> TimeZone
        /// Today syncs with a Mac (E2: Pro, a paired Mac that syncs Today):
        /// Record on offers the Mac and a new item's device follows §5.4
        var paired: @MainActor () -> Bool
        /// This iPhone has ever synced with a Mac ("Usually recorded on your Mac")
        var everSyncedWithMac: @MainActor () -> Bool
        var defaults: UserDefaults
        /// The plan was made with the app away: "Today: 4 meetings, 3 will record"
        var notify: @MainActor (_ title: String, _ body: String) -> Void

        static func live(isPro: @escaping @MainActor () -> Bool = { false }) -> Env {
            Env(calendarAuthorized: { CalendarService.shared.isAuthorized },
                readDay: { start, end in
                    let read = CalendarService.shared.timedEvents(from: start, to: end)
                    return (read.events.map(\.planEvent), read.more)
                },
                now: Date.init,
                timeZone: { .current },
                paired: { isPro() && SyncStore.all().contains { $0.todaySync == true } },
                everSyncedWithMac: { SyncStore.all().contains { $0.lastSyncedAt != nil } },
                defaults: .standard,
                notify: { title, body in TodayScheduler.postNow(id: "today-plan", title: title, body: body) })
        }
    }

    /// This device in `RecordOn` terms (the iPad records as this device too)
    nonisolated static let device = TodayPlan.RecordOn.iphone

    @ObservationIgnored var env: Env
    @ObservationIgnored let context: ModelContext
    /// Today's items, by start
    private(set) var items: [PlanItem] = []
    /// "+N more in your calendar"
    private(set) var more = 0
    /// Why the plan couldn't be read ("noFriction can't read your calendar")
    private(set) var problem: String?
    private(set) var rules: [TodayRule] = []
    /// Bumped on every change: the scheduler plans its notifications again
    private(set) var revision = 0
    @ObservationIgnored var onChange: (() -> Void)?
    /// A plan was made for `day` (automatic Your day for the day before, §5.7)
    @ObservationIgnored var onPlanned: ((String) -> Void)?
    /// The plan notice's title goes on Always on's pending "Quiet hours are
    /// over" reminder instead (true: merged, post nothing; A-5)
    @ObservationIgnored var mergePlanNotice: ((String) -> Bool)?

    init(context: ModelContext, env: Env = .live()) {
        self.context = context
        self.env = env
        reload()
    }

    var isEnabled: Bool { env.defaults.bool(forKey: Keys.enabled) }
    /// Today syncs with a Mac: Record on offers it (§5.4)
    var paired: Bool { env.paired() }
    var noticeAccepted: Bool { env.defaults.bool(forKey: Keys.noticeAccepted) }
    var today: String { TodayPlan.localDay(env.now(), timeZone: env.timeZone()) }

    // MARK: On and off

    /// Plan today from my calendar. Turning it on needs the Today notice,
    /// accepted now or before on this device (§5.6), and makes today's plan at once.
    func setEnabled(_ on: Bool, noticeAccepted accepted: Bool = false) throws {
        if on {
            if accepted { env.defaults.set(true, forKey: Keys.noticeAccepted) }
            guard noticeAccepted else { throw TodayError.noticeRequired }
        }
        env.defaults.set(on, forKey: Keys.enabled)
        if on {
            plan(notify: false)
        } else {
            changed()
        }
    }

    /// The Today notice's Continue (Settings and the Record tab's offer):
    /// calendar access if never asked, notifications in context, then on.
    static func acceptNotice(_ store: TodayStore) async throws {
        if !CalendarService.shared.isAuthorized && !CalendarService.shared.isDenied {
            _ = await CalendarService.shared.requestAccess()
        }
        let center = UNUserNotificationCenter.current()
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert, .sound])
        }
        try store.setEnabled(true, noticeAccepted: true)
    }

    // MARK: The plan

    /// Make today's plan if this trigger is the first of the day (§5.1).
    @discardableResult
    func planIfDue(_ trigger: TodayPlan.Trigger, inFront: Bool) -> Bool {
        guard isEnabled else { return false }
        let now = env.now()
        guard TodayPlan.planDue(lastPlanDay: env.defaults.string(forKey: Keys.lastPlanDay), now: now,
                                timeZone: env.timeZone(), trigger: trigger) else {
            if items.first?.day != today { reload() }
            return false
        }
        return plan(notify: !inFront)
    }

    /// Read the day again and merge (also when the list is opened).
    /// `notify`: say what the plan is in a notification (the app is away).
    @discardableResult
    func plan(notify: Bool) -> Bool {
        guard isEnabled else { return false }
        guard env.calendarAuthorized() else {
            problem = TodayError.calendarDenied.errorDescription
            reload()
            return false
        }
        problem = nil
        let now = env.now(), tz = env.timeZone()
        let day = TodayPlan.localDay(now, timeZone: tz)
        let (start, end) = TodayPlan.dayBounds(of: now, timeZone: tz)
        let read = env.readDay(start, end)
        let existing = fetchItems(day: day)
        let snapshot = Dictionary(existing.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
        let ctx = TodayPlan.Context(day: day, dayStart: start, dayEnd: end, now: now, device: Self.device,
                                    paired: env.paired(), screensLink: .none, screensOther: .none)
        let outcome = TodayPlan.makePlan(events: read.events, past: pastRecordings(now: now),
                                         rules: fetchRules().compactMap(\.rule), existing: existing.map(\.value),
                                         ctx: ctx, newID: { UUID().uuidString })
        upsert(outcome.items, unlessChangedFrom: snapshot)
        // Days older than 30 go, on both devices (a synced item's gone travels at the next sync, §9)
        if let keep = TodayPlan.keepFromDay(day) {
            for old in (try? context.fetch(FetchDescriptor<PlanItem>(predicate: #Predicate { $0.day < keep }))) ?? [] {
                context.delete(old)
            }
        }
        guard (try? context.save()) != nil else {
            // No partial plan: the next trigger tries again
            context.rollback()
            reload()
            return false
        }
        more = outcome.more + read.more
        env.defaults.set(day, forKey: Keys.lastPlanDay)
        reload()
        onPlanned?(day)
        if notify, let notice = TodayPlan.planNotice(items.map(\.value), device: Self.device),
           mergePlanNotice?(notice.title) != true {
            env.notify(notice.title, notice.body)
        }
        changed()
        return true
    }

    /// Write items: matched by id, else by day + event key (never two rows
    /// for one meeting), else inserted. A row whose state moved since
    /// `snapshot` was read (it started meanwhile) is left as it is.
    func upsert(_ values: [TodayPlan.Item], unlessChangedFrom snapshot: [String: String] = [:]) {
        for v in values {
            let id = v.id, day = v.day, key = v.eventKey
            let row = (try? context.fetch(FetchDescriptor<PlanItem>(predicate: #Predicate { $0.id == id })))?.first
                ?? (try? context.fetch(FetchDescriptor<PlanItem>(predicate: #Predicate { $0.day == day && $0.eventKey == key })))?.first
            if let row {
                if let seen = snapshot[row.id], seen != row.state { continue }
                var v = v
                v.id = row.id
                row.update(from: v)
            } else {
                context.insert(PlanItem(v))
            }
        }
    }

    func reload() {
        items = fetchItems(day: today)
        rules = fetchRules()
    }

    func item(_ id: String) -> PlanItem? { items.first { $0.id == id } ?? fetchItem(id) }

    /// Items to show: today's, not canceled ones last.
    var visibleItems: [PlanItem] { items.filter { $0.itemState != .canceled } }

    /// "Usually recorded on your Mac": a call link, and this iPhone has synced with a Mac (§5.4)
    func usuallyOnMac(_ item: PlanItem) -> Bool { item.meetingURL != nil && env.everSyncedWithMac() }

    // MARK: Changing an item (§12)

    struct Patch: Equatable {
        var record: Bool?
        var recordOn: TodayPlan.RecordOn?
        var screens: TodayPlan.Screens?
        var kind: RecordingKind?
        /// Some(nil) clears it
        var notebook: String??
    }

    func setItem(_ id: String, _ patch: Patch) throws {
        guard let row = fetchItem(id), row.day == today else { throw TodayError.notFound }
        let state = row.itemState
        if state != .planned {
            // Only the type and notebook of the recording being made
            guard state == .recording, patch.record == nil, patch.recordOn == nil, patch.screens == nil else {
                throw TodayError.alreadyStarted
            }
        }
        if let on = patch.recordOn {
            guard Self.offers(on, paired: env.paired()) else { throw TodayError.invalid("device") }
            row.recordOn = on.rawValue
            // Screens this device can't do become None (an iPhone can't capture a Mac window)
            let screens = TodayPlan.Screens(rawValue: row.screens) ?? TodayPlan.Screens.none
            if !Self.screens(for: on).contains(screens) { row.screens = TodayPlan.Screens.none.rawValue }
        }
        if let screens = patch.screens {
            let on = TodayPlan.RecordOn(rawValue: row.recordOn) ?? Self.device
            guard Self.screens(for: on).contains(screens) else { throw TodayError.invalid("screens") }
            row.screens = screens.rawValue
        }
        if let record = patch.record { row.record = record }
        if let kind = patch.kind { row.recordingKind = kind.rawValue }
        if let notebook = patch.notebook { row.notebook = Notebook.normalize(notebook) }
        if state == .planned {
            row.userSet = true
            row.why = TodayPlan.Why.picked.rawValue
        }
        row.modifiedAt = env.now()
        try context.save()
        reload()
        changed()
    }

    /// Record on choices here: this iPhone, its watch (when it can listen),
    /// and the Mac when Today syncs with it (§5.4)
    static func offers(_ on: TodayPlan.RecordOn, paired: Bool) -> Bool {
        switch on {
        case .iphone: true
        case .watch: AlwaysOnController.watchListeningAvailable
        case .mac: paired
        }
    }

    /// The Screens choices of a device: the Mac's, or None / Ask me (§7.4); the watch has none
    nonisolated static func screens(for on: TodayPlan.RecordOn) -> [TodayPlan.Screens] {
        switch on {
        case .mac: [.none, .whole, .window]
        case .iphone: [.none, .ask]
        case .watch: [.none]
        }
    }

    /// Sync brought plan items or rules from the Mac: show them, plan the notifications again
    func syncedChanges() {
        reload()
        changed()
    }

    // MARK: Starting and finishing

    /// The one place an item starts: planned → recording, in one step on the
    /// main actor. nil when it already started, changed or isn't due here.
    func beginStart(_ id: String) -> TodayPlan.Item? {
        guard let row = fetchItem(id), row.itemState == .planned, row.record,
              let next = try? TodayPlan.advance(.planned, to: .recording) else { return nil }
        row.state = next.rawValue
        row.modifiedAt = env.now()
        guard (try? context.save()) != nil else {
            context.rollback()
            return nil
        }
        reload()
        changed()
        return row.value
    }

    func started(_ id: String, meetingID: UUID) {
        guard let row = fetchItem(id) else { return }
        row.meetingID = meetingID.uuidString
        try? context.save()
        reload()
    }

    /// The recording of a Today item stopped (whatever stopped it).
    func recorded(_ meeting: Meeting) {
        guard let id = meeting.planItemID, let row = fetchItem(id), row.itemState == .recording else { return }
        row.state = TodayPlan.ItemState.recorded.rawValue
        row.meetingID = meeting.id.uuidString
        row.modifiedAt = env.now()
        try? context.save()
        reload()
        changed()
    }

    /// A recording made on the watch for a Today item arrived (its
    /// `planItemId`, docs/AUTO_RECORDING.md §8.4): it gets the item's title,
    /// type and notebook (what the watch didn't set), and the item is Recorded.
    func watchRecorded(_ id: String, meeting: Meeting) {
        guard let row = fetchItem(id) else { return }
        // Forward only (planned → recording → recorded); a Missed item stays Missed
        var state = row.itemState
        if state == .planned, let next = try? TodayPlan.advance(state, to: .recording) { state = next }
        guard let recorded = try? TodayPlan.advance(state, to: .recorded) else { return }
        meeting.planItemID = row.id
        meeting.startedBy = Meeting.StartedBy.today
        if meeting.recordingKind == nil || meeting.kind == .meeting, let kind = row.recordingKind { meeting.recordingKind = kind }
        if meeting.courseName == nil { meeting.courseName = Notebook.normalize(row.notebook) }
        if RecordingSession.isDefaultTitle(meeting.title) { meeting.title = row.title }
        row.state = recorded.rawValue
        row.meetingID = meeting.id.uuidString
        row.modifiedAt = env.now()
        try? context.save()
        reload()
        changed()
    }

    func miss(_ id: String, reason: TodayPlan.MissReason) {
        guard let row = fetchItem(id), let next = try? TodayPlan.advance(row.itemState, to: .missed) else { return }
        row.state = next.rawValue
        row.reason = reason.rawValue
        row.modifiedAt = env.now()
        try? context.save()
        reload()
        changed()
    }

    // MARK: Rules (E1)

    /// Always or never record a series, a person, or meetings with a call
    /// link. A series must be one of today's events; a person an attendee of
    /// one (§12). At most 200; adding one again changes it.
    func addRule(kind: TodayPlan.RuleKind, value raw: String, label: String, action: TodayPlan.RuleAction,
                 recordOn: TodayPlan.RecordOn = TodayStore.device, screens: TodayPlan.Screens = .none) throws {
        let value: String
        switch kind {
        case .series:
            value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty, value.count <= 512,
                  items.contains(where: { $0.eventID == value || TodayPlan.externalID(ofKey: $0.eventKey) == value }) else {
                throw TodayError.invalid("rule")
            }
        case .person:
            value = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard value.contains("@"), value.count <= 254, attendeesToday().contains(value) else { throw TodayError.invalid("rule") }
        case .callLink:
            value = ""
        }
        guard Self.offers(recordOn, paired: env.paired()) || recordOn == Self.device else { throw TodayError.invalid("rule") }
        let now = env.now()
        let kindRaw = kind.rawValue
        if let existing = (try? context.fetch(FetchDescriptor<TodayRule>(predicate: #Predicate { $0.kind == kindRaw && $0.value == value })))?.first {
            existing.action = action.rawValue
            existing.label = String(label.prefix(TodayPlan.maxTitle))
            existing.recordOn = recordOn.rawValue
            existing.screens = screens.rawValue
            existing.modifiedAt = now
        } else {
            guard fetchRules().count < TodayPlan.maxRules else { throw TodayError.limit("rules") }
            context.insert(TodayRule(TodayPlan.Rule(id: UUID().uuidString, syncID: UUID().uuidString, kind: kind, value: value,
                                                    label: String(label.prefix(TodayPlan.maxTitle)), action: action,
                                                    recordOn: recordOn, screens: screens, createdAt: now, modifiedAt: now)))
        }
        try context.save()
        plan(notify: false)
        reload()
    }

    func deleteRule(_ id: String) {
        guard let rule = (try? context.fetch(FetchDescriptor<TodayRule>(predicate: #Predicate { $0.id == id })))?.first else { return }
        context.delete(rule)
        try? context.save()
        plan(notify: false)
        reload()
    }

    /// The other attendees of today's events, with names, for "Always record meetings with <name>"
    func attendees(of item: PlanItem) -> [TodayPlan.Attendee] {
        guard env.calendarAuthorized() else { return [] }
        let (start, end) = TodayPlan.dayBounds(of: env.now(), timeZone: env.timeZone())
        return env.readDay(start, end).events.first { $0.eventID == item.eventID }?.attendees.filter { !$0.email.isEmpty } ?? []
    }

    private func attendeesToday() -> Set<String> {
        guard env.calendarAuthorized() else { return [] }
        let (start, end) = TodayPlan.dayBounds(of: env.now(), timeZone: env.timeZone())
        return Set(env.readDay(start, end).events.flatMap { $0.attendees.map { $0.email.lowercased() } })
    }

    // MARK: Reads

    private func fetchItems(day: String) -> [PlanItem] {
        let rows = (try? context.fetch(FetchDescriptor<PlanItem>(predicate: #Predicate { $0.day == day }))) ?? []
        return rows.sorted { a, b in a.startAt != b.startAt ? a.startAt < b.startAt : a.title < b.title }
    }

    private func fetchItem(_ id: String) -> PlanItem? {
        (try? context.fetch(FetchDescriptor<PlanItem>(predicate: #Predicate { $0.id == id })))?.first
    }

    private func fetchRules() -> [TodayRule] {
        ((try? context.fetch(FetchDescriptor<TodayRule>())) ?? []).sorted { $0.createdAt < $1.createdAt }
    }

    /// Recordings of the last 90 days, for "Recorded before" and the type and notebook
    private func pastRecordings(now: Date) -> [TodayPlan.PastRecording] {
        let since = now.addingTimeInterval(-Double(TodayPlan.pastDays) * 86_400)
        let meetings = (try? context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.startedAt >= since }))) ?? []
        return meetings.filter { !$0.isAlwaysOn }.map {
            TodayPlan.PastRecording(calendarEventID: $0.calendarEventID, title: $0.title, startedAt: $0.startedAt,
                                    recordingKind: $0.recordingKind, notebook: $0.courseName)
        }
    }

    private func changed() {
        revision += 1
        onChange?()
    }
}
