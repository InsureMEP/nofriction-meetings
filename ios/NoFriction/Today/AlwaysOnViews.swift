import SwiftData
import SwiftUI

/// Always on on the Record tab (docs/AUTO_RECORDING.md §5.5, §7.5): the
/// button, "Listening" with the level and the conversation's live lines,
/// Type a note, Turn off, why it stopped, and Your day.
struct AlwaysOnCard: View {
    @Environment(AlwaysOnController.self) private var alwaysOn
    @Environment(\.modelContext) private var context
    @AppStorage(AlwaysOnController.Keys.listenOn) private var listenOn = "iphone"
    @State private var showNotice = false
    @State private var showYourDay = false
    @State private var note = ""
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Always on", systemImage: alwaysOn.isListening ? "ear.fill" : "ear").font(.headline)
                Spacer()
                Button("Your day") { showYourDay = true }
                    .font(.subheadline)
                    .accessibilityIdentifier("your-day")
            }
            switch alwaysOn.status {
            case .listening:
                HStack(spacing: 8) {
                    Circle().fill(Theme.recording).frame(width: 8, height: 8)
                    Text(alwaysOn.conversationID == nil ? "Listening" : "Listening · a conversation is being written down")
                        .font(.subheadline)
                    Spacer()
                    LevelBar(level: alwaysOn.level)
                }
                if let lines = liveLines, !lines.isEmpty {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                    }
                }
                if !alwaysOn.partial.isEmpty {
                    Text(alwaysOn.partial).font(.subheadline).foregroundStyle(.tertiary).lineLimit(2)
                }
                HStack {
                    TextField("Type a note", text: $note)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(keepNote)
                    Button("Turn off") { alwaysOn.turnOff() }
                        .accessibilityIdentifier("always-on-off")
                }
            case .yielded:
                Text("Paused while this recording runs. It carries on after.").font(.subheadline).foregroundStyle(.secondary)
            case .starting:
                Text("Starting…").font(.subheadline).foregroundStyle(.secondary)
            case .off, .stopped:
                if case .stopped(let reason) = alwaysOn.status {
                    Text(reason.label).font(.subheadline).foregroundStyle(Theme.accent)
                }
                if AlwaysOnController.watchListeningAvailable {
                    Picker("Listen on", selection: $listenOn) {
                        Text(DeviceName.current).tag("iphone")
                        Text("Apple Watch").tag("watch")
                    }
                    .pickerStyle(.segmented)
                }
                if AlwaysOnController.watchListeningAvailable && listenOn == "watch" {
                    // The watch listens; this iPhone transcribes its parts as they arrive (§7.5, §8)
                    Text("Turn it on on your Apple Watch: open noFriction and tap Always on. This iPhone writes down what it hears, a few minutes behind.")
                        .font(.subheadline).foregroundStyle(.secondary)
                        .accessibilityIdentifier("always-on-watch-hint")
                } else {
                    Button {
                        if alwaysOn.noticeAccepted { turnOn(accepted: false) } else { showNotice = true }
                    } label: {
                        Label("Turn on Always on", systemImage: "ear")
                    }
                    .accessibilityIdentifier("always-on-on")
                }
            }
            if let error { Text(error).font(.caption).foregroundStyle(Theme.recording) }
        }
        .padding(14)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
        .padding(.horizontal, 16)
        .padding(.bottom, 8)
        .sheet(isPresented: $showNotice) { AlwaysOnNoticeSheet { turnOn(accepted: true) } }
        .sheet(isPresented: $showYourDay) { YourDaySheet() }
    }

    /// The open conversation's last lines
    private var liveLines: [String]? {
        guard let id = alwaysOn.conversationID,
              let meeting = (try? context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.id == id })))?.first else { return nil }
        return meeting.orderedSegments.suffix(3).map { RedactionText.plain($0.text) }
    }

    private func turnOn(accepted: Bool) {
        Task {
            do {
                try await alwaysOn.turnOn(noticeAccepted: accepted)
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func keepNote() {
        let text = note
        guard alwaysOn.addNote(text) != nil else { return }
        note = ""
    }
}

private struct LevelBar: View {
    let level: Float

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Theme.hairline)
                Capsule().fill(Theme.accent).frame(width: geo.size.width * CGFloat(max(0.04, min(1, level))))
            }
        }
        .frame(width: 60, height: 6)
        .accessibilityHidden(true)
    }
}

