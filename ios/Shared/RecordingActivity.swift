// Compiled into the iPhone app and the NoFrictionWidgets extension (and,
// as an empty file, the watch app): the Live Activity's attributes and the
// App Intents its buttons and the Control Center controls run
// (docs/AUTO_RECORDING.md §7.6). The system runs every `perform()` in the
// app's process, where the recording and Always on live; the extension only
// draws. No network, no transcript text, no title or notebook: the Lock
// Screen is visible to others.
#if os(iOS)
import ActivityKit
import AppIntents
import Foundation

struct RecordingActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable, Sendable {
        var startedAt: Date
        var paused: Bool
        /// Always on: listening (no conversation is a recording yet)
        var listening: Bool
        var marks: Int
        /// A Today item with Screens "Ask me": the activity offers Capture screen
        var offersScreen: Bool = false
        /// Always on: when the conversation being written down started (its minutes show); nil between conversations
        var conversationStartedAt: Date? = nil
    }

    /// `meeting` | `class` | `personal` | `always_on`
    var kind: String

    static let alwaysOn = "always_on"

    /// "Meeting", "Class", "Personal", "Always on"
    var label: String {
        switch kind {
        case "class": "Class"
        case "personal": "Personal"
        case Self.alwaysOn: "Always on"
        default: "Meeting"
        }
    }

    var isAlwaysOn: Bool { kind == Self.alwaysOn }
}

/// What the intents ask the app to do. The app sets `RecordingIntents.handler`
/// at launch; in the widget extension there is none (the system runs the
/// intents in the app).
@MainActor
protocol RecordingIntentHandling: AnyObject {
    /// The Record control: the Today item on now or within 15 minutes, else
    /// a plain recording with the remembered type and length
    func recordNow() async throws
    func setAlwaysOn(_ on: Bool) async throws
    func mark()
    func togglePause()
    func stop() async
    func turnOffAlwaysOn() async
    func captureScreen()
}

@MainActor
enum RecordingIntents {
    static weak var handler: RecordingIntentHandling?

    static func require() throws -> RecordingIntentHandling {
        guard let handler else { throw RecordingIntentRefusal("Open noFriction once, then try again.") }
        return handler
    }

    /// App Group flags the controls read (no text, just on or off)
    nonisolated static let groupID = "group.com.nofriction.meetings"
    nonisolated static let alwaysOnRunningKey = "alwaysOnRunning"
    nonisolated static var shared: UserDefaults? { UserDefaults(suiteName: groupID) }
}

/// A refusal the system shows as the intent's message ("Accept the notice in noFriction first.").
struct RecordingIntentRefusal: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

/// Control Center, Lock Screen, Action button: **Record**, in the background.
struct RecordNowIntent: AudioRecordingIntent {
    static let title: LocalizedStringResource = "Record"
    static let description = IntentDescription("Records the meeting on now in noFriction, or starts a recording with your last choices.")

    @MainActor
    func perform() async throws -> some IntentResult {
        try await RecordingIntents.require().recordNow()
        return .result()
    }
}

/// Control Center: the **Always on** toggle.
struct AlwaysOnIntent: SetValueIntent, AudioRecordingIntent {
    static let title: LocalizedStringResource = "Always on"
    static let description = IntentDescription("Turns noFriction's Always on listening on or off.")

    @Parameter(title: "Always on")
    var value: Bool

    init() {}

    @MainActor
    func perform() async throws -> some IntentResult {
        try await RecordingIntents.require().setAlwaysOn(value)
        return .result()
    }
}

/// Live Activity: ★
struct MarkMomentIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Mark"
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        try RecordingIntents.require().mark()
        return .result()
    }
}

/// Live Activity: Pause / Resume
struct PauseResumeRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Pause or resume"
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        try RecordingIntents.require().togglePause()
        return .result()
    }
}

/// Live Activity: Stop (the user's Stop path, so the recording ends as it does from the app)
struct StopRecordingIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Stop"
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        await (try RecordingIntents.require()).stop()
        return .result()
    }
}

/// Live Activity (Always on): Turn off
struct TurnOffAlwaysOnIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Turn off Always on"
    static let isDiscoverable = false

    @MainActor
    func perform() async throws -> some IntentResult {
        await (try RecordingIntents.require()).turnOffAlwaysOn()
        return .result()
    }
}

/// Live Activity (a Today item with Screens "Ask me"): opens noFriction with
/// Apple's broadcast sheet; screen capture starts only from a tap on it.
struct CaptureScreenIntent: AppIntent {
    static let title: LocalizedStringResource = "Capture screen"
    static let isDiscoverable = false
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        try RecordingIntents.require().captureScreen()
        return .result()
    }
}
#endif
