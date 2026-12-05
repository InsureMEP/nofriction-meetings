import AVFoundation
import SwiftData
import SwiftUI

struct MeetingDetailView: View {
    @Bindable var meeting: Meeting
    /// Open scrolled to the transcript line spoken at this moment (a Chat citation)
    var jumpTo: Date? = nil
    /// Open scrolled to this transcript line, highlighted briefly (a search result)
    var jumpToLine: PersistentIdentifier? = nil
    /// Open scrolled to Notes (the recording the user just stopped; an item on the notebook page)
    var scrollToNotes = false
    /// Opened from its notebook's page: the notebook isn't offered again
    var inNotebook = false
    /// Notes being made by themselves after Stop ("Making notes…")
    @Environment(AutoNotes.self) private var autoNotes
    @Environment(\.modelContext) private var context
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    /// The line a search opened, highlighted for a moment
    @State private var highlightedLine: PersistentIdentifier?
    @Environment(\.openURL) private var openURL
    @Environment(\.dismiss) private var dismiss
    @State private var viewing: Snapshot?
    @State private var confirmDelete = false
    /// Export… (docs/EXPORT.md)
    @State private var showExport = false
    @State private var player = AudioPlayback()
    @State private var aiWorking: String?
    @State private var aiError: String?
    /// Something to tell the user that isn't an error (Fill in the blanks found nothing to add)
    @State private var aiNotice: String?
    /// The recording that is running now: its own notes aren't filled in until it stops
    @Environment(RecordingSession.self) private var session
    @State private var email: String?
    @Environment(Store.self) private var store
    @Environment(AISettings.self) private var aiSettings
    /// The paywall, named for the action that opened it (item-based so it never shows a stale feature)
    @State private var paywallFor: ProFeature?
    @State private var showAISetup = false
    @State private var consentFor: AIProvider?
    @State private var pendingAI: AIAction?
    @Environment(RedactionCenter.self) private var redactions
    /// Screen capture: Delete Recording purges its app audio and leftovers (docs/SCREEN_CAPTURE_IOS.md)
    @Environment(ScreenCaptureCenter.self) private var screenCapture
    // Editing (docs/REDACTION.md)
    @State private var editingSegment: Segment?
    @State private var selectingLines = false
    @State private var selectedLines: Set<PersistentIdentifier> = []
    @State private var selectingPhotos = false
    @State private var selectedPhotos: Set<PersistentIdentifier> = []
    @State private var strikeRequest: StrikeRequest?
    // Review: markers and the review / study guide (docs/STUDY_TOOLS.md)
    @State private var studyProgress: MeetingAI.StudyProgress?
    @State private var studyFailures: [String] = []
    @State private var showStudy = false
    @State private var studyRunning = false
    @State private var jumpTarget: PersistentIdentifier?
    /// Topics (docs/TOPICS_AND_CHAT.md): why the last Find topics failed
    @State private var topicsError: String?

    enum AIAction { case notes, email, study, topics, fill }

