import SwiftData
import UserNotifications
import XCTest
@testable import noFriction

/// docs/AUTO_RECORDING.md §13.0 (iOS): TodayStore's upsert and uniqueness,
/// TodayScheduler with an injected clock, the forced end detector, titles.
@MainActor
final class TodayStoreTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var defaults: UserDefaults!
    private var now = TodayStoreTests.date("2026-12-03T17:00:00Z")
    private var events: [TodayPlan.Event] = []
    private let la = TimeZone(identifier: "America/Los_Angeles")!

    static func date(_ s: String) -> Date { ISO8601DateFormatter().date(from: s)! }

    override func setUp() async throws {
        container = try ModelContainer(for: Schema(Storage.modelTypes), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        defaults = UserDefaults(suiteName: "TodayStoreTests-\(UUID().uuidString)")
        events = [
            TodayPlan.Event(eventID: "EV-1", externalID: "EXT-1", title: "Design review", start: Self.date("2026-12-03T18:00:00Z"),
                            end: Self.date("2026-12-03T18:30:00Z"), meetingURL: "https://acme.zoom.us/j/1"),
            TodayPlan.Event(eventID: "EV-2", title: "Focus", start: Self.date("2026-12-03T20:00:00Z"), end: Self.date("2026-12-03T21:00:00Z")),
        ]
    }

    func makeStore() -> TodayStore {
        var env = TodayStore.Env.live()
        env.calendarAuthorized = { true }
        env.readDay = { [unowned self] _, _ in (self.events, 0) }
        env.now = { [unowned self] in self.now }
        env.timeZone = { [unowned self] in self.la }
        env.paired = { false }
        env.everSyncedWithMac = { false }
        env.defaults = defaults
        env.notify = { _, _ in }
        return TodayStore(context: context, env: env)
    }

    func testTurningOnNeedsTheNotice() throws {
        let store = makeStore()
        XCTAssertThrowsError(try store.setEnabled(true)) { XCTAssertEqual($0 as? TodayStore.TodayError, .noticeRequired) }
        XCTAssertFalse(store.isEnabled)
        try store.setEnabled(true, noticeAccepted: true)
        XCTAssertTrue(store.isEnabled)
        // Accepted once on this device: on again without it
        try store.setEnabled(false)
        try store.setEnabled(true)
        XCTAssertEqual(store.items.count, 2)
    }

    func testPlanIsMadeOncePerDayAndMergesWithoutDuplicates() throws {
        let store = makeStore()
        try store.setEnabled(true, noticeAccepted: true)
        XCTAssertEqual(store.items.map(\.title), ["Design review", "Focus"])
        XCTAssertEqual(store.items.first?.record, true, "a call link is ticked")
        XCTAssertEqual(store.items.last?.record, false)
        XCTAssertFalse(store.planIfDue(.front, inFront: true), "already planned today")
        // The list opened again: merged by event key, no second row
        store.plan(notify: false)
        store.plan(notify: false)
        let rows = try context.fetch(FetchDescriptor<PlanItem>())
        XCTAssertEqual(rows.count, 2)
        // The next day plans again
        now = now.addingTimeInterval(86_400)
        events = []
        XCTAssertTrue(store.planIfDue(.front, inFront: true))
    }

    func testUpsertMatchesByDayAndEventKey() throws {
        let store = makeStore()
        try store.setEnabled(true, noticeAccepted: true)
        let first = try XCTUnwrap(store.items.first?.value)
        // The same meeting under another id (another device's plan): one row, updated
        var other = first
        other.id = "someone-else"
        other.syncID = "s-other"
        other.title = "Design review (moved room)"
        store.upsert([other])
        try context.save()
        let rows = try context.fetch(FetchDescriptor<PlanItem>())
        XCTAssertEqual(rows.count, 2)
        XCTAssertEqual(rows.first { $0.eventKey == first.eventKey }?.title, "Design review (moved room)")
        XCTAssertEqual(rows.first { $0.eventKey == first.eventKey }?.id, first.id, "the stored row keeps its id")
    }

    func testAStartedItemIsNeitherOverwrittenNorStartedTwice() throws {
        let store = makeStore()
        try store.setEnabled(true, noticeAccepted: true)
        let id = try XCTUnwrap(store.items.first?.id)
        XCTAssertNotNil(store.beginStart(id))
        XCTAssertNil(store.beginStart(id), "one start")
        XCTAssertThrowsError(try store.setItem(id, .init(record: false))) { XCTAssertEqual($0 as? TodayStore.TodayError, .alreadyStarted) }
        // Type and notebook of the recording being made may change
        XCTAssertNoThrow(try store.setItem(id, .init(kind: .class)))
        events[0].title = "Renamed"
        store.plan(notify: false)
        XCTAssertEqual(store.item(id)?.title, "Design review", "history isn't rewritten")
        XCTAssertEqual(store.item(id)?.itemState, .recording)
    }

    func testSetItemValidatesAndKeepsWhatTheOwnerSet() throws {
        let store = makeStore()
        try store.setEnabled(true, noticeAccepted: true)
        let id = try XCTUnwrap(store.items.last?.id)
        XCTAssertThrowsError(try store.setItem(id, .init(screens: .whole))) { XCTAssertEqual($0 as? TodayStore.TodayError, .invalid("screens")) }
        XCTAssertThrowsError(try store.setItem("nope", .init(record: true))) { XCTAssertEqual($0 as? TodayStore.TodayError, .notFound) }
        try store.setItem(id, .init(record: true, screens: .ask))
        store.plan(notify: false)
        XCTAssertEqual(store.item(id)?.record, true, "user_set survives the merge")
        XCTAssertEqual(store.item(id)?.screens, "ask")
        XCTAssertEqual(store.item(id)?.why, "picked")
    }

    /// A-5: a plan made while quiet hours have Always on stopped rides on their end reminder.
    func testAPlanMergedIntoTheQuietHoursReminderPostsNothingOfItsOwn() throws {
        let store = makeStore()
        var posted: [String] = []
        store.env.notify = { title, _ in posted.append(title) }
        try store.setEnabled(true, noticeAccepted: true)
        XCTAssertTrue(posted.isEmpty, "turned on in the app: no notice")
        var merged: [String] = []
        store.mergePlanNotice = { merged.append($0); return true }
        store.plan(notify: true)
        XCTAssertEqual(merged, ["Today: 2 meetings, 1 will record"])
        XCTAssertTrue(posted.isEmpty, "one notification: the reminder carries it")
        store.mergePlanNotice = { _ in false }
        store.plan(notify: true)
        XCTAssertEqual(posted, ["Today: 2 meetings, 1 will record"], "nothing pending: its own")
    }

    func testRulesAreValidatedAndApplied() throws {
        let store = makeStore()
        try store.setEnabled(true, noticeAccepted: true)
        XCTAssertThrowsError(try store.addRule(kind: .series, value: "not-today", label: "x", action: .always))
        try store.addRule(kind: .series, value: "EXT-1", label: "Design review", action: .never)
        XCTAssertEqual(store.rules.count, 1)
        XCTAssertEqual(store.items.first?.record, false, "never beats the call link")
        XCTAssertEqual(store.items.first?.why, "rule")
        // The same rule again changes it, never a second one
        try store.addRule(kind: .series, value: "EXT-1", label: "Design review", action: .always)
        XCTAssertEqual(store.rules.count, 1)
        XCTAssertEqual(store.items.first?.record, true)
        store.deleteRule(try XCTUnwrap(store.rules.first?.id))
        XCTAssertTrue(store.rules.isEmpty)
    }
}

