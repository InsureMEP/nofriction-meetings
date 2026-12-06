import Foundation

/// What the Control Center controls and the Live Activity's buttons do
/// (`ios/Shared/RecordingActivity.swift`, docs/AUTO_RECORDING.md §7.6).
/// They run in the app's process; each refuses until the matching notice was
/// accepted in the app, so no path bypasses it.
@MainActor
final class RecordingIntentHandler: RecordingIntentHandling {
    let session: RecordingSession
    let alwaysOn: AlwaysOnController
    let today: TodayStore
    let scheduler: TodayScheduler

    init(session: RecordingSession, alwaysOn: AlwaysOnController, today: TodayStore, scheduler: TodayScheduler) {
        self.session = session
        self.alwaysOn = alwaysOn
        self.today = today
        self.scheduler = scheduler
    }

    /// The Record control: the Today item on now or within 15 minutes, else
    /// a recording with the remembered type and length.
    func recordNow() async throws {
        guard UserDefaults.standard.bool(forKey: "recordingNoticeAccepted") else {
            throw RecordingIntentRefusal("Open noFriction and accept the recording notice first.")
        }
        guard session.phase == .idle else { throw RecordingIntentRefusal("noFriction is already recording.") }
        if let item = Self.itemNow(today.items.map(\.value), now: .now) {
            await scheduler.start(item.id)
            if session.isActive { return }
        }
        guard await session.start() else {
            throw RecordingIntentRefusal(session.notice ?? "noFriction couldn't start recording.")
        }
    }

    /// The planned item this device records that is on now or starts within 15 minutes.
    static func itemNow(_ items: [TodayPlan.Item], now: Date) -> TodayPlan.Item? {
        let soon = now.addingTimeInterval(TimeInterval(CalendarMatching.soonMinutes * 60))
        return items
            .filter { $0.state == .planned && $0.recordOn == TodayStore.device && $0.startAt <= soon && $0.endAt > now }
            .sorted { $0.startAt < $1.startAt }
            .first
    }

    func setAlwaysOn(_ on: Bool) async throws {
        if on {
            guard alwaysOn.noticeAccepted else {
                throw RecordingIntentRefusal("Open noFriction and accept the Always on notice first.")
            }
            do {
                try await alwaysOn.turnOn()
            } catch {
                throw RecordingIntentRefusal(error.localizedDescription)
            }
        } else {
            alwaysOn.turnOff()
        }
    }

    /// ★: the recording's moment, else (Always on) the open conversation's, opening one if none is
    func mark() {
        if session.isActive {
            if session.addMarker() != nil { RecordingActivityCenter.shared.marked() }
        } else if alwaysOn.addMark() != nil {
            RecordingActivityCenter.shared.marked()
        }
    }

    func togglePause() { session.togglePause() }

    func stop() async { await session.stop(byUser: true) }

    func turnOffAlwaysOn() async { alwaysOn.turnOff() }

    func captureScreen() {
        AppRouter.shared.captureScreenRequested = true
    }
}