    /// The paywall names the action that opened it.
    private func proFeature(_ action: AIAction) -> ProFeature {
        switch action {
        // Fill in the blanks is part of Notes: no Pro key of its own
        case .notes, .fill: .notes
        case .email: .followUp
        case .study: .reviewGuide
        case .topics: .topics
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    header
                    if meeting.audioFileName != nil {
                        playback
                    } else if let removed = meeting.audioRemovedAt {
                        // Settings → Storage removed the audio; everything else is here
                        Text(SpacePrune.removedCaption(removed))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("audio-removed")
                    }
                    // Notes open with what the user wrote, so they show even with no transcript
                    if !meeting.segments.isEmpty || !meeting.typedNotes.isEmpty {
                        // A marker at the section's top edge is what "open on Notes" scrolls to
                        notes.overlay(alignment: .top) { Color.clear.frame(height: 1).id(Self.notesAnchor).accessibilityHidden(true) }
                    }
                    if !meeting.segments.isEmpty {
                        StudySection(meeting: meeting, working: studyRunning ? aiWorking : nil, busy: aiWorking != nil,
                                     progress: studyProgress, failures: studyFailures,
                                     onMake: { requestAI(.study) }, onOpen: { showStudy = true })
                    }
                    // The three marks; typed notes are under Notes
                    if !meeting.marks.isEmpty { MarkersSection(meeting: meeting, onJump: jump) }
                    if !meeting.people.isEmpty { people }
                    if !meeting.snapshots.isEmpty || !meeting.screenStrikes.isEmpty { photos }
                    MeetingLinksSection(meeting: meeting)
                    transcript
                }
                .padding(20)
                .frame(maxWidth: 760, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: jumpTarget) { _, target in
                guard let target else { return }
                withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(target, anchor: .center) }
                jumpTarget = nil
            }
            .onAppear {
                // "90 days if unused" keeps an Always on conversation once it was opened (local only)
                if meeting.isAlwaysOn && meeting.openedAt == nil {
                    meeting.openedAt = .now
                    try? context.save()
                }
            }
            .task {
                // Opened from a citation or a search result: let the transcript lay out, then scroll to the moment
                if let line = jumpToLine, let segment = transcriptRows.first(where: { $0.persistentModelID == line }) {
                    try? await Task.sleep(for: .milliseconds(400))
                    jumpTarget = line
                    highlightedLine = line
                    AccessibilityNotification.Announcement(
                        "Showing the line at \(max(0, segment.start.timeIntervalSince(meeting.startedAt)).clock)").post()
                    try? await Task.sleep(for: .seconds(2))
                    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.6)) { highlightedLine = nil }
                    return
                }
                if scrollToNotes {
                    // After the push has settled (the bar changes the insets while it animates)
                    try? await Task.sleep(for: .milliseconds(700))
                    // A little down from the top, so the Notes title is clear of the bar that floats over the page
                    withAnimation(reduceMotion ? nil : .default) { proxy.scrollTo(Self.notesAnchor, anchor: UnitPoint(x: 0.5, y: 0.13)) }
                    return
                }
                guard let jumpTo else { return }
                try? await Task.sleep(for: .milliseconds(400))
                jump(jumpTo)
            }
        }
        .sheet(isPresented: $showStudy) { StudyGuideView(meeting: meeting, onJump: jump) }
        // The package's working copy goes when the sheet closes (docs/EXPORT.md)
        .sheet(isPresented: $showExport, onDismiss: { ExportPackage.clearWorkFolder() }) { ExportSheet(meeting: meeting) }
        .background(Theme.background)
        .safeAreaInset(edge: .bottom) { selectionBar }
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $editingSegment, onDismiss: { player.stop() }) { segment in
            WordEditorSheet(segment: segment, meeting: meeting)
        }
        .sheet(item: $strikeRequest) { request in
            NavigationStack {
                StrikeConfirmView(target: request.target, meeting: meeting) {
                    strikeRequest = nil
                    endSelection()
                }
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("Cancel") { strikeRequest = nil } }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Button("Export…", systemImage: "shippingbox") { showExport = true }
                        .accessibilityHint("A package with notes, highlights, the photos and screens you pick, and the transcript")
                    ShareLink(item: MeetingExport.markdown(meeting), subject: Text(meeting.title), preview: SharePreview(meeting.title)) {
                        Label("Share as Text", systemImage: "doc.plaintext")
                    }
                } label: {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("Share recording")
                .accessibilityIdentifier("share-menu")
            }
            ToolbarItem(placement: .secondaryAction) {
                Button("Delete Recording", systemImage: "trash", role: .destructive) { confirmDelete = true }
            }
        }
        .confirmationDialog("Delete this recording?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete", role: .destructive) { delete() }
        } message: {
            Text(meeting.screens.isEmpty ? "Its transcript, audio and photos are removed from this device."
                 : "Its transcript, audio, photos and screens are removed from this device.")
        }
        .fullScreenCover(item: $viewing) { snapshot in
            SnapshotViewer(snapshot: snapshot)
        }
        .onDisappear { player.stop() }
        .sheet(item: Binding(get: { email.map(DraftText.init) }, set: { email = $0?.text })) { draft in
            EmailDraftSheet(text: draft.text)
        }
        .sheet(item: $paywallFor, onDismiss: { resumePending(if: store.isPro) }) { feature in PaywallView(feature: feature) }
        .sheet(isPresented: $showAISetup, onDismiss: { resumePending(if: aiSettings.endpoint() != nil) }) { AISetupSheet() }
        .sheet(item: $consentFor, onDismiss: { resumePending(if: aiSettings.endpoint()?.consentGranted == true) }) { p in
            AIConsentSheet(provider: p) { aiSettings.grantConsent(p) }
        }
    }

    // MARK: Sections

    static let notesAnchor = "notes-section"

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            TextField("Title", text: $meeting.title, axis: .vertical)
                .font(.title.weight(.semibold))
                .onSubmit { try? context.save() }
            Text(whenLine).font(.subheadline).foregroundStyle(.secondary)
            RecordingKindNotebookField(meeting: meeting, opensNotebook: !inNotebook)
            if meeting.isFromWatch {
                Label("Recorded on Apple Watch", systemImage: "applewatch")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("watch-source")
            }
            if let location = meeting.location, !location.isEmpty {
                Label(location, systemImage: "mappin").font(.subheadline).foregroundStyle(.secondary)
            }
            if let link = meeting.meetingURL, let url = URL(string: link) {
                Button { openURL(url) } label: {
                    Label(url.host ?? "Join link", systemImage: "video")
                }
                .font(.subheadline)
            }
            if let notes = meeting.inviteNotes, !notes.isEmpty {
                DisclosureGroup("Invite notes") {
                    Text(notes).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .font(.subheadline)
                .tint(.secondary)
            }
        }
    }

    private var whenLine: String {
        var parts = [meeting.startedAt.formatted(.dateTime.weekday(.wide).month(.wide).day().hour().minute())]
        if let d = meeting.duration { parts.append(d.minutesLabel) }
        return parts.joined(separator: " · ")
    }

    private var playback: some View {
        HStack(spacing: 14) {
            Button {
                player.toggle(url: Storage.audio.appending(path: meeting.audioFileName ?? ""))
            } label: {
                Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
                    .background(Theme.card, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(player.isPlaying ? "Pause recording" : "Play recording")
            .accessibilityIdentifier("playback-button")
            VStack(alignment: .leading, spacing: 6) {
                ProgressView(value: player.progress).tint(Theme.accent)
                    .accessibilityLabel("Playback position")
                Text(player.isPlaying || player.progress > 0 ? "\(player.currentTime.clock) / \(player.duration.clock)" : "Recording")
                    .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    // MARK: AI notes (Pro)

    private var notes: some View {
        // The notes' own "What you wrote" section is shown in place of the plain list, never both
        let parsed = meeting.aiNotes.flatMap(WhatYouWrote.parse)
        let hasTranscript = !meeting.segments.isEmpty
        let auto = autoNotes.isWorking(meeting)
        return SectionBlock(title: "Notes") {
            VStack(alignment: .leading, spacing: 12) {
                if meeting.aiNotes != nil && meeting.aiNotesStale {
                    HStack(spacing: 8) {
                        Label("Made before an edit", systemImage: "exclamationmark.arrow.circlepath")
                            .font(.footnote)
                            .foregroundStyle(Theme.ai)
                        Spacer(minLength: 0)
                        Button("Make again") { requestAI(.notes) }
                            .accessibilityLabel("Make notes again")
                            .font(.footnote.weight(.semibold))
                            .tint(Theme.ai)
                            .disabled(aiWorking != nil || auto)
                    }
                    .accessibilityIdentifier("ai-notes-stale")
                }
                // What you wrote: the user's lines with their times, and what was
                // being said then once notes are made. Free, with or without AI notes
                if !meeting.typedNotes.isEmpty || !(parsed?.bullets.isEmpty ?? true) {
                    WhatYouWroteBlock(meeting: meeting, parsed: parsed, onJump: jump)
                    if meeting.aiNotes != nil || hasTranscript { Divider().overlay(Theme.hairline) }
                }
                if let md = meeting.aiNotes {
                    let rest = parsed?.rest ?? md
                    if !rest.isEmpty {
                        // One renderer for every type: headings and bullets, not raw ## / **
                        // The items the notes found carry the same tick as on the notebook's page
                        NotesMarkdownView(markdown: rest, meeting: meeting)
                            .font(.callout)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if let at = meeting.aiNotesAt {
                        Text("Notes · \(at.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2).foregroundStyle(.tertiary)
                    }
                }
                if auto && aiWorking == nil {
                    // Automatic notes after Stop (Settings → Make notes automatically)
                    HStack(spacing: 8) {
                        ProgressView()
                        Text("Making notes…").font(.footnote).foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("auto-notes-working")
                }
                if let aiWorking {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(aiWorking).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                if let aiError {
                    Label(aiError, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(.orange)
                }
                if let aiNotice, aiError == nil, aiWorking == nil {
                    // Not an error: neutral
                    Label(aiNotice, systemImage: "checkmark.circle")
                        .font(.footnote).foregroundStyle(.secondary)
                        .accessibilityIdentifier("ai-notice")
                }
                if hasTranscript {
                    // One row where it fits (iPad, or two buttons); on an iPhone a meeting's
                    // email goes under the two notes buttons; at the largest text sizes one each
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 10) { makeNotesButton; fillButton; emailButton }
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 10) { makeNotesButton; fillButton }
                            emailButton
                        }
                        VStack(alignment: .leading, spacing: 8) { makeNotesButton; fillButton; emailButton }
                    }
                    .buttonStyle(.bordered)
                    .tint(Theme.ai)
                    .disabled(aiWorking != nil || auto)
                    .font(.subheadline)
                    Divider().overlay(Theme.hairline)
                    TopicsEditor(meeting: meeting, busy: aiWorking != nil || auto, error: topicsError) { requestAI(.topics) }
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }

    private var makeNotesButton: some View {
        Button(meeting.aiNotes == nil ? "Make notes" : "Make again", systemImage: "sparkles") {
            requestAI(.notes)
        }
        .accessibilityHint(notesHint)
        .accessibilityIdentifier("ai-summarize")
    }

    /// Fill in the blanks: once there are notes to complete. Only this tap
    /// ever runs it. It reads **Fill again** when the notes already have
    /// either section (also when they arrived from the Mac that way).
    @ViewBuilder
    private var fillButton: some View {
        if let made = meeting.aiNotes, !made.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let again = FillInTheBlanks.has(made)
            Button(FillInTheBlanks.buttonTitle(notes: made), systemImage: "text.badge.plus") {
                requestAI(.fill)
            }
            .accessibilityLabel(again ? "Fill in the blanks again" : "Fill in the blanks")
            .accessibilityHint(again
                ? "Reads the recording again with your AI and replaces What you missed and More detail at the end of the notes"
                : "Reads the recording again with your AI and adds what the notes missed, and more detail on their key ideas")
            .accessibilityIdentifier("ai-fill")
        }
    }

    /// A follow-up email is about a meeting's attendees
    @ViewBuilder
    private var emailButton: some View {
        if meeting.kind == .meeting {
            Button("Follow-up email", systemImage: "envelope") {
                requestAI(.email)
            }
            .accessibilityHint("Drafts a follow-up email with your AI")
            .accessibilityIdentifier("ai-email")
        }
    }

    /// The notes style follows the type: meeting notes, lecture notes, personal notes.
    private var notesHint: String {
        switch meeting.kind {
        case .meeting: "Writes a summary, decisions and action items with your AI"
        case .class: "Writes lecture notes (concepts, definitions, announcements) with your AI"
        case .personal: "Writes a summary, key points and to-dos with your AI"
        }
    }

    /// Pro → provider configured → consent → run. Each missing step shows its
    /// sheet and resumes the action when the sheet closes.
    private func requestAI(_ action: AIAction) {
        pendingAI = nil
        // The recording that is still running: refused before anything is asked for
        // (it can be opened from People while it runs)
        if action == .fill || action == .notes, session.meeting?.id == meeting.id {
            aiNotice = nil
            aiError = action == .fill ? FillInTheBlanks.Failure.stillRecording.errorDescription : NotesStore.stillRecording
            return
        }
        guard store.isPro else {
            pendingAI = action
            paywallFor = proFeature(action)
            return
        }
        guard let endpoint = aiSettings.endpoint() else {
            pendingAI = action
            showAISetup = true
            return
        }
        if endpoint.needsConsent && !endpoint.consentGranted {
            pendingAI = action
            consentFor = endpoint.provider
            return
        }
        switch action {
        case .notes:
            runAI("Making notes with \(aiName(endpoint))…") {
                // The whole recording, in parts when it is long, built on what was marked and typed
                try await NotesStore.make(meeting, contextTokens: endpoint.contextTokens,
                                          complete: MeetingAI.liveComplete(endpoint), context: context) { label in
                    await MainActor.run { aiWorking = label }
                }
                // Same hook as the Mac: topics are named with the notes
                await findTopics(endpoint)
            }
        case .fill:
            // A second pass over the whole recording, beside the notes and the typed lines.
            // The store checks again that this recording isn't the one running
            runAI(FillInTheBlanks.working) {
                let filled = try await NotesStore.fill(meeting, contextTokens: endpoint.contextTokens,
                                                       complete: MeetingAI.liveComplete(endpoint), context: context,
                                                       recording: session.meeting?.id) { label in
                    await MainActor.run { aiWorking = label }
                }
                if filled.isEmpty { aiNotice = FillInTheBlanks.nothingToAdd }
                // The notes grew above the button, or didn't: VoiceOver says which
                AccessibilityNotification.Announcement(FillInTheBlanks.announcement(filled)).post()
            }
        case .topics:
            runAI("Finding topics with \(aiName(endpoint))…") { await findTopics(endpoint) }
        case .email:
            runAI("Drafting email with \(aiName(endpoint))…") {
                email = try await MeetingAI.followUpEmail(context: MeetingAI.context(meeting), endpoint: endpoint)
            }
        case .study:
            runStudy(endpoint)
        }
    }

    /// Who is working, in the words Settings uses: "Apple on-device", a
    /// preset's name ("Anthropic (Claude)") or the endpoint's host. Never
    /// "Your AI endpoint", the internal name of the one custom connection.
    private func aiName(_ endpoint: AIEndpoint) -> String {
        if endpoint.provider == .apple { return AIProvider.apple.name }
        let name = aiSettings.displayName(for: endpoint.provider)
        if name != endpoint.provider.name { return name }
        return aiSettings.baseURL(for: endpoint.provider)?.host() ?? "your AI"
    }

    /// Review (study) guide: every part, saved only if the transcript was not edited meanwhile.
    private func runStudy(_ endpoint: AIEndpoint) {
        let input = StudyInput(meeting: meeting)
        let fingerprint = input.fingerprint
        studyFailures = []
        studyProgress = nil
        studyRunning = true
        runAI("Making the \(meeting.kind.guideTitle.lowercased()) with \(aiName(endpoint))…") {
            defer { studyProgress = nil; studyRunning = false }
            do {
                let results = try await MeetingAI.studyGuide(input, contextTokens: endpoint.contextTokens,
                                                             complete: MeetingAI.liveComplete(endpoint)) { p in
                    await MainActor.run { studyProgress = p }
                }
                let ok = results.compactMap { kind, r in (try? r.get()).map { (kind, $0) } }
                studyFailures = results.compactMap { _, r in
                    if case .failure(let f) = r { return f.errorDescription } else { return nil }
                }
                try StudyStore.save(ok, fingerprint: fingerprint, meeting: meeting, context: context)
                if !ok.isEmpty { showStudy = true }
            } catch {
                // Shown in the Review section, not under the notes
                studyFailures = [error.localizedDescription]
            }
        }
    }

    /// Name the recording's topics (docs/TOPICS_AND_CHAT.md). User topics
    /// and removed ones are respected by `TopicStore.applyAI`. A failure is
    /// shown under the topics, never under the notes.
    private func findTopics(_ endpoint: AIEndpoint) async {
        topicsError = nil
        let input = StudyInput(meeting: meeting)
        do {
            let found = try await MeetingAI.findTopics(input, contextTokens: endpoint.contextTokens,
                                                       complete: MeetingAI.liveComplete(endpoint))
            try TopicStore.applyAI(found, to: meeting, context: context)
        } catch {
            topicsError = error.localizedDescription
        }
    }

    /// Scroll the transcript to the line being spoken at `time`.
    private func jump(_ time: Date) {
        let rows = transcriptRows
        jumpTarget = (rows.last { $0.start <= time } ?? rows.first)?.persistentModelID
    }

    /// Marks and typed notes by the transcript row they follow (the line being spoken then).
    private var markersByRow: [PersistentIdentifier: [MomentMarker]] {
        let rows = transcriptRows
        let markers = meeting.orderedMarkers.filter { !$0.isTypedNote || $0.note != nil }
        var out: [PersistentIdentifier: [MomentMarker]] = [:]
        for (row, hosted) in TranscriptPlacement.hosted(markers.map(\.at), rows: rows.map(\.start)) {
            out[rows[row].persistentModelID] = hosted.map { markers[$0] }
        }
        return out
    }

    /// Continue only if the step that interrupted is now satisfied (no loops on "Not now" / Close).
    private func resumePending(if satisfied: Bool) {
        guard let action = pendingAI else { return }
        pendingAI = nil
        if satisfied { requestAI(action) }
    }

    private func runAI(_ label: String, _ work: @escaping @MainActor () async throws -> Void) {
        aiWorking = label
        aiError = nil
        aiNotice = nil
        Task { @MainActor in
            defer { aiWorking = nil }
            do { try await work() } catch { aiError = error.localizedDescription }
        }
    }

    private var people: some View {
        SectionBlock(title: "People") {
            VStack(spacing: 0) {
                ForEach(meeting.people, id: \.person.email) { item in
                    PersonRow(person: item.person, role: item.role)
                    if item.person.email != meeting.people.last?.person.email { Divider().overlay(Theme.hairline) }
                }
            }
        }
    }

    private enum PhotoItem: Identifiable {
        case photo(Snapshot)
        case struck(Redaction)
        var id: String {
            switch self {
            case .photo(let s): "p-\(s.persistentModelID.hashValue)"
            case .struck(let r): "r-\(r.id.uuidString)"
            }
        }
        var time: Date {
            switch self {
            case .photo(let s): s.takenAt
            case .struck(let r): r.coveredFrom ?? r.createdAt
            }
        }
    }

    private var photoItems: [PhotoItem] {
        (meeting.orderedSnapshots.map(PhotoItem.photo) + meeting.screenStrikes.map(PhotoItem.struck))
            .sorted { $0.time < $1.time }
    }

    /// "Photos", "Screens" (screen capture) or both
    private var photosTitle: String {
        let screens = meeting.snapshots.filter(\.isScreen).count
        if screens == 0 { return "Photos" }
        return screens == meeting.snapshots.count ? "Screens" : "Photos and screens"
    }

    private var photos: some View {
        SectionBlock(title: photosTitle) {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 140), spacing: 10)], spacing: 10) {
                ForEach(photoItems) { item in
                    switch item {
                    case .photo(let snapshot):
                        let on = selectedPhotos.contains(snapshot.persistentModelID)
                        SnapshotThumb(snapshot: snapshot)
                            .overlay(alignment: .topTrailing) {
                                if selectingPhotos {
                                    Image(systemName: on ? "checkmark.circle.fill" : "circle")
                                        .accessibilityHidden(true)
                                        .font(.title3)
                                        .foregroundStyle(on ? Theme.accent : .white)
                                        .shadow(radius: 2)
                                        .padding(6)
                                }
                            }
                            .overlay {
                                if on { RoundedRectangle(cornerRadius: 10, style: .continuous).stroke(Theme.accent, lineWidth: 2) }
                            }
                            .contentShape(Rectangle())
                            .onTapGesture {
                                if selectingPhotos { togglePhoto(snapshot) } else { viewing = snapshot }
                            }
                            .onLongPressGesture(minimumDuration: 0.35) {
                                startSelection(photos: true)
                                selectedPhotos.insert(snapshot.persistentModelID)
                            }
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel("\(snapshot.isScreen ? "Screen" : "Photo"), \(snapshot.takenAt.formatted(date: .omitted, time: .shortened))")
                            .accessibilityHint(selectingPhotos ? "Selects or deselects this \(snapshot.isScreen ? "screen" : "photo")"
                                               : "Opens the \(snapshot.isScreen ? "screen" : "photo"). Touch and hold to select.")
                            .accessibilityAddTraits(.isButton)
                            .accessibilityAddTraits(on ? .isSelected : [])
                            .accessibilityAction(named: "Select") {
                                if !selectingPhotos { startSelection(photos: true) }
                                togglePhoto(snapshot)
                            }
                            .accessibilityIdentifier("photo-thumb")
                    case .struck(let r):
                        StrickenScreenCard(redaction: r)
                    }
                }
            }
        } accessory: {
            if !meeting.snapshots.isEmpty {
                Button(selectingPhotos ? "Done" : "Select") {
                    if selectingPhotos { endSelection() } else { startSelection(photos: true) }
                }
                .font(.subheadline)
                .accessibilityIdentifier("photos-select")
            }
        }
    }

    private var transcript: some View {
        SectionBlock(title: "Transcript") {
            if meeting.importPhase != nil {
                WatchImportStatus(meeting: meeting)
            }
            if meeting.screenAudioJSON != nil {
                // App audio from screen capture still being turned into text
                HStack(spacing: 8) {
                    ProgressView()
                    Text("Transcribing what was playing on this \(DeviceName.current)…")
                        .font(.footnote).foregroundStyle(.secondary)
                }
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("screen-audio-status")
            }
            if meeting.segments.isEmpty {
                if meeting.importPhase == nil && meeting.screenAudioJSON == nil {
                    Text("Nothing was transcribed.").foregroundStyle(.secondary)
                }
            } else {
                let inlineMarkers = markersByRow
                LazyVStack(alignment: .leading, spacing: 14) {
                    ForEach(transcriptRows) { segment in
                        let hasWords = RedactionText.tokens(segment.text).contains(where: \.isWord)
                        EditableTranscriptRow(segment: segment, meeting: meeting, selecting: selectingLines,
                                              selected: selectedLines.contains(segment.persistentModelID))
                            // The line a search opened: highlighted for a moment (drawn around the row, no layout shift)
                            .background {
                                if highlightedLine == segment.persistentModelID {
                                    RoundedRectangle(cornerRadius: 8)
                                        .fill(Theme.accent.opacity(0.18))
                                        .padding(-6)
                                }
                            }
                            .accessibilityIdentifier(jumpToLine == segment.persistentModelID ? "transcript-search-line" : "transcript-line")
                            .onTapGesture {
                                guard hasWords else { return }
                                if selectingLines { toggleLine(segment) } else { editingSegment = segment }
                            }
                            .accessibilityHint(!hasWords ? "" : selectingLines
                                ? "Selects or deselects this line"
                                : "Opens the line to delete or strike words from the record")
                            .accessibilityAction(named: "Edit words") {
                                if hasWords && !selectingLines { editingSegment = segment }
                            }
                            .contextMenu {
                                if hasWords && !selectingLines {
                                    Button("Edit words…", systemImage: "character.cursor.ibeam") { editingSegment = segment }
                                    Button("Delete line", systemImage: "trash", role: .destructive) {
                                        player.stop()
                                        redactions.delete(.lines([segment]), in: meeting, context: context)
                                    }
                                    Button("Strike from the record…", systemImage: "eye.slash") {
                                        strikeRequest = StrikeRequest(target: .lines([segment]))
                                    }
                                }
                            }
                            .id(segment.persistentModelID)
                        // Moments marked, and lines typed, while this line was spoken
                        ForEach(inlineMarkers[segment.persistentModelID] ?? []) { m in
                            if m.isTypedNote {
                                TypedNoteRow(text: m.note ?? "", time: m.at)
                            } else {
                                MarkerInlineRow(marker: m, meeting: meeting)
                            }
                        }
                    }
                }
            }
        } accessory: {
            if meeting.segments.contains(where: { RedactionText.tokens($0.text).contains(where: \.isWord) }) {
                Button(selectingLines ? "Done" : "Select") {
                    if selectingLines { endSelection() } else { startSelection(photos: false) }
                }
                .font(.subheadline)
                .accessibilityIdentifier("transcript-select")
            }
        }
    }

    /// Ordered lines; a struck run of lines (each just the same marker) shows once.
    private var transcriptRows: [Segment] {
        var out: [Segment] = []
        var last: UUID?
        for s in meeting.orderedSegments {
            let marker = RedactionText.onlyMarker(s.text)
            if let marker, marker == last { continue }
            last = marker
            out.append(s)
        }
        return out
    }

    // MARK: Selection (lines / photos)

    @ViewBuilder
    private var selectionBar: some View {
        if selectingLines || selectingPhotos {
            let count = selectingLines ? selectedLines.count : selectedPhotos.count
            EditActionBar(enabled: count > 0, cancel: { endSelection() }, onDelete: {
                guard let target = selectionTarget else { return }
                player.stop()
                redactions.delete(target, in: meeting, context: context)
                endSelection()
            }, onStrike: {
                guard let target = selectionTarget else { return }
                player.stop()
                strikeRequest = StrikeRequest(target: target)
            })
        }
    }

    private var selectionTarget: EditTarget? {
        if selectingLines {
            let segs = meeting.orderedSegments.filter { selectedLines.contains($0.persistentModelID) }
            return segs.isEmpty ? nil : .lines(segs)
        }
        let snaps = meeting.orderedSnapshots.filter { selectedPhotos.contains($0.persistentModelID) }
        return snaps.isEmpty ? nil : .screens(snaps)
    }

    private func startSelection(photos: Bool) {
        selectingPhotos = photos
        selectingLines = !photos
        selectedLines = []
        selectedPhotos = []
    }

    private func endSelection() {
        selectingLines = false
        selectingPhotos = false
        selectedLines = []
        selectedPhotos = []
    }

    private func toggleLine(_ s: Segment) {
        if selectedLines.contains(s.persistentModelID) { selectedLines.remove(s.persistentModelID) } else { selectedLines.insert(s.persistentModelID) }
    }

    private func togglePhoto(_ s: Snapshot) {
        if selectedPhotos.contains(s.persistentModelID) { selectedPhotos.remove(s.persistentModelID) } else { selectedPhotos.insert(s.persistentModelID) }
    }

    private func delete() {
        RecordingDeletion.delete(meeting, context: context, redactions: redactions, screenCapture: screenCapture)
        dismiss()
    }
}

/// An Apple Watch recording still being transcribed on this iPhone (or stopped, with Retry).
struct WatchImportStatus: View {
    let meeting: Meeting
    @Environment(WatchImporter.self) private var importer

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch meeting.importPhase {
            case .failed:
                Label(meeting.importError ?? "Transcription stopped.", systemImage: "exclamationmark.triangle")
                    .font(.footnote)
                    .foregroundStyle(.orange)
                Button("Retry transcription", systemImage: "arrow.clockwise") { importer.retry(meeting) }
                    .font(.subheadline)
                    .accessibilityIdentifier("watch-import-retry")
            default:
                HStack(spacing: 8) {
                    ProgressView()
                    Text(label).font(.footnote).foregroundStyle(.secondary)
                }
                if let fraction = meeting.importFraction, fraction > 0 {
                    ProgressView(value: fraction).tint(Theme.accent)
                        .accessibilityLabel("Transcription progress")
                }
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Theme.card, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("watch-import-status")
    }

    private var label: String {
        if meeting.importPhase == .transcribing {
            let percent = meeting.importFraction.map { " \(Int(($0 * 100).rounded()))%" } ?? ""
            return "Transcribing on this iPhone…" + percent
        }
        return "Waiting to transcribe on this iPhone…"
    }
}

struct SectionBlock<Content: View, Accessory: View>: View {
    let title: String
    @ViewBuilder var content: Content
    @ViewBuilder var accessory: Accessory

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
                accessory
            }
            content
        }
    }
}