@MainActor
final class TodaySchedulerTests: XCTestCase {
    private var container: ModelContainer!
    private var context: ModelContext!
    private var defaults: UserDefaults!
    private var now = TodayStoreTests.date("2026-12-03T17:00:00Z")
    private var events: [TodayPlan.Event] = []
    private var inFront = true
    private var alwaysOn = false
    private var active = TodayPlan.ActiveRecording.none
    private var started: [String] = []
    private var stops = 0
    private var scheduled: [UNNotificationRequest] = []
    private var notified: [String] = []
    private var reminded: [String] = []
    private var startResult: Result<UUID, RecordingSession.StartFailure> = .success(UUID())

    override func setUp() async throws {
        container = try ModelContainer(for: Schema(Storage.modelTypes), configurations: ModelConfiguration(isStoredInMemoryOnly: true))
        context = container.mainContext
        defaults = UserDefaults(suiteName: "TodaySchedulerTests-\(UUID().uuidString)")
        events = [TodayPlan.Event(eventID: "EV-1", title: "Standup", start: TodayStoreTests.date("2026-12-03T17:30:00Z"),
                                  end: TodayStoreTests.date("2026-12-03T18:00:00Z"), meetingURL: "https://meet.google.com/abc")]
    }

    private func make() throws -> (TodayStore, TodayScheduler) {
        var env = TodayStore.Env.live()
        env.calendarAuthorized = { true }
        env.readDay = { [unowned self] _, _ in (self.events, 0) }
        env.now = { [unowned self] in self.now }
        env.timeZone = { TimeZone(identifier: "America/Los_Angeles")! }
        env.paired = { false }
        env.everSyncedWithMac = { false }
        env.defaults = defaults
        env.notify = { _, _ in }
        let store = TodayStore(context: context, env: env)
        let scheduler = TodayScheduler(store: store, env: .init(
            now: { [unowned self] in self.now },
            isInFront: { [unowned self] in self.inFront },
            active: { [unowned self] in self.active },
            alwaysOnListening: { [unowned self] in self.alwaysOn },
            start: { [unowned self] item in
                self.started.append(item.id)
                return self.startResult
            },
            stop: { [unowned self] in self.stops += 1 },
            schedule: { [unowned self] in self.scheduled = $0 },
            notify: { [unowned self] _, title, _ in self.notified.append(title) },
            remind: { [unowned self] in self.reminded.append($0) }))
        try store.setEnabled(true, noticeAccepted: true)
        return (store, scheduler)
    }

