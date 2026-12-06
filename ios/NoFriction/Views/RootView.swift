import SwiftData
import SwiftUI

/// iPhone: a tab bar. iPad: the same tabs become a sidebar
/// (.sidebarAdaptable), and Recordings becomes a list + detail split.
struct RootView: View {
    @Environment(RecordingSession.self) private var session
    @Environment(\.modelContext) private var context
    @Environment(\.scenePhase) private var scenePhase
    @Environment(RedactionCenter.self) private var redactions
    @Environment(WatchImporter.self) private var watchImporter
    /// Moves across tabs: Stop opens the recording, a notebook's Record and Ask, a reminder's tap
    @Environment(AppRouter.self) private var router
    @Environment(Store.self) private var store
    @Environment(AISettings.self) private var aiSettings
    @Environment(AutoNotes.self) private var autoNotes
    /// Today and Always on (docs/AUTO_RECORDING.md §7)
    @Environment(TodayStore.self) private var today
    @Environment(TodayScheduler.self) private var scheduler
    @Environment(AlwaysOnController.self) private var alwaysOn
    @Environment(ScreenCaptureCenter.self) private var screenCapture
    @AppStorage("alwaysOnKeepLastRun") private var keepLastRun = 0.0
    @AppStorage(Onboarding.completedKey) private var onboardingCompleted = false

    /// Record · Recordings · Chat · Settings. People live under Recordings.
    typealias AppTab = AppRouter.Tab

