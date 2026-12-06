import SwiftUI
import WidgetKit

/// The watch complication (docs/AUTO_RECORDING.md §8.6): Always on with a
/// filled dot and "On", or "Off"; Rectangular also shows when the next
/// meeting recorded on the watch starts (no title). A tap opens the app at
/// Always on. The watch app writes the state to the App Group and reloads
/// the timelines on every change; nothing here reads anything else.
@main
struct NoFrictionWatchWidgets: WidgetBundle {
    var body: some Widget {
        AlwaysOnComplication()
    }
}

struct AlwaysOnComplication: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "AlwaysOn", provider: ComplicationProvider()) { entry in
            ComplicationView(entry: entry)
                .containerBackground(.black, for: .widget)
                .widgetURL(ComplicationState.url)
        }
        .configurationDisplayName("Always on")
        .description("Whether Always on is listening, and your next meeting on the watch.")
        .supportedFamilies([.accessoryCircular, .accessoryCorner, .accessoryRectangular, .accessoryInline])
    }
}

struct ComplicationEntry: TimelineEntry {
    var date: Date
    var state: ComplicationState
}

struct ComplicationProvider: TimelineProvider {
    func placeholder(in context: Context) -> ComplicationEntry {
        ComplicationEntry(date: .now, state: ComplicationState(alwaysOn: true, next: nil))
    }

    func getSnapshot(in context: Context, completion: @escaping (ComplicationEntry) -> Void) {
        completion(ComplicationEntry(date: .now, state: .read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<ComplicationEntry>) -> Void) {
        var state = ComplicationState.read()
        let now = Date()
        var entries = [ComplicationEntry(date: now, state: state)]
        // "Next 10:00" goes once that meeting has started
        if let next = state.next, next > now {
            state.next = nil
            entries.append(ComplicationEntry(date: next, state: state))
        }
        completion(Timeline(entries: entries, policy: .never))
    }
}

struct ComplicationView: View {
    @Environment(\.widgetFamily) private var family
    let entry: ComplicationEntry

    private var on: Bool { entry.state.alwaysOn }
    private var word: String { on ? "On" : "Off" }

    var body: some View {
        switch family {
        case .accessoryCircular:
            VStack(spacing: 1) {
                Image(systemName: on ? "circle.fill" : "circle")
                    .font(.caption2)
                Text(word).font(.caption.weight(.semibold))
            }
            .accessibilityLabel("Always on \(word)")
        case .accessoryCorner:
            Image(systemName: on ? "ear.fill" : "ear")
                .font(.title3)
                .widgetLabel { Text(word) }
                .accessibilityLabel("Always on \(word)")
        case .accessoryInline:
            Text(Image(systemName: on ? "circle.fill" : "circle")) + Text(on ? " Always on: On" : " Always on: Off")
        default:
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 4) {
                    Image(systemName: on ? "circle.fill" : "circle").font(.caption2)
                    Text("Always on \(word)").font(.headline)
                }
                if let next = entry.state.nextText() {
                    Text(next).font(.caption)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