/// The Always on notice (§5.6), once per device, before it starts.
struct AlwaysOnNoticeSheet: View {
    static let text = "Always on keeps the microphone on and writes down everything it hears, including people who aren't in a meeting with you. Turn it off where recording isn't allowed, and tell people nearby."
    let onContinue: () -> Void

    var body: some View {
        NoticeSheetBody(icon: "ear", title: "Always on", text: Self.text,
                        detail: "Everything is transcribed on this device. Each conversation is saved as a recording in the Always on notebook. If Always on also runs on your Mac, a conversation near both is recorded twice.",
                        onContinue: onContinue)
    }
}

/// Your day (E3, Pro) from the Always on card: today's Make Your day / Make
/// again, then every day's page, newest first.
struct YourDaySheet: View {
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \DayNote.day, order: .reverse) private var notes: [DayNote]
    private var today: String { TodayPlan.localDay(.now) }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    YourDayMakeButton(day: today, note: notes.first { $0.day == today })
                } footer: {
                    Text(YourDayPage.footer)
                }
                ForEach(notes, id: \.id) { day in
                    Section(YourDayPage.dayLabel(day.day)) { YourDayText(note: day) }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("Your day")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }
}
/// One day's Your day (§5.7): its page, and Make Your day / Make again. Opened
/// from the day's group in Recordings and from the Always on notebook's page.
struct YourDayPage: View {
    let day: String
    @Query private var notes: [DayNote]
    init(day: String) {
        self.day = day
        _notes = Query(filter: #Predicate<DayNote> { $0.day == day })
    }
    static let footer = "Made from the day's recordings and your typed notes, with the AI you set up. Deleting or striking something in one of them removes it."
    /// "Thursday, December 4" for "2026-12-04"
    static func dayLabel(_ day: String, timeZone: TimeZone = .current) -> String {
        let p = day.split(separator: "-").compactMap { Int($0) }
        guard p.count == 3, let date = TodayPlan.gregorian(timeZone).date(from: DateComponents(year: p[0], month: p[1], day: p[2])) else { return day }
        return date.formatted(.dateTime.weekday(.wide).month(.wide).day())
    }
    /// What a link to it says: "Your day" when there is one, else "Make Your day"
    static func linkTitle(_ note: DayNote?) -> String {
        guard let note, !note.wasRemoved else { return "Make Your day" }
        return "Your day"
    }
    var body: some View {
        List {
            Section {
                YourDayMakeButton(day: day, note: notes.first)
            } footer: {
                Text(Self.footer)
            }
            if let note = notes.first {
                Section { YourDayText(note: note) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle(Self.dayLabel(day))
        .navigationBarTitleDisplayMode(.inline)
    }
}
/// A day's notes, or the marker after a Delete or Strike removed them.
private struct YourDayText: View {
    let note: DayNote
    var body: some View {
        if note.wasRemoved {
            Text(DayNote.removedMarker).foregroundStyle(.secondary)
        } else {
            NotesMarkdownView(markdown: note.markdown)
        }
    }
}
/// Make Your day / Make again for one day (Pro; paywall `your_day`).
struct YourDayMakeButton: View {
    let day: String
    let note: DayNote?
    @Environment(Store.self) private var store
    @Environment(AISettings.self) private var aiSettings
    @Environment(\.modelContext) private var context
    @State private var making = false
    @State private var error: String?
    @State private var showPaywall = false
    var body: some View {
        Button(note == nil || note?.wasRemoved == true ? "Make Your day" : "Make again") { make() }
            .disabled(making)
            .accessibilityIdentifier("make-your-day")
            .sheet(isPresented: $showPaywall) { PaywallView(feature: .yourDay) }
        if making { ProgressView("Making Your day…") }
        if let error { Text(error).foregroundStyle(Theme.recording) }
    }
    private func make() {
        guard store.isPro else {
            showPaywall = true
            return
        }
        guard let endpoint = aiSettings.endpoint() else {
            error = DayNoteMaker.Failure.noAI.errorDescription
            return
        }
        guard endpoint.consentGranted || !endpoint.needsConsent else {
            error = "Allow your AI provider in Settings → AI first."
            return
        }
        making = true
        error = nil
        Task {
            defer { making = false }
            do {
                try await DayNoteMaker.make(day: day, isPro: store.isPro, endpoint: endpoint, context: context)
            } catch {
                self.error = (error as? LocalizedError)?.errorDescription.map { "Couldn't make Your day: \($0)" }
                    ?? "Couldn't make Your day: \(error.localizedDescription)"
            }
        }
    }
}
