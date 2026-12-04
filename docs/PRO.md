# noFriction Pro: what's free and what's Pro

Owner decision, 2026-10-10: "move sync to pro. move phone audio to pro. move
a few more features to pro and make pro worth it."

This is the one list. The paywalls, the store text, the site, the terms and
the user guide copy from it. Change this file first, then the copy (see
[Where it's said](#where-its-said)).

## The list

| | Free | noFriction Pro |
|---|---|---|
| Record | iPhone, iPad, Mac and Apple Watch, with types, notebooks, timed recording and automatic stop; **Today** (your day's meetings record by themselves), **Always on**, rules, quiet hours, **Open at login**, **Copy recording notice** | |
| Transcribe | On-device microphone transcription (Mac: also the call's audio) | **Transcribe what's playing** (iPhone): while you capture the screen, also transcribe the video or call you're watching |
| Screens | Mac screenshots, iPhone screen snapshots, photos | |
| Review | Marks, typed notes (**Type a note** while recording; **What you wrote**), Rewind, search, Links, calendar and people; **Up next** and a notebook's page (**Due / Action items / To-dos**, **Marked**, **Review everything**), which use no AI | **Notes** (Make notes / Make again, **Fill in the blanks**, **Read the screens** on the Mac), automatic notes, **Follow-up email**, **Topics**, **Review guides** (Study guide for a class) with flashcards, practice quiz and CSV/Markdown export; **Your day** (one page of notes for a day, made from its recordings) |
| Ask | | **Chat** with your recordings, with citations |
| Lessons | **Take** any lesson — the built-in Stoichiometry course, lessons you import and lessons you made — with interactive explainers, mastery, spaced-repetition review, the final exam and the printable certificate, fully offline | **Make lesson** (Mac): turn a Class recording into a lesson with your AI (docs/LESSONS.md §13) |
| Devices | One subscription covers iPhone, iPad and Mac; Live Activity and Control Center controls (iPhone), watch complication | **Sync with your Mac**: recordings, transcripts, notes, marks and screens move between iPhone and Mac directly on your Wi-Fi. No server; pair once with a QR code; **Today on both devices** (part of Sync: one plan, and **Record on** another device) |
| Your records | Edit, Delete and Strike from the record; share a recording as text; **Export…** a recording as a package (Markdown, web page, picked photos and screens, transcript; docs/EXPORT.md); export everything as JSON | **Export to Obsidian** (Mac): each recording saved as Markdown in your vault, by hand or automatically when it stops. The Export sheet's AI tools (highlights, captions, Pick with AI, Fill with AI) are AI features |

The AI that finishes typed notes (what was being said under each line) is
part of **Notes**, so it is Pro like the rest of them; typing, keeping and
reading your own lines is free. A notebook's page is free to read; what
fills it (notes, guides) is made by Pro features.

Never Pro: recording, microphone transcription, search, Delete and Strike,
sharing, Export… and JSON export (data portability), and starting, stopping
and transcribing through Today and Always on (docs/AUTO_RECORDING.md §10.2). **Export… is free and
never expires** (owner decision 2026-10-22): it never checks a subscription, a
trial or a lapsed Pro, so everything you recorded, including notes and guides
made while you had Pro, can always be exported. The Mac's system audio (the
other people on a call) is part of recording a meeting on the Mac and stays
free; **Transcribe what's playing** is the new iPhone capability.

Price and terms don't change: `com.nofriction.meetings.pro.monthly` ($0.99 a
month) and `.pro.yearly` ($5.99 a year), each with a 1-week free trial, USA
only, Family Sharing off.

## Extra picks (at most two, 2026-10-10)

None. Every existing feature that isn't on the owner's Free list was checked;
each one is either something a free user relies on every day or too small to
sell Pro:

| Considered | Why it stays free |
|---|---|
| Automatic stop ("Stop when it's over") | A safety net that runs on every recording; without it a forgotten recording runs for hours. |
| Mac system audio (the other side of a call) | Half of every Mac meeting recording. The iPhone's "what's playing" is new; this is the baseline. |
| Choosing which screens or windows the Mac captures; adding photos | Part of screen capture, which the owner kept free. |
| Editing transcript text | The same act as Delete and Strike; it's how people fix names every day. |
| Apple Watch recording, discreet mode | Recording stays free on every device. The watch has no StoreKit path, and the policy guard keeps network APIs out of the watch. |
| A person's LinkedIn link, references in Links | Part of calendar and people, and Links, which stay free. |
| The larger Mac speech model | Would make free microphone transcription worse. |

Pro grows from new features (Sync, Transcribe what's playing) and the ones
that turn recordings into something more (notes, review, chat, export to a
notes vault), not from taking away what free users have.

## How it's enforced

| | Mac | iPhone and iPad |
|---|---|---|
| AI (notes, follow-up email, topics, review guides, chat, automatic notes, Make lesson) | `entitlement::require_pro()` in `ai::client::complete`, the single AI gate | `store.isPro` before every AI action (`MeetingDetailView.requestAI`, `ChatView.ask`); automatic notes run only when `AutoNotesRule` finds the setting on, Pro, AI set up and consent already given |
| Sync | `entitlement::require_pro_feature(ProFeature::Sync)` | `store.isPro` |
| Transcribe what's playing | (iPhone only) | `store.isPro` through `ScreenAudioPolicy`: the app tells the broadcast extension to write app audio only for Pro with the switch on, and the import deletes app audio otherwise ([SCREEN_CAPTURE_IOS.md](SCREEN_CAPTURE_IOS.md)) |
| Export to Obsidian | `require_pro_feature(ProFeature::Obsidian)` in every vault-writing command, turning on auto-export, and the auto-export on Stop | (Mac only) |
| Your day | `ai::client::complete` (the AI gate), paywall `your_day` through `withAiConsent(…, "your_day")` | `store.isPro` before `DayNoteMaker.make` |
| Record on another device (Today) | the Sync gate | the Sync gate |

Both Mac gates enforce Pro only in the Mac App Store build (`--features mas`).
The Developer ID (DMG) build is the owner's build and never gates.

A non-AI gate fails with `PRO_REQUIRED:<key>: <Label> is part of noFriction
Pro.` The frontend reads the key (`src/lib/pro.ts → proFeatureFromError`) and
opens the paywall titled for that feature: wrap the call in
`withPro(() => invoke(...), "sync")` (`src/lib/build.ts`), or open it directly
with `requestPaywall("sync")`. The AI gate's plain `PRO_REQUIRED:` means
"ai"; `withAiConsent(fn, "chat")` passes the feature for the title.

On iOS, `PaywallView(feature: .sync)` does the same (`ProFeature.swift`).

### Feature keys

| Key | Mac | iOS | Paywall title |
|---|---|---|---|
| `ai` | AI gate default | `.ai` | AI features are part of noFriction Pro |
| `notes` | `withAiConsent(…, "notes")` | `.notes` | Notes are part of noFriction Pro |
| `follow_up` | `"follow_up"` | `.followUp` | Follow-up email is part of noFriction Pro |
| `review_guide` | `"review_guide"` | `.reviewGuide` | Review guides are part of noFriction Pro |
| `chat` | `"chat"` | `.chat` | Chat is part of noFriction Pro |
| `topics` | `"topics"` | `.topics` | Topics are part of noFriction Pro |
| `sync` | `ProFeature::Sync` / `"sync"` | `.sync` | Sync is part of noFriction Pro |
| `transcribe_playing` | | `.transcribePlaying` | Transcribe what's playing is part of noFriction Pro |
| `obsidian` | `ProFeature::Obsidian` / `"obsidian"` | `.obsidian` | Export to Obsidian is part of noFriction Pro |
| `lessons` | `withAiConsent(…, "lessons")` (Make lesson; AI gate) | `.lessons` (no iPhone Lessons yet) | Making lessons is part of noFriction Pro |
| `your_day` | `withAiConsent(…, "your_day")` (Your day; AI gate) | `.yourDay` | Your day is part of noFriction Pro |

Tests keep these in step: `entitlement::tests`, `commands::vault::tests`,
`src/lib/pro.test.ts`, `ios/NoFrictionTests/ProFeatureTests.swift` (which
reads `src/lib/pro.ts`).

## Where it's said

Update these when the list changes:

- Paywalls: `src/lib/pro.ts` (Mac), `ios/NoFriction/Store/ProFeature.swift`
  and `ios/NoFriction/Views/PaywallView.swift` (iOS)
- `docs/USER_GUIDE.md` §Subscription
- `docs/APP_STORE_LISTING.md`: both descriptions' "Free and Pro" paragraphs,
  What's New, subscription names and descriptions, review notes
- `site/index.html` #pricing and the FAQ, `site/terms/` (what Pro unlocks),
  `site/guides/` (the Free and Pro callout)
- `CLAUDE.md` (the subscription bullet points here)
