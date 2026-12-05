import ActivityKit
import AppIntents
import SwiftUI
import WidgetKit

/// noFriction's widget extension (docs/AUTO_RECORDING.md §7.6, E4): the
/// Live Activity of a recording or of Always on, and two Control Center
/// controls (Record, Always on). It only draws: every button runs an App
/// Intent in the app's process (ios/Shared/RecordingActivity.swift). No
/// network, no AI client, no title, notebook or transcript text.
@main
struct NoFrictionWidgetsBundle: WidgetBundle {
    var body: some Widget {
        RecordingActivityWidget()
        RecordControl()
        AlwaysOnControl()
    }
}

private enum Look {
    static let accent = Color(red: 250 / 255, green: 204 / 255, blue: 21 / 255)
    static let recording = Color(red: 0.94, green: 0.27, blue: 0.27)
}

/// Lock Screen and Dynamic Island: "Recording · Meeting · 12:04" or "Listening" (Always on, with the conversation's minutes).
struct RecordingActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            LockScreenView(attributes: context.attributes, state: context.state)
                .activityBackgroundTint(Color.black.opacity(0.85))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    Label(context.attributes.label, systemImage: context.attributes.isAlwaysOn ? "ear" : "record.circle")
                        .foregroundStyle(context.state.paused ? .secondary : Look.recording)
                        .font(.headline)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Elapsed(state: context.state, alwaysOn: context.attributes.isAlwaysOn)
                        .font(.headline.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.bottom) {
                    ActivityButtons(attributes: context.attributes, state: context.state)
                }
            } compactLeading: {
                Image(systemName: context.attributes.isAlwaysOn ? "ear" : "record.circle")
                    .foregroundStyle(context.state.paused ? .secondary : Look.recording)
            } compactTrailing: {
                Elapsed(state: context.state, alwaysOn: context.attributes.isAlwaysOn)
                    .font(.caption.monospacedDigit())
                    .frame(maxWidth: 52)
            } minimal: {
                Image(systemName: context.attributes.isAlwaysOn ? "ear" : "record.circle")
                    .foregroundStyle(Look.recording)
            }
        }
    }
}

private struct LockScreenView: View {
    let attributes: RecordingActivityAttributes
    let state: RecordingActivityAttributes.ContentState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle().fill(state.paused ? Color.secondary : Look.recording).frame(width: 10, height: 10)
                Text(headline).font(.headline)
                Spacer()
                Elapsed(state: state, alwaysOn: attributes.isAlwaysOn)
                    .font(.headline.monospacedDigit())
            }
            ActivityButtons(attributes: attributes, state: state)
        }
        .padding(16)
    }

    private var headline: String {
        if attributes.isAlwaysOn { return "Listening" }
        return state.paused ? "Paused · \(attributes.label)" : "Recording · \(attributes.label)"
    }
}

private struct Elapsed: View {
    let state: RecordingActivityAttributes.ContentState
    let alwaysOn: Bool

    var body: some View {
        if alwaysOn {
            // Always on: the conversation being written down, else nothing (E4)
            if let since = state.conversationStartedAt {
                Text(timerInterval: since...Date.distantFuture, countsDown: false)
                    .multilineTextAlignment(.trailing)
            }
        } else if state.paused {
            Text("Paused")
        } else {
            Text(timerInterval: state.startedAt...Date.distantFuture, countsDown: false)
                .multilineTextAlignment(.trailing)
        }
    }
}

private struct ActivityButtons: View {
    let attributes: RecordingActivityAttributes
    let state: RecordingActivityAttributes.ContentState

    var body: some View {
        HStack(spacing: 10) {
            if attributes.isAlwaysOn {
                Button(intent: MarkMomentIntent()) {
                    Label(state.marks > 0 ? "★ \(state.marks)" : "Mark", systemImage: "star")
                }
                Button(intent: TurnOffAlwaysOnIntent()) {
                    Label("Turn off", systemImage: "ear.slash")
                }
            } else {
                Button(intent: MarkMomentIntent()) {
                    Label(state.marks > 0 ? "★ \(state.marks)" : "Mark", systemImage: "star")
                }
                Button(intent: PauseResumeRecordingIntent()) {
                    Label(state.paused ? "Resume" : "Pause", systemImage: state.paused ? "play.fill" : "pause.fill")
                }
                Button(intent: StopRecordingIntent()) {
                    Label("Stop", systemImage: "stop.fill")
                }
                if state.offersScreen {
                    Button(intent: CaptureScreenIntent()) {
                        Label("Capture screen", systemImage: "rectangle.on.rectangle")
                    }
                }
            }
        }
        .labelStyle(.titleAndIcon)
        .font(.caption.weight(.semibold))
        .buttonStyle(.bordered)
        .tint(Look.accent)
    }
}

/// Control Center, Lock Screen, Action button: Record.
struct RecordControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.nofriction.meetings.record") {
            ControlWidgetButton(action: RecordNowIntent()) {
                Label("Record", systemImage: "mic.fill")
            }
        }
        .displayName("Record")
        .description("Records the meeting on now, or starts a recording with your last choices.")
    }
}

/// Control Center: the Always on toggle.
struct AlwaysOnControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: "com.nofriction.meetings.always-on", provider: AlwaysOnValue()) { isOn in
            ControlWidgetToggle("Always on", isOn: isOn, action: AlwaysOnIntent()) { on in
                Label(on ? "Listening" : "Off", systemImage: on ? "ear.fill" : "ear")
            }
        }
        .displayName("Always on")
        .description("Keeps the microphone on and writes down everything it hears.")
    }
}

/// Whether Always on is listening, as the app last wrote it to the App Group.
struct AlwaysOnValue: ControlValueProvider {
    var previewValue: Bool { false }

    func currentValue() async throws -> Bool {
        RecordingIntents.shared?.bool(forKey: RecordingIntents.alwaysOnRunningKey) ?? false
    }
}
