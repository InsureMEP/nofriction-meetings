import SwiftData
import SwiftUI
import UIKit

@main
struct NoFrictionApp: App {
    @State private var session: RecordingSession
    /// Created at launch so the StoreKit Transaction.updates listener starts immediately.
    @State private var store: Store
    @State private var aiSettings = AISettings()
    /// Delete's undo window + the purge queue (docs/REDACTION.md)
    @State private var redactions: RedactionCenter
    /// Opened here, not by a view: Apple Watch recordings can arrive with no UI
    private let container: ModelContainer
    /// Apple Watch recordings → meetings (docs/WATCH_APP.md)
    @State private var watchImporter: WatchImporter
    /// Screen capture: screens and app audio from the broadcast extension (docs/SCREEN_CAPTURE_IOS.md)
    @State private var screenCapture: ScreenCaptureCenter
    /// Sync with your Mac, device to device on the local network (docs/SYNC.md)
    @State private var sync: SyncCenter
    /// Notes made by themselves after a recording stops (Settings → Make notes automatically)
    @State private var autoNotes = AutoNotes()
    /// How much room each recording and the whole app take (Settings → Storage)
    @State private var space = SpaceIndex()
    /// Today and Always on (docs/AUTO_RECORDING.md §7)
    @State private var today: TodayStore
    @State private var scheduler: TodayScheduler
    @State private var alwaysOn: AlwaysOnController
    /// What the Control Center controls and the Live Activity do (held here: the bridge is weak)
    @State private var intents: RecordingIntentHandler

    init() {
        Storage.prepare()
        // A package left from an export the app didn't finish (docs/EXPORT.md)
        ExportPackage.clearWorkFolder()
        // Meeting-end prompt actions can arrive while recording in the background
        MeetingEndNotifier.shared.install()
        let session = RecordingSession()
        let container = Storage.makeContainer()
        let importer = WatchImporter(context: container.mainContext, env: .live(session: session))
        let store = Store()
        let screenCapture = ScreenCaptureCenter(
            importer: ScreenCaptureImporter(context: container.mainContext, env: .live(store: store)),
            session: session, isPro: { [weak store] in store?.isPro ?? false })
        session.screenCapture = screenCapture
        let redactions = RedactionCenter()
        _redactions = State(initialValue: redactions)
        let sync = SyncCenter(context: container.mainContext, isPro: { [weak store] in store?.isPro ?? false },
                              redactions: redactions, screenCapture: screenCapture)
        _sync = State(initialValue: sync)
        _store = State(initialValue: store)
        _screenCapture = State(initialValue: screenCapture)
        _session = State(initialValue: session)
        _watchImporter = State(initialValue: importer)
        self.container = container
        // Today and Always on. The session has its store before any view, so
        // a control or a notification can start it with no UI yet.
        session.attach(container.mainContext)
        let alwaysOn = AlwaysOnController(context: container.mainContext)
        let today = TodayStore(context: container.mainContext, env: .live(isPro: { [weak store] in store?.isPro ?? false }))
        // Plan items and rules from the Mac (Today sync, E2)
        sync.afterSync = { [weak today] in today?.syncedChanges() }
        let scheduler = TodayScheduler(store: today, env: .live(session: session, alwaysOn: alwaysOn))
        // A plan made in quiet hours rides on the "Quiet hours are over" reminder: one notification
        today.mergePlanNotice = { [weak alwaysOn] title in alwaysOn?.mergePlanNotice(title: title) ?? false }
        session.alwaysOn = alwaysOn
        alwaysOn.recordingIsActive = { [weak session] in session?.isActive ?? false }
        session.afterStop = { [weak today] meeting in today?.recorded(meeting) }
        let intents = RecordingIntentHandler(session: session, alwaysOn: alwaysOn, today: today, scheduler: scheduler)
        RecordingIntents.handler = intents
        _today = State(initialValue: today)
        _scheduler = State(initialValue: scheduler)
        _alwaysOn = State(initialValue: alwaysOn)
        _intents = State(initialValue: intents)
        // The plan at 04:00 when iOS runs the refresh task (best effort; the foreground makes it otherwise)
        TodayScheduler.registerRefresh { [weak today, weak scheduler] in
            today?.planIfDue(.refresh, inFront: false)
            await scheduler?.replanNotifications()
        }
        TodayScheduler.scheduleRefresh()
        // Conversations left in parts by a crash are joined; Always on comes
        // back on only at a foreground launch (§7.5)
        let launchedInFront = UIApplication.shared.applicationState != .background
        Task { @MainActor in
            await alwaysOn.recover()
            await alwaysOn.resumeAtLaunch(foreground: launchedInFront)
        }
        // Recordings with a notebook from before types were classes (once)
        RecordingKindBackfill.run(container.mainContext)
        // Before any UI: a recording from the watch may be what launched us
        importer.removeLeftoverTemporaryFiles()
        // A photo that was being made smaller when the app was killed
        PictureShrinker.removeLeftoverTemporaryFiles()
        importer.retryFailedOnLaunch()
        // Apple Watch Always on and Today (docs/AUTO_RECORDING.md §8)
        importer.alwaysOn = AlwaysOnImporter(context: container.mainContext,
                                             env: .live(session: session, today: today, alwaysOn: alwaysOn))
        importer.linkTodayItem = { [weak today] id, meeting in today?.watchRecorded(id, meeting: meeting) }
        PhoneWatchLink.shared.todayItems = { [weak today] in
            (today?.visibleItems ?? []).map(\.value).filter { $0.recordOn != .mac }.map {
                WatchTodayItem(id: $0.id, title: $0.title, start: $0.startAt, end: $0.endAt, recordOn: $0.recordOn.rawValue,
                               record: $0.record, state: $0.state.rawValue, reason: $0.reason?.label)
            }
        }
        PhoneWatchLink.shared.onTodayChange = { [weak today] id, on in
            guard let today, let recordOn = TodayPlan.RecordOn(rawValue: on) else { return }
            do {
                // On Apple Watch: the watch records it (ticked); off: this iPhone does
                try today.setItem(id, .init(record: recordOn == .watch ? true : nil, recordOn: recordOn))
            } catch {
                PhoneWatchLink.log.warning("A Today change from the watch was ignored (item \(id, privacy: .public))")
            }
        }
        let replan = today.onChange
        today.onChange = { replan?(); PhoneWatchLink.shared.sendContext() }
        PhoneWatchLink.shared.importer = importer
        PhoneWatchLink.shared.activate()
        importer.resume()
        // A capture that ended while the app was closed is imported; leftovers go
        screenCapture.activate()
        #if DEBUG
        // UI tests: -NFResetOnboarding starts from a first launch;
        // demo / auto-record runs skip the welcome
        let args = ProcessInfo.processInfo.arguments
        if args.contains("-NFResetOnboarding") {
            UserDefaults.standard.removeObject(forKey: Onboarding.completedKey)
            UserDefaults.standard.removeObject(forKey: "recordingNoticeAccepted")
        } else if args.contains("-NFSkipOnboarding") || args.contains("-NFSeedDemo") || args.contains("-NFAutoRecord") {
            UserDefaults.standard.set(true, forKey: Onboarding.completedKey)
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                // Recent notebook names for the watch's picker (names only)
                .modifier(WatchNotebookSync())
                .environment(session)
                .environment(store)
                .environment(aiSettings)
                .environment(redactions)
                .environment(watchImporter)
                .environment(PhoneWatchLink.shared)
                .environment(screenCapture)
                .modifier(ScreenCaptureSync(center: screenCapture, store: store))
                .environment(sync)
                .modifier(SyncTriggers(center: sync, session: session))
                .environment(autoNotes)
                .environment(space)
                .environment(today)
                .environment(scheduler)
                .environment(alwaysOn)
                // Stop opens the recording; a notebook's Record and Ask; a reminder's tap; the Start recording shortcut
                .environment(AppRouter.shared)
                .preferredColorScheme(.dark)
                .tint(Theme.accent)
        }
        .modelContainer(container)
    }
}

