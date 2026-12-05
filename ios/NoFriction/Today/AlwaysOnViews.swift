import SwiftData
import SwiftUI

/// Always on on the Record tab (docs/AUTO_RECORDING.md §5.5, §7.5): the
/// switch, "Listening" with the level and the conversation's live lines,
/// Type a note, Turn off, why it stopped, the watch's state, and Your day
/// once today has a conversation (E3, amended 2b).
struct AlwaysOnCard: View {
    @Environment(AlwaysOnController.self) private var alwaysOn
    @Environment(\.modelContext) private var context
    @AppStorage(AlwaysOnController.Keys.listenOn) private var listenOn = "iphone"
    @AppStorage("alwaysOnOfferDismissed") private var offerDismissed = false
    @AppStorage(WatchListeningLine.sinceKey) private var watchSince = 0.0
    @AppStorage(WatchListeningLine.lastEndKey) private var watchLastEnd = 0.0
    @AppStorage(WatchListeningLine.finalKey) private var watchFinal = false
    @State private var showNotice = false
    @State private var showYourDay = false
    @State private var note = ""
    @State private var error: String?

    var body: some View {
        // Off and dismissed: nothing; a stop (a call, battery) and listening
        // on the watch (its state, A-14) always show
        if !(alwaysOn.status == .off && offerDismissed && error == nil && !onWatch) {
            VStack(alignment: .leading, spacing: 10) {
                switch alwaysOn.status {
                case .off, .stopped:
                    offRows
                default:
                    HStack {
                        Label("Always on", systemImage: alwaysOn.isListening ? "ear.fill" : "ear").font(.headline)
                        Spacer()
                        yourDayButton
                    }
                    onRows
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
    }

    @ViewBuilder private var onRows: some View {
        switch alwaysOn.status {
        case .listening:
            HStack(spacing: 8) {
                Circle().fill(Theme.recording).frame(width: 8, height: 8)
                Text("Listening")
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
            Text("Paused while a recording runs. Listens again after.").font(.subheadline).foregroundStyle(.secondary)
        default:
            Text("Starting…").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    /// Off or stopped: one row with the switch (or, listening on the watch,
    /// the watch's state), one line, Listen on, Not now (A-16).
    @ViewBuilder private var offRows: some View {
        if case .stopped(let reason) = alwaysOn.status {
            Text(reason.label).font(.subheadline).foregroundStyle(Theme.accent)
        }
        if onWatch {
            HStack {
                Label("Always on", systemImage: "ear").font(.headline)
                Spacer()
                yourDayButton
            }
            // The watch listens; this iPhone transcribes its parts as they arrive (§7.5, §8)
            TimelineView(.periodic(from: .now, by: 60)) { ctx in
                Text(WatchListeningLine.text(since: watchSince > 0 ? Date(timeIntervalSince1970: watchSince) : nil,
                                             lastEnd: watchLastEnd > 0 ? Date(timeIntervalSince1970: watchLastEnd) : nil,
                                             final: watchFinal, now: ctx.date)
                     ?? "Turn it on on your Apple Watch: open noFriction and tap Always on. This iPhone writes down what it hears, a few minutes behind.")
                    .font(.subheadline).foregroundStyle(.secondary)
            }
            .accessibilityIdentifier("always-on-watch-hint")
        } else {
            Toggle(isOn: Binding(get: { false }, set: { on in
                guard on else { return }
                if alwaysOn.noticeAccepted { turnOn(accepted: false) } else { showNotice = true }
            })) {
                Label("Always on", systemImage: "ear").font(.headline)
            }
            .accessibilityIdentifier("always-on-on")
            Text("Write down every conversation on this \(DeviceName.current).")
                .font(.subheadline).foregroundStyle(.secondary)
        }
        if AlwaysOnController.watchListeningAvailable {
            Picker("Listen on", selection: $listenOn) {
                Text(DeviceName.current).tag("iphone")
                Text("Apple Watch").tag("watch")
            }
            .pickerStyle(.segmented)
        }
        // Not now hides the card, so never while it shows the watch's state
        let showsNotNow = alwaysOn.status == .off && !offerDismissed && !onWatch
        if showsNotNow || (!onWatch && offersYourDay) {
            HStack {
                if showsNotNow {
                    Button("Not now") { offerDismissed = true }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("always-on-not-now")
                }
                Spacer()
                if !onWatch { yourDayButton }
            }
        }
    }

    /// Listen on is Apple Watch: the card shows the watch's state
    private var onWatch: Bool { AlwaysOnController.watchListeningAvailable && listenOn == "watch" }

    @ViewBuilder private var yourDayButton: some View {
        if offersYourDay {
            Button("Your day") { showYourDay = true }
                .font(.subheadline)
                .accessibilityIdentifier("your-day")
        }
    }

    /// Your day only once today has an Always on conversation, or today's Your day exists (E3, 2b)
    private var offersYourDay: Bool {
        let now = Date.now
        let day = TodayPlan.localDay(now)
        let since = TodayPlan.dayBounds(of: now).start
        let tag = Meeting.StartedBy.alwaysOn
        var conversations = FetchDescriptor<Meeting>(predicate: #Predicate { $0.startedBy == tag && $0.startedAt >= since })
        conversations.fetchLimit = 1
        var notes = FetchDescriptor<DayNote>(predicate: #Predicate { $0.day == day })
        notes.fetchLimit = 1
        let today = (try? context.fetch(conversations)) ?? []
        return YourDayOffer.today(meetings: today, now: now) || !((try? context.fetch(notes)) ?? []).isEmpty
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

/// Where Make Your day is offered (E3, amended 2b): the Always on card only
/// once today has a conversation; a day in Recordings only with 2 or more
/// recordings or any Always on conversation. A Your day already made always shows.
enum YourDayOffer {
    static func today(meetings: [Meeting], now: Date, timeZone: TimeZone = .current) -> Bool {
        let day = TodayPlan.localDay(now, timeZone: timeZone)
        return meetings.contains { $0.isAlwaysOn && TodayPlan.localDay($0.startedAt, timeZone: timeZone) == day }
    }
    static func day(_ meetings: [Meeting]) -> Bool {
        meetings.count >= 2 || meetings.contains(where: \.isAlwaysOn)
    }
}

/// The Always on card with Apple Watch chosen (A-14): what the watch's
/// Always on parts said last. Ids and times only, never text.
enum WatchListeningLine {
    static let sessionKey = "watchAlwaysOnSession"
    static let sinceKey = "watchAlwaysOnSince"
    static let lastEndKey = "watchAlwaysOnLastEnd"
    static let finalKey = "watchAlwaysOnFinal"
    /// A part covers 5 minutes and arrives a little after: longer than this
    /// since the last one ended and the watch isn't known to listen
    static let freshFor: TimeInterval = 11 * 60

    /// "Apple Watch: listening since 9:14 AM", "Apple Watch: off since
    /// 10:02 AM", or nil (nothing known: the card shows how to turn it on).
    static func text(since: Date?, lastEnd: Date?, final: Bool, now: Date,
                     locale: Locale = .current, timeZone: TimeZone = .current) -> String? {
        guard let lastEnd else { return nil }
        let time = { (d: Date) in d.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale, timeZone: timeZone)) }
        if final { return "Apple Watch: off since \(time(lastEnd))" }
        guard let since, now.timeIntervalSince(lastEnd) < freshFor else { return nil }
        return "Apple Watch: listening since \(time(since))"
    }

    /// An Always on part from the watch was stored: its session, when the
    /// session started, where the latest part ends, and whether it was the last.
    static func record(session: UUID, startedAt: Date, endedAt: Date, final: Bool, defaults: UserDefaults = .standard) {
        let id = session.uuidString
        if defaults.string(forKey: sessionKey) == id {
            let since = defaults.double(forKey: sinceKey)
            defaults.set(since > 0 ? min(since, startedAt.timeIntervalSince1970) : startedAt.timeIntervalSince1970, forKey: sinceKey)
            defaults.set(max(defaults.double(forKey: lastEndKey), endedAt.timeIntervalSince1970), forKey: lastEndKey)
            defaults.set(final || defaults.bool(forKey: finalKey), forKey: finalKey)
        } else {
            defaults.set(id, forKey: sessionKey)
            defaults.set(startedAt.timeIntervalSince1970, forKey: sinceKey)
            defaults.set(endedAt.timeIntervalSince1970, forKey: lastEndKey)
            defaults.set(final, forKey: finalKey)
        }
    }
}