extension SectionBlock where Accessory == EmptyView {
    init(title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
        self.accessory = EmptyView()
    }
}

/// A strike waiting for its confirmation sheet
struct StrikeRequest: Identifiable {
    let id = UUID()
    let target: EditTarget
}

// MARK: - Photos

private struct SnapshotThumb: View {
    let snapshot: Snapshot
    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color(Theme.card)
                .aspectRatio(4 / 3, contentMode: .fit)
                .overlay {
                    if let image = UIImage(contentsOfFile: snapshot.fileURL.path(percentEncoded: false)) {
                        Image(uiImage: image).resizable().scaledToFill()
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            HStack(spacing: 4) {
                if snapshot.isScreen {
                    Image(systemName: "rectangle.dashed.badge.record").accessibilityHidden(true)
                }
                Text(snapshot.takenAt.formatted(date: .omitted, time: .shortened))
            }
            .font(.caption2.monospacedDigit())
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(.black.opacity(0.55), in: Capsule())
            .padding(6)
        }
    }
}

private struct SnapshotViewer: View {
    let snapshot: Snapshot
    @Environment(\.dismiss) private var dismiss
    @State private var scale: CGFloat = 1

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            if let image = UIImage(contentsOfFile: snapshot.fileURL.path(percentEncoded: false)) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .scaleEffect(scale)
                    .gesture(MagnifyGesture().onChanged { scale = max(1, $0.magnification) }.onEnded { _ in withAnimation { scale = 1 } })
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                ShareLink(item: Image(uiImage: image), preview: SharePreview("Photo", image: Image(uiImage: image))) {
                    Image(systemName: "square.and.arrow.up").padding(12).background(.ultraThinMaterial, in: Circle())
                }
                .accessibilityLabel("Share photo")
                .padding(.top, 16).padding(.trailing, 70)
            }
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.headline).padding(12).background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Close")
            .padding(16)
        }
    }
}