    func testStartsOneMinuteEarlyInFrontOnce() async throws {
        let (store, scheduler) = try make()
        let id = try XCTUnwrap(store.items.first?.id)
        now = TodayStoreTests.date("2026-12-03T17:28:58Z")
        await scheduler.tick()
        XCTAssertTrue(started.isEmpty, "62 s before: not yet")
        now = TodayStoreTests.date("2026-12-03T17:29:00Z")
        await scheduler.tick()
        XCTAssertEqual(started, [id])
        XCTAssertEqual(store.item(id)?.itemState, .recording)
        XCTAssertTrue(notified.contains("Recording Standup"))
        now = now.addingTimeInterval(15)
        await scheduler.tick()
        XCTAssertEqual(started, [id], "never twice")
    }

    func testInTheBackgroundOnlyUnderAlwaysOn() async throws {
        let (store, scheduler) = try make()
        inFront = false
        now = TodayStoreTests.date("2026-12-03T17:30:00Z")
        await scheduler.tick()
        XCTAssertTrue(started.isEmpty, "the notification asks for the tap")
        alwaysOn = true
        active = .alwaysOn
        now = now.addingTimeInterval(15)
        await scheduler.tick()
        XCTAssertEqual(started, [store.items.first?.id].compactMap { $0 }, "the microphone is on: it starts by itself")
    }

    func testQuietHoursStartingIsSeenWithAlwaysOnOff() async throws {
        let (store, scheduler) = try make()
        var quietStarts: [Date] = []
        scheduler.onQuietHoursStarted = { quietStarts.append($0) }
        scheduler.env.quietHours = { "22:00-07:00" }
        scheduler.env.timeZone = { TimeZone(identifier: "America/Los_Angeles")! }
        // Already in quiet hours at the first check: not a start
        now = TodayStoreTests.date("2026-12-04T07:00:00Z")
        await scheduler.tick()
        XCTAssertTrue(quietStarts.isEmpty)
        now = TodayStoreTests.date("2026-12-04T17:00:00Z")
        await scheduler.tick()
        XCTAssertTrue(quietStarts.isEmpty, "9 AM: not quiet")
        // 22:00 in Los Angeles, Always on off and Today off: seen once
        try store.setEnabled(false)
        alwaysOn = false
        now = TodayStoreTests.date("2026-12-05T06:00:00Z")
        await scheduler.tick()
        XCTAssertEqual(quietStarts, [now])
        now = now.addingTimeInterval(15)
        await scheduler.tick()
        XCTAssertEqual(quietStarts.count, 1, "once per start")
    }

