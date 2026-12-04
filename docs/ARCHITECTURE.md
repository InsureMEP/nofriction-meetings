# noFriction architecture

noFriction is two native-feeling clients with **no backend**: a Mac app
(Tauri 2: Rust + React/TypeScript) and an iPhone/iPad app (SwiftUI). Each
records, transcribes and stores meetings on the device. AI features call the
AI provider the user picked, directly from the device, with the user's own
key (or Apple's on-device model). Licensing is StoreKit 2, verified on the
device. There are no accounts, no noFriction servers, no analytics.

```
                 ┌──────────────────────── device ────────────────────────┐
 mic / system    │ capture ─► transcription (on-device) ─► local store    │
 audio, screens, │    │            Whisper (Mac)            SQLite (Mac)  │
 photos          │    │            Apple Speech (iOS)       SwiftData(iOS)│
                 │    ▼                                         │         │
 calendar ──────►│ meeting match + attendees ──────────────────►│         │
 (read-only)     │                                              ▼         │
                 │  UI: live view, meetings, people, search, edit/strike  │
                 │                    │ AI feature (Pro)                  │
                 │                    ▼                                   │
                 │  AI layer (Apple on-device or a user endpoint; consent)│
                 └────────────┬───────────────────────┬───────────────────┘
                              ▼                       ▼
                user-entered endpoint          Apple on-device
                (OpenAI-compatible URL)        (Foundation Models, no network)
```

Specs shared by both apps:
- [AI_PROVIDERS.md](AI_PROVIDERS.md): Apple on-device or one user-entered
  endpoint, URL policy, guardrails, endpoint-bound Keychain storage, consent,
  StoreKit licensing and Pro gating.
- [REDACTION.md](REDACTION.md): Delete and "Strike from the record".

Release and distribution:
- [APP_STORE_RELEASE.md](APP_STORE_RELEASE.md) (App Store plan),
  [MAC_APP_STORE_BUILD.md](MAC_APP_STORE_BUILD.md) (sandboxed `mas` flavor),
  [RELEASE_RUNBOOK.md](RELEASE_RUNBOOK.md) (Developer ID DMG),
  [LAUNCH_CHECKLIST.md](LAUNCH_CHECKLIST.md).

---

## Mac app (`src/`, `src-tauri/`)

### Flavors

One codebase, two builds. The UI asks the backend what it can do
(`get_build_capabilities`: `src-tauri/src/build_info.rs`, `src/lib/build.ts`).

| | Developer ID DMG | Mac App Store (`--features mas`) |
|---|---|---|
| Sandbox | no (hardened runtime) | App Sandbox |
| Screen video (ffmpeg) | retired 2026-11-24 (docs/STORAGE.md): no build records it; old video can be removed in Settings → Storage | no; screenshots only |
| Accessibility text capture | yes (optional) | no |
| Admin console | yes | hidden |
| StoreKit / Pro gating | none | AI gated behind noFriction Pro |

Details: [MAC_APP_STORE_BUILD.md](MAC_APP_STORE_BUILD.md).

### Backend modules (`src-tauri/src/`)

| Area | Modules |
|---|---|
| App wiring, commands | `lib.rs`, `commands/` (`mod.rs`, `ai.rs`, `capture.rs`, `capture_sources.rs`, `intel.rs`, `local_stt.rs`, `people.rs`, `prompt.rs`, `vault.rs`) |
| Storage | `database.rs` (SQLite via sqlx, FTS5 search), `settings.rs`, `paths.rs` (data folder + one-time migration), `storage_manager.rs` |
| Capture | `capture_engine.rs` (screenshots of chosen displays/windows, dedupe), `audio_mixer.rs` (mic + system audio), `core_audio.rs`, `privacy_filter.rs`, `dedupe_gate.rs`; DMG only: `video_recorder.rs`, `frame_extractor.rs`, `chunk_manager.rs`, `accessibility_*.rs` |
| Transcription | `transcription/`: `local_whisper.rs` (default, whisper.cpp model `large-v3-turbo` q5, downloaded once into `<app data>/models`) is the only provider (cloud transcription was removed 2026-10-03); `filter.rs` drops Whisper's invented filler on silence |
| Meetings | `meeting_end.rs` (auto-stop: call-app mic release, window, calendar, silence), `up_next.rs` (the one suggestion to record what is starting: calendar, the user's routine, a call app on the microphone; reminder and opt-in Record by itself), `calendar_client.rs`, `people.rs`, `attendee_intel.rs` |
| Notes and notebooks | `meeting_notes.rs` (notes from the whole recording, built on marks and typed notes; one run per recording with progress), `screen_reading.rs` (Read the screens: the one click that sends pictures to the user's image model, after a confirmation that shows each picture and names the destination; it sends the confirmed ids and nothing else) with `screen_prompts.rs` (the prompt library, one fixed prompt per kind of screen, and `never_sent`, the screens that are left out on the Mac), `meeting_notes/fill.rs` (Fill in the blanks: what the notes missed and their key ideas explained further, kept on the notes row), `markers.rs` (marks, and typed notes as kind `note`), `quick_note.rs` (⌃⌥⌘N: the note field over whatever app is in front; ⌃⌥⌘A: the same panel for a question to Ask, answered on a card; `quick_note/panel.rs` is its AppKit panel), `notebook_page.rs` (a notebook's items, marks and combined review; ticks as hashes) |
| AI | `ai/` (`providers.rs` Apple + custom endpoint choices, URL policy, log redaction; `client.rs` adapters + guardrails; `config.rs`; `commands.rs`), `ai_client.rs` (prompt-level helpers), `meeting_notes.rs`, `live_intel_agent.rs`, `meeting_intel.rs`, `catch_up_agent.rs`, `vlm_client.rs` (prepares the downscaled copy of a picture that Read the screens sends; its old analysis commands have no caller) and `vlm_scheduler.rs` (retired: the timer that sent queued screenshots is gone, `start()` does nothing, and the policy guard keeps it so), `vision_ocr.rs` (Apple Vision OCR, local), `prompt_manager.rs` |
| Editing | `redaction.rs` (+ `redaction/tests.rs`): Delete / Strike purge pipeline |
| Lessons | `lessons.rs` + `lessons/` (`schema.rs`, `bundle.rs` zip + hashed manifest, `parse.rs`, `explain.rs`, `grade.rs`, `mastery.rs`, `review.rs` SM-2-lite, `trainer.rs`, `generators.rs`, `exam.rs`, `purge.rs`, `seed.rs`, `commands.rs`, `tests.rs`): the interactive-education subsystem ([LESSONS.md](LESSONS.md)). Correctness/grading is authoritative Rust (shared with a future Swift layer); taking a lesson is fully offline, no AI/image call. Seed course authored by `examples/author_seed_lessons.rs` into `resources/seed/stoichiometry.lesson`. Generated-provenance sets join the `redaction.rs` purge; seed/imported are exempt. |
| Secrets | `secrets.rs`: Keychain; migrates and deletes old plaintext keys; removes leftovers of retired integrations |
| Store | `store.rs` + `swift/NoFrictionBridge/` (StoreKit 2 in `mas`, Apple Foundation Models in both), `entitlement.rs` |
| Export | `obsidian_vault.rs` + `bookmarks.rs` (security-scoped folder access) |
| Today and Always on | [AUTO_RECORDING.md](AUTO_RECORDING.md): `autorecord.rs` (+ `autorecord/tests.rs`; Today: the pure plan rules, `plan_due`, `make_plan`, `due_action`, and `live`, run first in the Up next loop, starting through `commands::start_recording_core`), `always_on.rs` (the pure `ConversationClock`, quiet hours, `live` microphone-only capture with one recording per conversation, `retention` for Keep Always on for), `recording_state.rs` (what records now: nothing, Always on, or a recording and who started it), `meeting_apps.rs` (the one meeting-app table: installed apps, link to app, meeting window), `day_notes.rs` (Your day, through `ai::client::complete`), `login_item.rs` (Open at login, `SMAppService`), `commands/today.rs` and `commands/always_on.rs`; `tray_builder.rs` adds Today ▸, Always on, Copy recording notice and the red recording icon (`icons/tray-recording.png`) |

Every LLM call goes through `ai::client::complete`, which applies the
guardrails and (in `mas`) `entitlement::require_pro()`.

### Frontend (`src/`)

`App.tsx` hosts `components/Shell.tsx`: `TopBar.tsx` (**Record** ·
**Recordings** · **Lessons** · **Chat**, ⌘1–4, Stop while recording, the
Settings gear), one banner slot (meeting-end and time-limit banners), and one
view: `views/RecordView.tsx` (idle: the promise and one Record button;
recording: the capture bar, live transcript and screens; no AI; idle also
shows `AlwaysOnCard.tsx` and `TodayCard.tsx`, with `lib/today.ts` and the pure
`lib/todayLogic.ts`),
`views/RecordingsView.tsx` (`MeetingHistory.tsx` with the one search field
backed by `search.rs`, and the open recording: title block, Rewind · Notes ·
Links · Review guide); a day's Always on conversations are one group, and `YourDay.tsx` shows Your day on each day and atop the Always on notebook's page), `views/LessonsView.tsx` (the Lessons library, course
player, interactive explainers in `components/lessons/`, mastery dashboard,
exam, certificate, and the Generate preview; preview-only logic in
`lib/lessonLogic.ts`, grading via the Rust `lessons_*` commands) and
`chat/RecordingsChat.tsx`. Settings (`features/settings/Settings.tsx` in
`SettingsWindow.tsx`): General (Open at login), Recording (with `TodaySettings.tsx`: Plan today from my calendar, Rules, Always on, Quiet hours, Keep Always on for, Recording notice), Transcription, AI, Sync, Subscription
(`mas` only), About. Sync with your iPhone: `src-tauri/src/sync/` and
`ios/NoFriction/Sync/` ([SYNC.md](SYNC.md)). Help (`HelpWindow.tsx`) renders `docs/USER_GUIDE.md`. Design
rationale: `docs/design/FADELL_AUDIT.md`. Consent and paywall:
`AiConsentModal.tsx`, `PaywallModal.tsx`, `withAiConsent()` in `lib/ai.ts`.
Editing UI: `components/redaction/Redaction.tsx`.

### Chat with your meetings

`chat_with_data` (`commands/intel.rs`) searches the local SQLite FTS index
(`search_knowledge_base`), puts the top results into the prompt, and asks the
active text provider. There is no vector database and nothing is uploaded
except that prompt.

### Data on disk

| Item | DMG | Mac App Store |
|---|---|---|
| Data folder | `~/Library/Application Support/com.nofriction.meetings/` | `~/Library/Containers/com.nofriction.meetings/Data/Library/Application Support/com.nofriction.meetings/` |
| Database | `nofriction_meetings.db` in the data folder | same |
| Logs | `logs/` in the data folder (no transcript text) | same |
| Whisper models | `models/` in the data folder | same |
| API keys | login Keychain, service `com.nofriction.meetings.ai` | data-protection Keychain |

---

## iPhone / iPad app (`ios/`)

SwiftUI, iOS/iPadOS 18+, generated with XcodeGen (`ios/project.yml`). File
map and test commands: [ios/README.md](../ios/README.md).

- **Capture**: `AudioCapture` writes an AAC file per meeting and keeps
  recording with the screen locked (background audio mode).
  `RecordingSession` handles start/stop/pause and the calendar match.
  `MeetingEndDetector` decides when the meeting is over.
- **Transcription** (on device only): `SpeechAnalyzer`/`SpeechTranscriber`
  on iOS 26+, on-device `SFSpeechRecognizer` on iOS 18–25. Word timings are
  stored for precise audio removal.
- **Screens**: iOS can't capture other apps, so meetings get photos (camera)
  or images imported from Photos.
- **Apple Watch** (`NoFrictionWatch/`, watchOS 10+, embedded in the iPhone
  app): records AAC on the watch and sends the file with WatchConnectivity;
  the iPhone (`Watch/`) imports it as a meeting and transcribes the file on
  the device, in resumable chunks. Spec: [WATCH_APP.md](WATCH_APP.md).
- **Store**: SwiftData (`Meeting`, `Segment`, `Snapshot`, `Person`,
  `Attendance`, `Redaction`).
- **AI**: `AI/` mirrors the Mac provider layer; `MeetingAI` has two features:
  notes (summary, decisions, action items) and a follow-up email draft.
- **StoreKit 2**: `Store/Store.swift`, `Views/PaywallView.swift`.

---

## Shared rules

- **No servers.** Network traffic is limited to: the AI endpoint the user
  entered (if any), the one-time Whisper model download (Mac, Hugging Face),
  StoreKit (Apple), and links the user opens (e.g. LinkedIn search).
- **Keys** live only in the Keychain and never reach the UI (only `last4`).
- **Consent** is asked before meeting content first goes to a public custom
  endpoint; it's tied to that endpoint.
- **Free vs Pro**: recording, transcription, calendar/people, photos and
  screens, search and export are free; AI features need noFriction Pro
  (App Store builds only).
- **Universal Purchase**: both apps use bundle id `com.nofriction.meetings`
  and the subscription group "noFriction Pro"
  (`com.nofriction.meetings.pro.monthly`, `.pro.yearly`).
