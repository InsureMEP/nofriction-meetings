import SwiftData
import SwiftUI

/// Today on the Record tab and in Settings (docs/AUTO_RECORDING.md §5.2,
/// §7): the day's meetings, each with its Record switch and why it is what
/// it is, the item sheet (Record on, Screens, Type, Notebook, rules), and the
/// standing rules.

/// "Recorded before", "Has a call link", …
enum TodayLabels {
    static func why(_ item: PlanItem) -> String? {
        switch TodayPlan.Why(rawValue: item.why) ?? TodayPlan.Why.none {
        case .rule: "Your rule"
        case .declined: "You declined"
        case .recordedBefore: "Recorded before"
        case .callLink: "Has a call link"
        case .picked: "You picked it"
        case .none: nil
        }
    }

    static func state(_ item: PlanItem) -> String? {
        switch item.itemState {
        case .planned: nil
        case .recording: "Recording now"
        case .recorded: recorded(item)
        case .missed: "Missed: " + (item.reason.flatMap(TodayPlan.MissReason.init(rawValue:))?.label ?? "Not recorded")
        case .canceled: "Canceled"
        }
    }

    /// "Recorded on your Mac" for an item another device recorded (synced, E2)
    private static func recorded(_ item: PlanItem) -> String {
        if let on = TodayPlan.RecordOn(rawValue: item.recordOn), on != TodayStore.device {
            return "Recorded on \(device(on).lowercasedFirst)"
        }
        return "Recorded"
    }
    static func time(_ item: PlanItem) -> String {
        "\(item.startAt.formatted(date: .omitted, time: .shortened)) – \(item.endAt.formatted(date: .omitted, time: .shortened))"
    }

    static func screens(_ s: TodayPlan.Screens) -> String {
        switch s {
        case .none: "None"
        case .ask: "Ask me"
        case .whole: "Whole screen"
        case .window: "Meeting window"
        }
    }
    static func device(_ on: TodayPlan.RecordOn) -> String {
        switch on {
        case .iphone: DeviceName.current == "iPad" ? "iPad" : "iPhone"
        case .watch: "Apple Watch"
        case .mac: "Your Mac"
        }
    }
}

private extension String {
    /// "Your Mac" → "your Mac" in the middle of a sentence; "iPhone" stays
    var lowercasedFirst: String { hasPrefix("Your ") ? "your " + dropFirst(5) : self }
}
/// The Record tab's Today card: the next meetings, each with Record. While
/// Today is off and the calendar can be read: one line offering it (A-2).
struct TodayCard: View {
    @Environment(TodayStore.self) private var today
    @State private var showList = false
    @State private var showNotice = false
    @State private var error: String?
    @AppStorage("todayOfferDismissed") private var offerDismissed = false

    var body: some View {
        if today.isEnabled {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Today", systemImage: "calendar.badge.clock").font(.headline)
                    Spacer()
                    Button("All \(today.visibleItems.count)") { showList = true }
                        .font(.subheadline)
                        .accessibilityIdentifier("today-all")
                }
                if let problem = today.problem {
                    Text(problem).font(.subheadline).foregroundStyle(.secondary)
                    if CalendarService.shared.isDenied {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                        .font(.subheadline)
                    }
                } else if upcoming.isEmpty {
                    Text(today.visibleItems.isEmpty ? "Nothing on your calendar today" : "Nothing else to record today.")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    ForEach(upcoming, id: \.id) { item in
                        TodayRow(item: item)
                    }
                    if today.more > 0 {
                        Text("+\(today.more) more in your calendar").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .padding(14)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .sheet(isPresented: $showList) { TodayListSheet() }
        } else if !offerDismissed && CalendarService.shared.isAuthorized {
            VStack(alignment: .leading, spacing: 10) {
                Text("Record your meetings by themselves?").font(.subheadline)
                HStack(spacing: 20) {
                    Button("Plan today") {
                        if today.noticeAccepted { accept() } else { showNotice = true }
                    }
                    .font(.subheadline.weight(.semibold))
                    .accessibilityIdentifier("today-offer")
                    Button("Not now") { offerDismissed = true }
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("today-offer-not-now")
                }
                if let error { Text(error).font(.caption).foregroundStyle(Theme.recording) }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14))
            .padding(.horizontal, 16)
            .padding(.bottom, 8)
            .sheet(isPresented: $showNotice) { TodayNoticeSheet { accept() } }
        }
    }