    func testMissedWhenNotStartedByEndMinusFive() async throws {
        let (store, scheduler) = try make()
        let id = try XCTUnwrap(store.items.first?.id)
        inFront = false
        now = TodayStoreTests.date("2026-12-03T17:55:00Z")
        await scheduler.tick()
        XCTAssertEqual(store.item(id)?.itemState, .missed)
        XCTAssertEqual(store.item(id)?.reason, "asleep")
        XCTAssertEqual(TodayPlan.MissReason.asleep.label, "Not started: the app wasn't open")
        XCTAssertTrue(started.isEmpty)
    }

    func testTheOwnersRecordingWinsAndAFailedStartIsMissed() async throws {
        let (store, scheduler) = try make()
        let id = try XCTUnwrap(store.items.first?.id)
        active = .owner
        now = TodayStoreTests.date("2026-12-03T17:30:00Z")
        await scheduler.tick()
        XCTAssertEqual(store.item(id)?.reason, "busy_user")
        XCTAssertTrue(notified.contains("Didn't record Standup"))

        events.append(TodayPlan.Event(eventID: "EV-2", title: "Later", start: TodayStoreTests.date("2026-12-03T19:00:00Z"),
                                      end: TodayStoreTests.date("2026-12-03T19:30:00Z"), meetingURL: "https://meet.google.com/x"))
        store.plan(notify: false)
        let later = try XCTUnwrap(store.items.first { $0.title == "Later" }?.id)
        active = .none
        startResult = .failure(.microphone)
        now = TodayStoreTests.date("2026-12-03T18:59:00Z")
        await scheduler.tick()
        XCTAssertEqual(store.item(later)?.itemState, .missed)
        XCTAssertEqual(store.item(later)?.reason, "mic")
        XCTAssertTrue(notified.contains("Couldn't record Later"))
    }

    func testNotificationsAreCappedLeavingRoomForTheRoutine() async throws {
        let start = TodayStoreTests.date("2026-12-03T17:10:00Z")
        events = (0..<40).map { i in
            TodayPlan.Event(eventID: "E\(i)", title: "M\(i)", start: start.addingTimeInterval(Double(i) * 600),
                            end: start.addingTimeInterval(Double(i) * 600 + 300), meetingURL: "https://zoom.us/j/\(i)")
        }
        let (store, scheduler) = try make()
        await scheduler.replanNotifications()
        XCTAssertEqual(store.items.count, 40)
        XCTAssertEqual(scheduled.count, TodayScheduler.maxNotifications)
        XCTAssertEqual(scheduled.first?.content.title, "M0 is starting")
        XCTAssertEqual(scheduled.first?.content.categoryIdentifier, TodayScheduler.category)
        XCTAssertEqual(scheduled.first?.content.interruptionLevel, .timeSensitive)
        // iOS keeps 64: Today's 30 and the routine's 24 leave 10 for the rest
        XCTAssertLessThanOrEqual(TodayScheduler.maxNotifications + RoutineReminders.maxScheduled, 64 - 10)
        // A past start or an unticked item gets none
        let ids = Set(scheduled.compactMap { $0.content.userInfo[TodayScheduler.itemKey] as? String })
        try store.setItem(try XCTUnwrap(store.items.first?.id), .init(record: false))
        await scheduler.replanNotifications()
        XCTAssertFalse(Set(scheduled.compactMap { $0.content.userInfo[TodayScheduler.itemKey] as? String }).contains(store.items.first!.id))
        XCTAssertEqual(ids.count, 30)
    }

    func testANotificationTapStartsTheItem() async throws {
        let (store, scheduler) = try make()
        let id = try XCTUnwrap(store.items.first?.id)
        inFront = false
        now = TodayStoreTests.date("2026-12-03T17:29:30Z")
        await scheduler.notificationTapped(itemID: id)
        XCTAssertEqual(started, [id])
        // A-5: the tap's notification already asked; no "Recording Standup" follows, the app says it
        XCTAssertFalse(notified.contains("Recording Standup"))
        XCTAssertTrue(notified.isEmpty)
        XCTAssertEqual(reminded, ["Tell people you're recording."])
    }