enum Theme {
    static let accent = Color(red: 250 / 255, green: 204 / 255, blue: 21 / 255)   // hazard yellow
    static let background = Color(red: 0.035, green: 0.035, blue: 0.04)
    static let card = Color(red: 0.085, green: 0.085, blue: 0.095)
    static let hairline = Color.white.opacity(0.08)
    static let recording = Color(red: 0.94, green: 0.27, blue: 0.27)
    /// Filled red behind white text (5.4:1; `recording` is 3.7:1)
    static let recordingStrong = Color(red: 0.80, green: 0.16, blue: 0.16)
    static let linkedIn = Color(red: 10 / 255, green: 102 / 255, blue: 194 / 255)
    /// AI features: majolica cobalt from the Trinacria icon, lifted for the dark background
    static let ai = Color(red: 90 / 255, green: 140 / 255, blue: 230 / 255)
}

extension TodayScheduler.Env {
    /// The real recording, Always on and notifications.
    @MainActor
    static func live(session: RecordingSession, alwaysOn: AlwaysOnController) -> Self {
        Self(now: Date.init,
             isInFront: { UIApplication.shared.applicationState == .active },
             active: { [weak session, weak alwaysOn] in
                 if let session, session.isActive {
                     guard session.startedBy == Meeting.StartedBy.today, let item = session.planItem else { return .owner }
                     return .today(itemID: item.id, eventKey: item.eventKey, meetingID: session.meeting?.id.uuidString, endAt: item.endAt)
                 }
                 return alwaysOn?.isListening == true ? .alwaysOn : .none
             },
             alwaysOnListening: { [weak alwaysOn] in alwaysOn?.isListening ?? false },
             start: { [weak session] item in
                 guard let session else { return .failure(.failed) }
                 if await session.start(startedBy: Meeting.StartedBy.today, planItem: item), let id = session.meeting?.id {
                     return .success(id)
                 }
                 return .failure(session.lastStartFailure ?? .failed)
             },
             stop: { [weak session] in await session?.stop() },
             schedule: { await TodayScheduler.liveSchedule($0) },
             notify: { id, title, body in TodayScheduler.postNow(id: id, title: title, body: body) },
             remind: { [weak session] text in session?.showNotice(text) })
    }
}

extension TimeInterval {
    /// 75 → "1:15", 3725 → "1:02:05"
    var clock: String {
        let s = Int(self.rounded(.down))
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    /// 2700 → "45 min"
    var minutesLabel: String {
        let m = Int((self / 60).rounded())
        return m >= 60 ? "\(m / 60) h \(m % 60) min" : "\(max(m, 1)) min"
    }
}