    private func accept() {
        Task {
            do {
                try await TodayStore.acceptNotice(today)
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    /// The next three not over yet
    private var upcoming: [PlanItem] {
        let now = Date()
        return Array(today.visibleItems.filter { $0.endAt > now && ($0.itemState == .planned || $0.itemState == .recording) }.prefix(3))
    }
}

/// One meeting: time, title, why, and its Record switch.
struct TodayRow: View {
    @Environment(TodayStore.self) private var today
    let item: PlanItem
    @State private var error: String?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title).font(.subheadline.weight(.medium)).lineLimit(2)
                Text(TodayLabels.time(item)).font(.caption).foregroundStyle(.secondary)
                if let line = TodayLabels.state(item) ?? TodayLabels.why(item) {
                    Text(line).font(.caption).foregroundStyle(item.itemState == .missed ? Theme.accent : .secondary)
                }
                if item.itemState == .planned, item.record, today.paired, item.recordOn != TodayStore.device.rawValue {
                    // Today syncs: only the device named records it
                    Text("Records on \(TodayLabels.device(TodayPlan.RecordOn(rawValue: item.recordOn) ?? .mac).lowercasedFirst)")
                        .font(.caption).foregroundStyle(.secondary)
                } else if item.itemState == .planned, !today.paired, today.usuallyOnMac(item) {
                    Text("Usually recorded on your Mac").font(.caption).foregroundStyle(.secondary)
                }
                if let error { Text(error).font(.caption).foregroundStyle(Theme.recording) }
            }
            Spacer()
            if item.itemState == .planned {
                Toggle("Record", isOn: Binding(get: { item.record }, set: { on in
                    do { try today.setItem(item.id, .init(record: on)) } catch { self.error = error.localizedDescription }
                }))
                .labelsHidden()
                .accessibilityLabel("Record \(item.title)")
            } else if item.itemState == .recording {
                Image(systemName: "record.circle").foregroundStyle(Theme.recording).accessibilityLabel("Recording now")
            }
        }
        .accessibilityElement(children: .combine)
    }
}

/// Every meeting today, and each one's sheet.
struct TodayListSheet: View {
    @Environment(TodayStore.self) private var today
    @Environment(\.dismiss) private var dismiss
    @State private var selected: PlanItem?