    func testTheStartNotificationSaysToTellPeople() async throws {
        let (store, scheduler) = try make()
        await scheduler.replanNotifications()
        XCTAssertEqual(scheduled.first?.content.body, "Tap to record it. Tell people you're recording.")
        try store.setItem(try XCTUnwrap(store.items.first?.id), .init(screens: .ask))
        await scheduler.replanNotifications()
        XCTAssertEqual(scheduled.first?.content.body,
                       "Tap to record it. Tell people you're recording. Capture screen is on the Record screen.")
    }
}

@MainActor
final class TodayRecordingTests: XCTestCase {
    func testForcedDetectorRunsWithAutoStopOffAndHardStopsAtEndPlus30() {
        var now = Date(timeIntervalSince1970: 1_000_000)
        var config = MeetingEndDetector.Config()
        config.enabled = false
        let end = now.addingTimeInterval(600)
        var d = MeetingEndDetector(config: config, scheduledEnd: end, forced: true,
                                   hardStopAt: end.addingTimeInterval(TodayPlan.hardStopAfter), clock: { now })
        // Speech keeps the calendar signal quiet
        now = end.addingTimeInterval(1700)
        _ = d.noteSpeech()
        XCTAssertEqual(d.tick(), .none)
        // End + 30 min: the countdown, whatever is happening
        now = end.addingTimeInterval(1800)
        guard case .beginCountdown = d.tick() else { return XCTFail("hard stop countdown") }
        XCTAssertEqual(d.noteSpeech(), .none, "speech doesn't cancel the hard stop")
        // Keep recording ends the hard stop for this recording
        XCTAssertEqual(d.keepRecording(), .cancelCountdown)
        XCTAssertNil(d.hardStopAt)
    }

    func testUnforcedDetectorStaysOff() {
        var now = Date(timeIntervalSince1970: 1_000_000)
        var config = MeetingEndDetector.Config()
        config.enabled = false
        var d = MeetingEndDetector(config: config, scheduledEnd: now, clock: { now })
        now = now.addingTimeInterval(3600)
        XCTAssertEqual(d.tick(), .none)
    }

    func testAlwaysOnTitlesAreMadeUp() {
        XCTAssertTrue(RecordingSession.isDefaultTitle("Always on — Dec 3, 9:14 AM"))
        XCTAssertTrue(RecordingSession.isDefaultTitle("Meeting — Oct 7"))
        XCTAssertFalse(RecordingSession.isDefaultTitle("Always on — Dec 3, 25:14 AM"))
        let la = TimeZone(identifier: "America/Los_Angeles")!
        let t = ISO8601DateFormatter().date(from: "2026-12-03T17:14:00Z")!
        XCTAssertEqual(AlwaysOnController.conversationTitle(t, timeZone: la), "Always on — Dec 3, 9:14 AM")
    }

    func testRecordNowPicksTheItemOnNowOrSoon() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        func item(_ id: String, _ start: Double, state: TodayPlan.ItemState = .planned) -> TodayPlan.Item {
            TodayPlan.Item(id: id, syncID: id, day: "d", eventKey: id, eventID: id, title: id, startAt: now.addingTimeInterval(start),
                           endAt: now.addingTimeInterval(start + 1800), meetingURL: nil, record: true, recordOn: .iphone,
                           screens: .none, why: .none, userSet: false, recordingKind: nil, notebook: nil, state: state,
                           reason: nil, meetingID: nil, modifiedAt: now)
        }
        XCTAssertEqual(RecordingIntentHandler.itemNow([item("later", 3600), item("soon", 600)], now: now)?.id, "soon")
        XCTAssertNil(RecordingIntentHandler.itemNow([item("later", 3600)], now: now))
        XCTAssertNil(RecordingIntentHandler.itemNow([item("done", -60, state: .recorded)], now: now))
    }

    func testRecordingNoticeText() {
        XCTAssertEqual(RecordingNoticeText.validated("  Hi there  "), "Hi there")
        XCTAssertNil(RecordingNoticeText.validated("   "))
        XCTAssertNil(RecordingNoticeText.validated(String(repeating: "a", count: 281)))
        XCTAssertNil(RecordingNoticeText.validated("a\u{0007}b"))
    }
}