    var body: some View {
        @Bindable var router = router
        TabView(selection: $router.tab) {
            Tab("Record", systemImage: "waveform", value: AppTab.now) {
                LiveView()
            }
            Tab("Recordings", systemImage: "rectangle.stack", value: AppTab.meetings) {
                MeetingsView()
            }
            // Chat with your recordings (docs/TOPICS_AND_CHAT.md)
            Tab("Chat", systemImage: "bubble.left.and.text.bubble.right", value: AppTab.chat) {
                ChatView()
            }
            Tab("Settings", systemImage: "gearshape", value: AppTab.settings) {
                SettingsView()
            }
        }
        .tabViewStyle(.sidebarAdaptable)
        .overlay(alignment: .bottom) {
            RedactionToast().padding(.bottom, 64)
        }
        .fullScreenCover(isPresented: Binding(get: { !onboardingCompleted }, set: { onboardingCompleted = !$0 })) {
            OnboardingView { onboardingCompleted = true }
        }
        .onAppear {
            session.attach(context)
            // Finish any Delete cut short by the app being killed in its undo window
            redactions.recover(context: context)
            // Storage → Keep audio for: older audio goes (never with the default, Forever)
            Task { await SpacePrune.applyRetention(context: context, session: session, redactions: redactions) }
            // A finished Always on conversation gets its notes like any recording. They wait
            // while something is recorded: a recording, or an open conversation (Always on
            // listening to silence records nothing)
            let live = session, listener = alwaysOn
            let recordingNow: @MainActor @Sendable () -> Bool = { live.phase != .idle || listener.conversationID != nil }
            listener.onConversationFinished = { [autoNotes, store, aiSettings, context] meeting in
                autoNotes.recordingStopped(meeting, isPro: store.isPro, endpoint: aiSettings.endpoint(), context: context,
                                           isRecording: recordingNow)
            }
            // …and so does one made from the Apple Watch's Always on parts
            watchImporter.alwaysOn?.onConversationFinished = { [autoNotes, store, aiSettings, context] meeting in
                autoNotes.recordingStopped(meeting, isPro: store.isPro, endpoint: aiSettings.endpoint(), context: context,
                                           isRecording: recordingNow)
            }
            // Your day by itself (§5.7): for yesterday once today's plan is made, and for
            // the evening's day when quiet hours start
            today.onPlanned = { [store, aiSettings, context] day in
                YourDayAuto.shared.run(days: YourDayAuto.dueDays(today: day, lastPlanDay: day, quietStartedAt: nil),
                                       isPro: store.isPro, endpoint: aiSettings.endpoint(), context: context, isRecording: recordingNow)
            }
            let quietHoursStarted: (Date) -> Void = { [store, aiSettings, context] at in
                YourDayAuto.shared.run(days: YourDayAuto.dueDays(today: TodayPlan.localDay(at), lastPlanDay: nil, quietStartedAt: at),
                                       isPro: store.isPro, endpoint: aiSettings.endpoint(), context: context, isRecording: recordingNow)
            }
            // Seen by Always on when it stops for them, and by Today's checks when Always on is off
            listener.onQuietHoursStarted = quietHoursStarted
            scheduler.onQuietHoursStarted = quietHoursStarted
            // Today: the day's plan at launch, then the checks while in front
            today.planIfDue(.launch, inFront: scenePhase == .active)
            Task { await scheduler.sceneChanged(active: scenePhase == .active) }
            // Keep Always on for: 90 seconds after launch, then once a day
            Task {
                try? await Task.sleep(for: .seconds(90))
                applyAlwaysOnKeep()
            }
            #if DEBUG
            DemoData.seedIfRequested(context)
            DemoData.seedWatchDemoIfRequested(context)
            SpaceDemo.seedIfRequested(context)
            if ProcessInfo.processInfo.arguments.contains("-NFDemoLive") {
                DemoData.showLiveMeeting(session: session, context: context)
            }
            if ProcessInfo.processInfo.arguments.contains("-NFAutoRecord") {
                Task { await session.start() }
            }
            DemoData.openIfRequested(router: router, context: context)
            #endif
        }
        .onChange(of: session.phase) { _, phase in
            // Watch imports wait while this iPhone records; carry on after
            if phase == .idle { watchImporter.resume() }
        }
        .onChange(of: session.lastStopped) { _, stopped in
            guard let stopped else { return }
            recordingStopped(stopped)
        }
        .onChange(of: scenePhase) { _, phase in
            // Pick up meetings recorded before calendar access was granted
            if phase == .active { _ = MeetingLinker.backfill(in: context) }
            // Apple Watch recordings waiting (or cut short in the background)
            if phase == .active { watchImporter.resume() }
            // Leaving the foreground commits a pending Delete (never silently dropped)
            if phase != .active { redactions.commitPending() }
            // A meeting-end countdown follows the app off screen as a notification
            session.sceneDidChange(active: phase == .active)
            // The routine's reminders for the next days (never asks for permission here)
            if phase == .active { planReminders() }
            // Today: plan if it's the first time today, start what's due, check every 15 s while in front
            Task { await scheduler.sceneChanged(active: phase == .active) }
            if phase == .active {
                // A recording or Always on running without its Live Activity
                RecordingActivityCenter.shared.restartIfMissing()
                if Date().timeIntervalSince1970 - keepLastRun > 86_400 { applyAlwaysOnKeep() }
            }
        }
        // A Today notification's tap: record that meeting, no sheet
        .onChange(of: router.todayStartRequested) { _, id in
            guard let id else { return }
            router.todayStartRequested = nil
            Task { await scheduler.notificationTapped(itemID: id) }
        }
        // "Tap to turn it back on"
        .onChange(of: router.alwaysOnResumeRequested) { _, asked in
            guard asked else { return }
            router.alwaysOnResumeRequested = false
            Task { try? await alwaysOn.turnOn() }
        }
    }

    /// A recording just stopped (docs/design/FADELL_V2.md).
    private func recordingStopped(_ stopped: RecordingSession.Stopped) {
        let id = stopped.meetingID
        let meeting = (try? context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })))?.first
        if let meeting {
            // Notes by themselves, when nothing would have to be asked
            // (Pro, AI set up, consent already given); otherwise Make notes is there
            // and never while the next recording runs
            let session = session
            autoNotes.recordingStopped(meeting, isPro: store.isPro, endpoint: aiSettings.endpoint(), context: context,
                                       isRecording: { session.phase != .idle })
            // The user's own Stop opens the recording on its Notes. A stop
            // the app made by itself leaves the screen alone.
            if stopped.byUser, scenePhase == .active { router.open(recording: id) }
        }
        // It may have made, or kept, a routine
        planReminders()
    }

    /// Keep Always on for: older conversations go (never while recording).
    private func applyAlwaysOnKeep() {
        keepLastRun = Date().timeIntervalSince1970
        SpacePrune.applyAlwaysOnKeep(context: context, session: session, alwaysOn: alwaysOn,
                                     redactions: redactions, screenCapture: screenCapture)
    }

    private func planReminders() {
        Task { await RoutineReminders.replanAndPublish(context: context, excluding: session.meeting?.id) }
    }
}