    var body: some View {
        NavigationStack {
            List {
                if let problem = today.problem {
                    Text(problem).foregroundStyle(.secondary)
                }
                ForEach(today.items, id: \.id) { item in
                    Button { selected = item } label: { TodayRow(item: item) }
                        .buttonStyle(.plain)
                }
                if today.more > 0 {
                    Text("+\(today.more) more in your calendar").font(.caption).foregroundStyle(.secondary)
                }
                if today.items.isEmpty && today.problem == nil {
                    Text("Nothing on your calendar today").foregroundStyle(.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle("Today")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            // Opening the list reads the calendar again (a meeting added at noon appears)
            .onAppear { today.plan(notify: false) }
            .sheet(item: Binding(get: { selected.map(PlanItemRef.init) }, set: { selected = $0?.item })) { ref in
                TodayItemSheet(item: ref.item)
            }
        }
    }
}

private struct PlanItemRef: Identifiable {
    let item: PlanItem
    var id: String { item.id }
}

/// One meeting's choices: Record, Record on, Screens, Type, Notebook, and the rules.
struct TodayItemSheet: View {
    @Environment(TodayStore.self) private var today
    @Environment(PhoneWatchLink.self) private var watch
    @Environment(\.dismiss) private var dismiss
    let item: PlanItem
    @State private var notebook = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LabeledContent("When", value: TodayLabels.time(item))
                    if let state = TodayLabels.state(item) { LabeledContent("Status", value: state) }
                    if let why = TodayLabels.why(item) { LabeledContent("Why", value: why) }
                }
                Section {
                    Toggle("Record", isOn: bind(\.record) { .init(record: $0) })
                    let withWatch = AlwaysOnController.watchListeningAvailable && watch.isPaired && watch.isWatchAppInstalled
                    let recordOn = TodayPlan.RecordOn(rawValue: item.recordOn) ?? .iphone
                    // Your Mac only when Today syncs with it (§5.4)
                    if withWatch || today.paired {
                        Picker("Record on", selection: Binding(get: { recordOn }, set: { apply(.init(recordOn: $0)) })) {
                            if today.paired { Text(TodayLabels.device(.mac)).tag(TodayPlan.RecordOn.mac) }
                            Text(TodayLabels.device(.iphone)).tag(TodayPlan.RecordOn.iphone)
                            if withWatch { Text("Apple Watch").tag(TodayPlan.RecordOn.watch) }
                        }
                    }
                    if recordOn != .watch {
                        Picker("Screens", selection: Binding(get: { TodayPlan.Screens(rawValue: item.screens) ?? TodayPlan.Screens.none },
                                                             set: { apply(.init(screens: $0)) })) {
                            ForEach(TodayStore.screens(for: recordOn), id: \.self) { Text(TodayLabels.screens($0)).tag($0) }
                        }
                    }
                } footer: {
                    if TodayPlan.RecordOn(rawValue: item.recordOn) == .mac {
                        Text("Your Mac records it; this iPhone doesn't. Only the device named records it once the two have synced today.")
                    } else {
                        Text("It records the microphone by itself when the app is open or Always on is listening; otherwise a notification asks for one tap. Ask me offers Capture screen when it starts.")
                    }
                }
                .disabled(item.itemState != .planned)
                Section {
                    Picker(RecordingKind.pickerTitle, selection: Binding(get: { RecordingKind(stored: item.recordingKind) },
                                                                        set: { apply(.init(kind: $0)) })) {
                        ForEach(RecordingKind.allCases) { Text($0.label).tag($0) }
                    }
                    TextField("Notebook", text: $notebook)
                        .onSubmit { apply(.init(notebook: .some(notebook.isEmpty ? nil : notebook))) }
                }
                .disabled(item.itemState != .planned && item.itemState != .recording)
                Section("Rules") {
                    Button("Always record this series") { rule(.series, action: .always, label: item.title) }
                    Button("Never record this series") { rule(.series, action: .never, label: item.title) }
                    ForEach(today.attendees(of: item), id: \.email) { a in
                        Button("Always record meetings with \(a.name ?? PersonNames.guess(fromEmail: a.email))") {
                            addRule(.person, value: a.email, label: a.name ?? PersonNames.guess(fromEmail: a.email), action: .always)
                        }
                    }
                    Button("Always record meetings with a call link") {
                        addRule(.callLink, value: "", label: "Meetings with a call link", action: .always)
                    }
                }
                if let error {
                    Section { Text(error).foregroundStyle(Theme.recording) }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Theme.background)
            .navigationTitle(item.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .onAppear { notebook = item.notebook ?? "" }
        }
    }

    private func bind(_ key: KeyPath<PlanItem, Bool>, _ patch: @escaping (Bool) -> TodayStore.Patch) -> Binding<Bool> {
        Binding(get: { item[keyPath: key] }, set: { apply(patch($0)) })
    }

    private func apply(_ patch: TodayStore.Patch) {
        do {
            try today.setItem(item.id, patch)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func rule(_ kind: TodayPlan.RuleKind, action: TodayPlan.RuleAction, label: String) {
        let value = TodayPlan.externalID(ofKey: item.eventKey) ?? item.eventID ?? ""
        addRule(kind, value: value, label: label, action: action)
    }

    private func addRule(_ kind: TodayPlan.RuleKind, value: String, label: String, action: TodayPlan.RuleAction) {
        do {
            try today.addRule(kind: kind, value: value, label: label, action: action,
                              recordOn: TodayPlan.RecordOn(rawValue: item.recordOn) ?? TodayStore.device,
                              screens: TodayPlan.Screens(rawValue: item.screens) ?? TodayPlan.Screens.none)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Settings → Rules: the standing rules, with delete.
struct TodayRulesView: View {
    @Environment(TodayStore.self) private var today

    var body: some View {
        List {
            if today.rules.isEmpty {
                Text("No rules yet. Add one from a meeting in Today.").foregroundStyle(.secondary)
            }
            ForEach(today.rules, id: \.id) { rule in
                VStack(alignment: .leading, spacing: 2) {
                    Text(rule.label)
                    Text(Self.describe(rule)).font(.caption).foregroundStyle(.secondary)
                }
            }
            .onDelete { offsets in
                for i in offsets { today.deleteRule(today.rules[i].id) }
            }
        }
        .scrollContentBackground(.hidden)
        .background(Theme.background)
        .navigationTitle("Rules")
    }

    static func describe(_ rule: TodayRule) -> String {
        let what = rule.action == TodayPlan.RuleAction.never.rawValue ? "Never record" : "Always record"
        switch TodayPlan.RuleKind(rawValue: rule.kind) {
        case .series: return "\(what) this series"
        case .person: return "\(what) meetings with this person"
        case .callLink: return "\(what) meetings with a call link"
        case nil: return what
        }
    }
}

/// The Today notice (§5.6), once per device, before Plan today from my calendar.
struct TodayNoticeSheet: View {
    static let text = "noFriction records the meetings you pick by itself while the app is open or Always on is listening, and otherwise asks for one tap when they start. In California and some other places everyone in a conversation has to agree to be recorded. Tell people you're recording; noFriction reminds you every time it starts."
    let onContinue: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NoticeSheetBody(icon: "calendar.badge.clock", title: "Today", text: Self.text,
                        detail: "Notifications are asked for next.",
                        onContinue: onContinue)
    }
}

/// Continue / Not now (never "Allow").
struct NoticeSheetBody: View {
    let icon: String
    let title: String
    let text: String
    let detail: String?
    let onContinue: () -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Image(systemName: icon).font(.system(size: 40)).foregroundStyle(Theme.accent).accessibilityHidden(true)
            Text(title).font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Text(text).foregroundStyle(.secondary)
            if let detail { Text(detail).font(.footnote).foregroundStyle(.secondary) }
            Spacer(minLength: 0)
            Button {
                onContinue()
                dismiss()
            } label: {
                Text("Continue").frame(maxWidth: .infinity).padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .foregroundStyle(.black)
            .accessibilityIdentifier("notice-continue")
            Button("Not now") { dismiss() }.frame(maxWidth: .infinity)
        }
        .padding(24)
        .presentationDetents([.medium, .large])
        .background(Theme.background)
    }
}

/// Settings → Recording: Plan today from my calendar, Always on, quiet
/// hours, Keep Always on for, the recording notice text, and the rules.
struct TodaySettingsSection: View {
    @Environment(TodayStore.self) private var today
    @Environment(AlwaysOnController.self) private var alwaysOn
    @Environment(RecordingSession.self) private var session
    @Environment(RedactionCenter.self) private var redactions
    @Environment(ScreenCaptureCenter.self) private var screenCapture
    @Environment(\.modelContext) private var context
    @State private var showTodayNotice = false
    @State private var showAlwaysOnNotice = false
    @State private var error: String?
    @AppStorage(AlwaysOnController.Keys.quietHours) private var quietHours = QuietHours.off
    @AppStorage(AlwaysOnController.Keys.keep) private var keep = AlwaysOnController.defaultKeep
    @AppStorage(RecordingNoticeText.key) private var noticeText = RecordingNoticeText.defaultText
    @State private var pendingKeep: String?
    @State private var keepCount = 0
    @State private var noticeDraft = ""

    var body: some View {
        Section {
            Toggle("Plan today from my calendar", isOn: Binding(get: { today.isEnabled }, set: { on in
                if on && !today.noticeAccepted { showTodayNotice = true } else { setToday(on, accepted: false) }
            }))
            .accessibilityIdentifier("today-toggle")
            if today.isEnabled {
                NavigationLink("Rules") { TodayRulesView() }
            }
        } header: {
            Text("Today")
        } footer: {
            Text("Once a day noFriction reads your calendar and lists the day's meetings; the ones you tick record by themselves. It starts in the app, under Always on, or from one tap on a notification.")
        }
        Section {
            Toggle("Always on", isOn: Binding(get: { alwaysOn.isEnabled || alwaysOn.isRunning }, set: { on in
                if on {
                    if alwaysOn.noticeAccepted { turnOnAlwaysOn(accepted: false) } else { showAlwaysOnNotice = true }
                } else {
                    alwaysOn.turnOff()
                }
            }))
            .accessibilityIdentifier("always-on-toggle")
            Toggle("Quiet hours", isOn: Binding(get: { quietHours != QuietHours.off }, set: { quietHours = $0 ? QuietHours.defaultSpan : QuietHours.off }))
            if quietHours != QuietHours.off {
                DatePicker("From", selection: quietBinding(start: true), displayedComponents: .hourAndMinute)
                DatePicker("Until", selection: quietBinding(start: false), displayedComponents: .hourAndMinute)
            }
            Picker("Keep Always on for", selection: Binding(get: { keep }, set: { choose(keep: $0) })) {
                Text("90 days if unused").tag("unused_90")
                Text("Forever").tag("forever")
                Text("1 year").tag("365")
                Text("90 days").tag("90")
                Text("30 days").tag("30")
                Text("7 days").tag("7")
            }
        } header: {
            Text("Always on")
        } footer: {
            Text("Always on keeps the microphone on and writes down every conversation as it happens, on this \(DeviceName.current). Its audio is kept 7 days, then only the transcript. iOS can't turn the microphone back on by itself, so after a call, low battery or quiet hours it stops and a notification asks for one tap. With 90 days if unused, conversations you never opened, marked, typed a note into or used in Your day are deleted after 90 days.")
        }
        // New quiet hours: a pending "Quiet hours are over" moves to their new end
        .onChange(of: quietHours) { _, _ in alwaysOn.quietHoursChanged() }
        Section {
            TextField("Recording notice", text: $noticeDraft, axis: .vertical)
                .onSubmit(saveNotice)
                .onChange(of: noticeDraft) { _, _ in if noticeDraft.contains("\n") { saveNotice() } }
        } header: {
            Text("Recording notice")
        } footer: {
            Text("Copy recording notice on the Record screen puts this on the clipboard for the meeting chat (1 to 280 characters).")
        }
        if let error {
            Section { Text(error).foregroundStyle(Theme.recording) }
        }
        EmptyView()
            .sheet(isPresented: $showTodayNotice) { TodayNoticeSheet { Task { await acceptToday() } } }
            .sheet(isPresented: $showAlwaysOnNotice) { AlwaysOnNoticeSheet { turnOnAlwaysOn(accepted: true) } }
            .confirmationDialog(keepTitle, isPresented: Binding(get: { pendingKeep != nil }, set: { if !$0 { pendingKeep = nil } }),
                                titleVisibility: .visible) {
                Button("Delete \(keepCount)", role: .destructive) { applyKeep() }
                Button("Cancel", role: .cancel) { pendingKeep = nil }
            }
            .onAppear { noticeDraft = noticeText }
    }

    private var keepTitle: String {
        "Delete \(keepCount) Always on recording\(keepCount == 1 ? "" : "s") older than that? This deletes them everywhere, with everything made from them."
    }

    private func setToday(_ on: Bool, accepted: Bool) {
        do {
            try today.setEnabled(on, noticeAccepted: accepted)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// The notice's Continue: calendar access if never asked, notifications in context, then on.
    private func acceptToday() async {
        do {
            try await TodayStore.acceptNotice(today)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    private func turnOnAlwaysOn(accepted: Bool) {
        Task {
            do {
                try await alwaysOn.turnOn(noticeAccepted: accepted)
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
        }
    }

    private func quietBinding(start: Bool) -> Binding<Date> {
        Binding(get: {
            let span = (try? QuietHours.parse(quietHours)) ?? nil
            let minutes = start ? (span?.start ?? 21 * 60) : (span?.end ?? 7 * 60)
            return Calendar.current.date(bySettingHour: minutes / 60, minute: minutes % 60, second: 0, of: .now) ?? .now
        }, set: { date in
            let c = Calendar.current.dateComponents([.hour, .minute], from: date)
            let span = ((try? QuietHours.parse(quietHours)) ?? nil) ?? (21 * 60, 7 * 60)
            let m = (c.hour ?? 0) * 60 + (c.minute ?? 0)
            let (a, b) = start ? (m, span.end) : (span.start, m)
            guard a != b else { return }
            quietHours = String(format: "%02d:%02d-%02d:%02d", a / 60, a % 60, b / 60, b % 60)
        })
    }

    private func choose(keep value: String) {
        let all = (try? context.fetch(FetchDescriptor<Meeting>(predicate: #Predicate { $0.startedBy == "always_on" }))) ?? []
        let count = SpacePrune.alwaysOnKeepDue(meetings: all, now: .now, keep: value,
                                               usedInYourDay: SpacePrune.usedInYourDay(context: context)).count
        if count == 0 {
            keep = value
        } else {
            keepCount = count
            pendingKeep = value
        }
    }

    private func applyKeep() {
        guard let value = pendingKeep else { return }
        keep = value
        pendingKeep = nil
        SpacePrune.applyAlwaysOnKeep(context: context, session: session, alwaysOn: alwaysOn, redactions: redactions,
                                     screenCapture: screenCapture, keep: value)
    }

    private func saveNotice() {
        if let text = RecordingNoticeText.validated(noticeDraft) {
            noticeText = text
            noticeDraft = text
            error = nil
        } else {
            error = "The recording notice needs 1 to 280 characters."
        }
    }
}

/// The text Copy recording notice puts on the clipboard (E7).
enum RecordingNoticeText {
    static let key = "recordingNoticeText"
    static let defaultText = "This meeting is recorded and transcribed with noFriction."
    static let maxChars = 280

    static var current: String {
        validated(UserDefaults.standard.string(forKey: key) ?? "") ?? defaultText
    }

    /// Trimmed, 1 to 280 characters, no control characters
    static func validated(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...maxChars).contains(t.unicodeScalars.count),
              !t.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        return t
    }
}