// MARK: - Audio

@MainActor
@Observable
final class AudioPlayback {
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private(set) var isPlaying = false
    private(set) var progress: Double = 0
    private(set) var currentTime: TimeInterval = 0
    private(set) var duration: TimeInterval = 0

    func toggle(url: URL) {
        if isPlaying { player?.pause(); isPlaying = false; return }
        if player == nil {
            try? AVAudioSession.sharedInstance().setCategory(.playback)
            try? AVAudioSession.sharedInstance().setActive(true)
            player = try? AVAudioPlayer(contentsOf: url)
            duration = player?.duration ?? 0
        }
        player?.play()
        isPlaying = player?.isPlaying ?? false
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private func tick() {
        guard let player else { return }
        currentTime = player.currentTime
        progress = duration > 0 ? currentTime / duration : 0
        if !player.isPlaying { isPlaying = false; timer?.invalidate() }
    }

    func stop() {
        player?.stop(); player = nil; timer?.invalidate()
        isPlaying = false; progress = 0; currentTime = 0
    }
}

// MARK: - Export

enum MeetingExport {
    static func markdown(_ m: Meeting) -> String {
        var out = "# \(m.title)\n\n"
        out += m.startedAt.formatted(date: .complete, time: .shortened)
        if let d = m.duration { out += " · \(d.minutesLabel)" }
        out += " · \(m.kind.label)\n"
        if let notebook = m.courseName { out += "\(Notebook.label): \(notebook)\n" }
        if !m.people.isEmpty {
            out += "\n## People\n"
            for (p, role) in m.people {
                var line = "- \(p.displayName)"
                if let c = p.company { line += " (\(c))" }
                if role == "organizer" { line += " — organizer" }
                if let li = p.linkedinURL { line += " — \(li)" }
                out += line + "\n"
            }
        }
        if let notes = m.aiNotes {
            out += "\n\(notes)\n"
            if m.aiNotesStale { out += "\n_These notes were made before the transcript was edited._\n" }
        }
        out += "\n## Transcript\n\n"
        // Stricken spans render as [stricken from the record], struck screens
        // as [screen stricken from the record] (docs/REDACTION.md). What the
        // user typed sits where it was written, as "✍ Note: …"
        let entries = RedactionText.entries(m)
        let typed = m.typedNotes
        let hosted = TranscriptPlacement.hosted(typed.map(\.at), rows: entries.map(\.time))
        func note(_ k: MomentMarker) -> String {
            "**\(k.at.formatted(date: .omitted, time: .shortened))** \(MarkerKind.note.symbol) \(MarkerKind.note.label(for: m.kind)): \(k.note ?? "")\n\n"
        }
        if entries.isEmpty { for k in typed { out += note(k) } }
        for (i, e) in entries.enumerated() {
            out += "**\(e.time.formatted(date: .omitted, time: .shortened))** \(e.text)\n\n"
            for n in hosted[i] ?? [] { out += note(typed[n]) }
        }
        return out
    }
}


// MARK: - Email draft

private struct DraftText: Identifiable {
    let text: String
    var id: String { text }
}

private struct EmailDraftSheet: View {
    let text: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(text).textSelection(.enabled).padding(20)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .navigationTitle("Follow-up email")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                ToolbarItem(placement: .primaryAction) { ShareLink(item: text) }
            }
        }
    }
}
