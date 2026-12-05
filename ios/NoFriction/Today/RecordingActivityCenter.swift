import ActivityKit
import Foundation
import WidgetKit

/// The Live Activity (docs/AUTO_RECORDING.md §7.6, E4): one at a time, for
/// the recording or Always on that runs. It starts and ends with each, says
/// only "Recording · Meeting · 12:04" or "Listening" with the conversation's
/// minutes (no title, notebook or text), and is restarted at foreground if one is running
/// without it (after a crash). iOS refuses a new one from the background;
/// that start is retried at the next foreground.
@MainActor
final class RecordingActivityCenter {
    static let shared = RecordingActivityCenter()
    /// The Always on control's kind (NoFrictionWidgets)
    static let alwaysOnControlKind = "com.nofriction.meetings.always-on"

    private var activity: Activity<RecordingActivityAttributes>?
    /// What should be showing (nil = nothing runs)
    private var wanted: (kind: String, state: RecordingActivityAttributes.ContentState)?
    /// Always on is listening under the recording: it comes back after
    private var alwaysOnSince: Date?
    /// The conversation Always on is writing down, since when
    private var conversationSince: Date?

    private var enabled: Bool { ActivityAuthorizationInfo().areActivitiesEnabled }

    func recordingStarted(kind: RecordingKind, at start: Date, offersScreen: Bool = false) {
        show(kind.rawValue, .init(startedAt: start, paused: false, listening: false, marks: 0, offersScreen: offersScreen))
    }

    func recordingPaused(_ paused: Bool) {
        guard var w = wanted, w.kind != RecordingActivityAttributes.alwaysOn else { return }
        w.state.paused = paused
        update(w.state)
    }

    func marked() {
        guard var w = wanted else { return }
        w.state.marks += 1
        update(w.state)
    }

    func recordingEnded() {
        if let since = alwaysOnSince {
            show(RecordingActivityAttributes.alwaysOn, .init(startedAt: since, paused: false, listening: true, marks: 0,
                                                             conversationStartedAt: conversationSince))
        } else {
            end()
        }
    }

    func alwaysOnStarted(at start: Date) {
        alwaysOnSince = start
        RecordingIntents.shared?.set(true, forKey: RecordingIntents.alwaysOnRunningKey)
        ControlCenter.shared.reloadControls(ofKind: Self.alwaysOnControlKind)
        guard wanted == nil || wanted?.kind == RecordingActivityAttributes.alwaysOn else { return }
        show(RecordingActivityAttributes.alwaysOn, .init(startedAt: start, paused: false, listening: true, marks: 0,
                                                         conversationStartedAt: conversationSince))
    }
    /// A conversation opened (its start), or finished or was deleted (nil): the minutes show or go
    func alwaysOnConversation(startedAt start: Date?) {
        guard conversationSince != start else { return }
        conversationSince = start
        guard var w = wanted, w.kind == RecordingActivityAttributes.alwaysOn else { return }
        w.state.conversationStartedAt = start
        w.state.marks = 0
        update(w.state)
    }
    func alwaysOnEnded() {
        alwaysOnSince = nil
        conversationSince = nil
        RecordingIntents.shared?.set(false, forKey: RecordingIntents.alwaysOnRunningKey)
        ControlCenter.shared.reloadControls(ofKind: Self.alwaysOnControlKind)
        if wanted?.kind == RecordingActivityAttributes.alwaysOn { end() }
    }

    /// At foreground: one is running without its Live Activity (iOS
    /// refused it in the background, or the app crashed).
    func restartIfMissing() {
        guard let w = wanted, enabled else { return }
        if activity == nil || activity?.activityState == .ended || activity?.activityState == .dismissed {
            activity = nil
            request(w.kind, w.state)
        }
    }

    // MARK: Internals

    private func show(_ kind: String, _ state: RecordingActivityAttributes.ContentState) {
        let sameKind = activity?.attributes.kind == kind
        wanted = (kind, state)
        if sameKind {
            update(state)
            return
        }
        endActivity()
        request(kind, state)
    }

    private func update(_ state: RecordingActivityAttributes.ContentState) {
        wanted?.state = state
        guard let activity else { return }
        Task { await activity.update(ActivityContent(state: state, staleDate: nil)) }
    }

    private func end() {
        wanted = nil
        endActivity()
    }

    private func endActivity() {
        guard let old = activity else { return }
        activity = nil
        Task { await old.end(nil, dismissalPolicy: .immediate) }
    }

    private func request(_ kind: String, _ state: RecordingActivityAttributes.ContentState) {
        guard enabled else { return }
        activity = try? Activity.request(attributes: RecordingActivityAttributes(kind: kind),
                                         content: ActivityContent(state: state, staleDate: nil), pushType: nil)
    }
}
