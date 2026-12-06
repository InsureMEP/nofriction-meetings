# Today and Always on: scheduled automatic recording and always-on audio

Status: approved spec (owner: "do it, build all of it", 2026-12-03). Branch
`feat/auto-recording`, cut from `main` at `64eec1d`. Platforms: Mac
(Developer ID DMG and `--features mas`), iPhone and iPad, Apple Watch.

The owner, 2026-12-03:

> Add scheduling and automatic recording to the app. when i turn on the
> app, check my calendar 1 time per day and see if there are meetings to
> autorecord. [...] enable me to decide what meetings I want to autorecord
> that day. I also want to have them autorecord obviously. I also want to
> be able to decide whether or not to do screen shots and capture or
> window capture. figure out what sharing apps i have and try to auto
> capture. but def enable auto capture for audio. add this to watch and
> everywhere. I want always on audio as an option from the watch and for
> it to run in the background. same with my desktop app. Always on audio
> capture it all, transcribe it all in real time. keep my notes and then
> we work with them.

## 1. Summary

Two features, one model shared by every device:

- **Today.** Once a day, the first time noFriction runs or comes to the
  front, it reads the day's calendar and makes **Today**: the day's
  meetings, each with **Record** on or off, **Record on** (Mac, iPhone,
  Apple Watch), **Screens** (None, Whole screen, Meeting window) and its
  type and notebook. Meetings like ones recorded before, meetings with a
  call link, and meetings matched by a standing rule come pre-ticked; the
  owner changes what he wants. Ticked meetings record by themselves when
  they start, with audio always, and stop when they're over.
- **Always on.** The microphone stays on in the background (Mac, iPhone,
  iPad, Apple Watch), everything said is transcribed as it is said (on the
  watch: by the iPhone, a few minutes behind), and it is saved as ordinary
  Personal recordings in an **Always on** notebook, one per conversation.
  A scheduled meeting takes the microphone over and Always on resumes
  after it. At the end of the day **Your day** (Pro) turns the day into
  notes.

Everything is on the device. No server, no network transcription, no
change to what Delete and Strike remove. Recording and microphone
transcription stay free.

## 2. Decisions (owner, 2026-12-03)

Casey answered the CEO review's questions on 2026-12-03 ("do it, build all
of it. A for sure and B now if it's good. don't just B me. B is now").
The full briefs he answered are in
`~/.gstack/projects/Cpotenzone-nofriction-meetings/ceo-plans/2026-12-03-auto-recording-questions.md`.

| # | Question | Decision |
|---|---|---|
| D1 | Approach | **B.** A shared Today plan, per-meeting capture choices and Always on, on Mac, iPhone/iPad and Watch |
| D2 | Review mode | **B.** Full expansion |
| D3 | Recording consent and notice | **A.** A one-time notice before turning on Today's automatic recording and another before Always on; every automatic start says "Tell people you're recording."; a visible indicator for the whole recording on every device. The owner stays the one who decides |
| D4 | "Once a day when I turn on the app" | **A.** The plan is made the first time the app runs or comes to the front on a new local day; if it is already running, at the first wake or user activity after 4:00 AM. The Mac gets **Open at login** (off by default) so turning on the Mac turns on the app |
| D5 | Picking the day's meetings | **A.** Pre-ticked suggestions (recorded before, call link, rules); they record unless unticked |
| D6 | Which device records | **A.** Each meeting has **Record on**. Without sync: the Mac's list records on the Mac; the iPhone's list picks iPhone or Apple Watch. E2 (sync) is added on top |
| D7 | Screens | **A.** Per meeting: None / Whole screen / Meeting window. Default **Meeting window** when the event has a call link, else **None**. **Screenshots only, no screen video** |
| D8 | Mac Always on | **A.** Microphone only, live Whisper, split into Personal recordings after 10 minutes with nobody talking (and at midnight); a recording takes over and Always on resumes after; keeps going with the screen locked; stops when the Mac sleeps and resumes on wake; pauses on battery below 20% |
| D9 | Watch Always on | **A.** Rolling 5-minute parts sent while recording; the iPhone transcribes each as it arrives. **A hardware spike comes first** (§13.1) |
| D10 | iPhone/iPad Always on, retention | **A.** Included. Always on audio is kept 7 days, then only the transcript. Transcripts are kept **forever** by default, with a **Keep Always on for** setting. **Amended 2026-12-04 (Casey, Fadell audit: 1b):** the default of Keep Always on for is **90 days if unused**: Always on conversations older than 90 days that were never opened, marked, typed into or used in Your day are deleted; touched ones are kept. "Opened" (and used in a Your day) syncs with the recording, so a conversation touched on one device is kept on the other. Existing installs that never chose a value get the new default. The explicit choices are unchanged (§5.5) |
| D11 | Free and Pro | **A.** Today and Always on are free; AI over them is Pro |
| D12 | How it fits what exists | **A.** Today replaces the calendar part of **Record by itself**; automatic stop always runs for recordings Today started, with a hard stop at the event's end + 30 minutes; no time limit; type and notebook from the last recording with that title or series; Always on yields to any recording; marks, typed notes, sync and Delete/Strike unchanged |
| E1 | Standing rules | **Add** |
| E2 | Today syncs Mac ↔ iPhone (Pro) | **Add** |
| E3 | **Your day**, end-of-day notes (Pro) | **Add**. **Amended 2026-12-04 (Casey, Fadell audit: 2b):** **Make Your day** shows only on days with 2 or more recordings or any Always on conversation; the iPhone Always on card shows Your day only once today has a conversation. A Your day already made always shows (§5.7) |
| E4 | iPhone Live Activity + Control Center controls | **Add** |
| E5 | Watch complication | **Add** |
| E6 | Quiet hours | **Add** |
| E7 | **Copy recording notice** | **Add** |

Nothing was deferred. Casey's "build all of it" approves this spec as long
as it matches the table above. Choices this spec makes inside his answers
(engineering and copy, not scope) are listed in §16 so he can overrule any
of them.

### Amendments after the Fadell audit (2026-12-04)

The audit is in `docs/design/FADELL_AUDIT_AUTO_RECORDING.md`. Casey
answered its two questions "1b, 2b" (D10 and E3 above). Every other fix
keeps D1–D12 and E1–E7.

- **A-1** The idle Record screen's headline says "Always on is listening"
  (or why it's paused) on the Mac and the iPhone (§6.7, §7.5).
- **A-2** With Today off, the Mac and iPhone Record screens offer "Record
  your meetings by themselves? **Plan today**" with **Not now** (only
  with Calendar access; dismissed per device). The Mac setup wizard's
  Calendar line mentions it.
- **A-3** Green is gone from Today and Always on: switches are yellow,
  the listening dot is red, the meter and the Always on tag are neutral.
- **A-4** The iPhone Today notice says when it records by itself and when
  it asks for a tap (§5.6).
- **A-5** iPhone: a tap start posts no second notification; the quiet
  hours reminder and an overnight plan merge into one (§5.5, §7.3).
- **A-6** Record by itself is labeled **Record usual notebooks and calls
  by itself** (§5.3, §6.4).
- **A-7** Keep Always on for defaults to **90 days if unused** (D10
  amended 1b, §5.5).
- **A-8** Make Your day only on days with 2+ recordings or any Always on
  conversation (E3 amended 2b, §5.7).
- **A-9** The watch's Today page says where and whether each meeting
  records, and why one was missed (§8.5).
- **A-10** A Today row has a chevron and scrolls into view when opened;
  the rule links are one **Always record…** menu.
- **A-11** Mac **Pause** is **Pause for 1 hour** and resumes by itself
  (§6.7).
- **A-12** Open at login moved to Recording → Starting and is offered,
  unchecked, in the Today and Always on notices (§5.1).
- **A-13** Automatic start notifications have a **Copy recording notice**
  action on the Mac and the iPhone (§5.6).
- **A-14** The iPhone's Always on card says whether the watch is
  listening (§7.5).
- **A-15** Mac Record screen order: Today, then Always on.
- **A-16** Always on off is one row with a switch on the Mac and the
  iPhone.
- **A-17** The Always on Live Activity shows the conversation's timer and
  has **Mark** (§7.6).
- **A-18** The inline complication reads "Always on: On/Off"; the tap is a
  device check (§8.6, `docs/LAUNCH_CHECKLIST.md`).
- **A-19** Same words on both platforms ("Listening", "You picked it",
  "Missed: …", "Recorded", "Nothing on your calendar today").
- **A-20** The Mac Today summary reads "4 meetings · 1 recording now · 1
  to go".
- **A-21** Mac Settings hides Rules while Today is off and Quiet hours
  while Always on is off; Keep Always on for always shows. "No meeting
  apps found on this Mac" has no doubled period.
- **A-22** Saving a rule shows **Undo** for 5 seconds.
- **A-23** The iPhone's **All** button shows the count.
- **Fixed (review):** on iPhone, deleting an Always on conversation right
  after a 5-minute part rotation also removes the new part's audio, so the
  next conversation doesn't carry the deleted audio.

## 3. What exists and is reused

All the branches named for coordination are merged into `main`:
`feat/ios-streaming` (streamed Chat answers, not transcription),
`feat/storage-ios` and `feat/storage` (Storage, Remove audio, Keep screens
for), `feat/v2-quiet-notes` and `feat/v2-ios` (Up next, Record by itself,
the routine, typed notes, automatic notes), `feat/ask-anywhere`,
`fix/mac-post-launch`. `feature/lessons-stoichiometry` was superseded by
`feat/lessons` (merged). No open branch has calendar, watch, streaming
transcription or storage work in progress. This feature depends only on
`main` at `64eec1d` or later.

| Need | Existing code | Reuse |
|---|---|---|
| Calendar on the Mac | `calendar_client.rs` (`fetch_events_between`, `current_candidates`, `extract_meeting_url`, participants with `is_self`) | Read the day; add the external identifier and your own response (§6.2) |
| "Something is starting" loop | `up_next.rs` (`live::start_monitor`, every 5 s; `START_EVENT`; `confirm_started`; notifications) | The Today monitor runs inside this loop, so one loop decides every start |
| Start and stop on the Mac | `commands::start_recording`, `stop_recording_core`, `stop_recording_from_backend` | Extract `start_recording_core` (§6.5); every stop still ends in `stop_recording_core` → `end_meeting` |
| Automatic stop | `meeting_end.rs` (call app let go, window gone, calendar end + 2 min, silence; 30 s countdown) | Forced on for Today recordings; add a hard-stop reason |
| Screens on the Mac | `capture_engine.rs` (`CaptureTarget::{Display, Window}`, `list_capture_sources`, `screen_access_granted`), `commands/capture_sources.rs`, `privacy_filter.rs` | Per-recording target override; Meeting window resolver |
| Call apps and meeting windows | `meeting_end::CALL_APPS`, `call_app_name`, `meeting_window_label` | One table for detection, mic, window and link (§6.6) |
| Live transcription | Mac `transcription/local_whisper.rs` + `filter.rs`; iOS `AppleSpeechAnalyzerEngine`, `AppleOnDeviceRecognizerEngine`, `TranscriptFilter` | Unchanged engines; Always on routes segments to the current conversation |
| Type, notebook, length | `recording_kind.rs`, `notebooks.rs`, `timed_recording.rs`; iOS `RecordingPlan.swift` | Plan items carry type and notebook; Today recordings have no limit |
| iPhone recording | `RecordingSession`, `AudioCapture` (background audio), `MeetingEndDetector`, `CalendarService`, `Routine`, `RoutineReminders`, `StartRecordingIntent` | Today and Always on start through `RecordingSession.start` |
| Watch | `WatchRecorder`, `RecorderStateMachine`, `WatchRecordingStore`, `WatchConnection`, `ios/Shared/WatchTransfer.swift`; iPhone `PhoneWatchLink`, `WatchInbox`, `WatchImporter`, `FileTranscription` | Always on parts use the same staging, ack and delete-after-ack path |
| Storage | Mac `space.rs`; iOS `Space/` (Remove audio, `audioRemovedAt`, Keep audio for) | Always on audio retention on iPhone |
| Sync | `src-tauri/src/sync/`, `ios/NoFriction/Sync/` (unknown item kinds are skipped by older versions) | New `plan` and `rule` items (E2) |
| Pro | `docs/PRO.md`, `src/lib/pro.ts`, `ProFeature.swift`, `ai::client::complete`, `entitlement::require_pro_feature` | `your_day` feature key (E3); Sync gate (E2) |
| Automatic notes | Mac and iOS "Make notes automatically" rules (`AutoNotesRule`) | Notes for each conversation; Your day |
| Purge | `docs/REDACTION.md` checklist | Your day joins it (§10) |

Not reused: `ambient_capture.rs` and `CaptureEngine::start_ambient` (an
old screen-only loop with no audio, still registered as
`start_ambient_capture` and called by nothing in the UI). Always on is a
different thing (audio, no screens) and does not build on it. It is left
alone (no unrequested refactor).

## 4. Vocabulary (additions to DESIGN.md)

| Concept | Say | Never |
|---|---|---|
| The day's list | **Today** | Schedule, Agenda, Autopilot |
| Turning it on | Settings → Recording → Starting → **Plan today from my calendar** | Auto-record, Smart record |
| A meeting's switch | **Record** | Auto, Arm |
| Which device | **Record on**: **This Mac** · **iPhone** · **Apple Watch** | Device target |
| Screens choice | **Screens**: **None** · **Whole screen** · **Meeting window** | Capture mode, Screen recording |
| Why it is ticked | "Recorded before", "Has a call link", "Your rule", "You picked it" | |
| Always-on audio | **Always on** (setting, card, notebook name) | Ambient, Passive, Listening mode |
| A rule | **Always record** / **Never record** + "this series", "meetings with <name>", "meetings with a call link" | Policy, Filter |
| End-of-day notes | **Your day** | Daily digest, Recap |
| Quiet hours | **Quiet hours** | Do not disturb |
| The notice | **Copy recording notice** | |

The Pro suffix rules (`showProMark` / `proSuffix`) apply to Your day and to
choosing another device's **Record on** (sync).

## 5. Behavior

### 5.1 Today: making the plan once a day (D4)

- **Off until turned on.** Settings → Recording → Starting gets **Plan
  today from my calendar** (off by default) on the Mac and the iPhone/iPad.
  Turning it on shows the Today notice (§5.6) and, if Calendar access was
  never asked, the system prompt (this is the user's own act; nothing else
  in this feature ever asks for a permission). Turning it on makes today's
  plan at once.
- **When the plan is made.** For local date D, the plan is made the first
  time one of these happens on D, and only once:
  1. the app launches;
  2. the app comes to the front (Mac: window shown or focused; iOS:
     `scenePhase == .active`);
  3. (Mac, app already running) the first 5-second tick at or after 04:00
     on D where the Mac has woken from sleep or the user is active
     (`PowerManager::get_idle_seconds() < 60`);
  4. (iOS) a background app refresh task `com.nofriction.meetings.today`
     scheduled for 04:00 runs (best effort: iOS decides; if it doesn't
     run, rule 2 makes the plan when the app is opened).
  The last plan day is stored (`autorecord_last_plan_day` on the Mac,
  `UserDefaults` `todayLastPlanDay` on iOS). The pure rule
  `plan_due(last_plan_day, now_local, trigger)` is unit-tested on both
  platforms with the same fixtures.
- **Open at login (Mac).** Settings → Recording → Starting has **Open at
  login** (off by default; amended 2026-12-04: there is no General page).
  While it isn't on, the Today and Always on notices offer an unchecked
  **Also open noFriction when I log in**, applied on **Continue**. It uses `SMAppService.mainApp` (macOS 13+, works in the
  sandboxed App Store build and the DMG). Its state is read from
  `SMAppService.mainApp.status`, never stored separately. If the system
  says the user must approve it in System Settings → Login Items
  (`requiresApproval`), the switch says so with a button that opens that
  pane (`SMAppService.openSystemSettingsLoginItems()`).
- **What the plan reads.** Every timed (not all-day) event that starts or
  is still on between the local day's 00:00 and 24:00, from the calendars
  EventKit returns, at most 40 (by start time; the list says "+N more in
  your calendar"). Re-opening the Today list reads the calendar again and
  merges (§5.2), so an event added at noon appears when the owner looks;
  there is no other periodic re-read (D4 A, not C). The existing Up next
  loop still reads "on now or within 15 minutes" every 5 seconds, so an
  event added after the plan still shows as an Up next card.
- **Telling the owner.** When the plan is made with the window away (Mac)
  or in the background (iOS), a notification: "Today: 4 meetings, 3 will
  record" / "Click to change." (iOS: "Tap to change."). With the window in
  front, the Today card shows instead. With zero meetings nothing is
  posted.

### 5.2 Today: the list and what is pre-ticked (D5, E1)

Each event becomes a **plan item**. Its **Record** switch starts as:

1. **Off** if a **Never record** rule matches, or you declined the event
   (`EKParticipantStatus.declined` on your own participant). Why: "Your
   rule" / "You declined".
2. **On** if an **Always record** rule matches. Why: "Your rule".
3. **On** if a recording in the last 90 days has this event's calendar id
   (same series) or the same title (trimmed, ignoring case). Why:
   "Recorded before".
4. **On** if the event has a call link (`meeting_url`). Why: "Has a call
   link".
5. **Off** otherwise (a focus block, a reminder with only you on it).

A rule or an earlier answer never overrides what the owner set by hand
today: an item the owner changed (`user_set = 1`) keeps its values when the
list is merged again. Merging matches items by `event_key` (§6.2): new
events are added with the rules above, a moved event keeps its item with
the new times, an event that left the day (deleted, moved to another day,
declined later) becomes **Canceled** unless it already recorded.

Per item, also:

- **Type** and **Notebook**: from the most recent recording of the same
  series or title; else Meeting and none. Editable in the item.
- **Screens** (Mac items): **Meeting window** if it has a call link, else
  **None** (D7 A). iPhone items: **None** or **Ask me** (§7.4). Watch
  items: audio only, no choice shown.
- **Record on** (§5.4).

**Standing rules (E1).** From an item's menu: **Always record this
series**, **Never record this series**, **Always record meetings with
<name>** (each other attendee with an email), **Always record meetings
with a call link**. Settings → Recording → **Rules** lists them with
delete. A rule carries **Record on** and **Screens** for what it ticks. At
most 200 rules. Precedence: Never beats Always; a series rule beats a
person rule beats the call-link rule.

**The list** (Mac: Record screen card **Today**, the tray's **Today ▸**
submenu with one checkable item per meeting, and Settings → Recording →
Today; iPhone/iPad: the Record tab card and Settings; Watch: the **Today**
page, §8.5) shows each meeting's time, title, the Why line, the Record
switch, and (expanded) Record on, Screens, Type, Notebook and the rule
actions. States shown: Planned, Recording now, Recorded (opens it),
Missed (with the reason), Canceled, Recorded on iPhone / on Apple Watch /
on your Mac (synced items, E2).

### 5.3 Today: recording by itself (D12)

- **Start.** A planned item with Record on for this device starts **1
  minute before** its start time, or at once if the app learns of it while
  it is on and more than 5 minutes are left. It records audio always: the
  microphone, and on the Mac also the computer's audio (as every Mac
  meeting recording does). It has no time limit.
- **Notification** at every start: "Recording <title>" / "Tell people
  you're recording. Click to open noFriction." (the existing
  `up_next::started_notice`), with a **Copy recording notice** action
  (§5.6). On iPhone a start from tapping the Today notification posts no
  second notification: the Record screen says "Tell people you're
  recording." instead. If the start fails, "Couldn't record
  <title>" / the reason (§11), and the item becomes **Missed**.
- **Stop.** Automatic stop (`meeting_end.rs`, iOS `MeetingEndDetector`)
  always runs for Today recordings, whatever **Stop when it's over** says:
  the call app let go, the meeting window gone, the event's end + 2 min
  with nobody talking, or silence. At the event's end + 30 minutes the
  30-second countdown is shown whatever is happening (**Keep recording**
  ends the hard stop for that recording). Every stop goes through the
  user's Stop path (`stop_recording_core` → `end_meeting` on the Mac).
- **Back to back.** When the next item is due and a Today recording is
  running whose event ends within 2 minutes (or already ended), that one
  stops and the next starts. **Double-booked**: a Today recording whose
  event is still on keeps going; the overlapping item becomes Missed
  ("<other title> was recording") and the notification says so.
- **The owner's own recording wins.** A recording the owner started is
  never stopped by Today; a due item becomes Missed ("You were
  recording"). Always on is not such a recording: it yields (§5.5).
- **Stopped early or deleted.** An item that recorded is never recorded
  again that day, even if its recording is deleted.
- **Record by itself (D12 A).** The existing switch, labeled **Record
  usual notebooks and calls by itself** since 2026-12-04 (the setting key
  `auto_start_recording` is unchanged), keeps starting the
  **routine** and **call app** suggestions. Calendar events no longer start
  by themselves through it; they start only through Today. With Today off,
  a calendar Up next card still offers **Record <title>** as today.

### 5.4 Which device records (D6, E2)

- **Without sync** (free, or not paired): the Mac's Today records on this
  Mac only; Record on is not shown. The iPhone's Today offers **iPhone**
  (default) or **Apple Watch** (shown only when a watch with the app is
  paired). The iPad offers iPad only. A meeting ticked on both the Mac and
  the iPhone records twice; the iPhone marks items with a call link
  "Usually recorded on your Mac" when the iPhone has ever synced with a Mac.
- **With sync (E2, Pro, paired)**: one plan per day for both devices
  (§9). Record on offers **This Mac**, **iPhone**, **Apple Watch** on both
  devices. The default for a new item is **This Mac** when it has a call
  link and **iPhone** otherwise. Only the device named records it.

### 5.5 Always on (D8, D9, D10)

- **Turning it on.** Mac: Settings → Recording → **Always on**, the tray's
  **Always on** item, or the card on the idle Record screen. iPhone/iPad:
  the Record tab's **Always on** button, Settings, the Control Center
  control (E4). Watch: the **Always on** row in the Record flow and the
  complication (E5). The first time on each device, the Always on notice
  (§5.6). It stays on across launches (Mac and iPhone resume it at
  launch, with a notification "Always on is listening"; the watch cannot,
  §15) until turned off.
- **Where it listens.** One device per owner choice: Mac, iPhone, or Apple
  Watch (the iPhone's Always on has **Listen on: iPhone · Apple Watch**).
  The Mac's Always on and the iPhone's are independent (a desk and a
  pocket); both on at once can record the same conversation twice (said
  in the notice).
- **What it keeps.** Microphone only (no screens, no computer audio).
  Everything said is transcribed as it is said (Mac: Whisper; iPhone:
  Apple speech; watch: the iPhone transcribes each 5-minute part as it
  arrives, §8). Each conversation is saved as an ordinary recording:
  type Personal, notebook **Always on**, title "Always on — Dec 3, 9:14
  AM" (untitled, so a calendar event it overlaps names it, as for any
  recording), `started_by = 'always_on'`.
- **Conversations** (pure `ConversationClock`, the same rules on every
  device): a conversation starts at the first line that passes the
  transcript filter; it ends 10 minutes after the last such line, at local
  midnight, after 3 hours (a new one starts with the next line), or when
  Always on pauses, yields or stops. Nothing is stored while nobody
  speaks: no row, no line, and on iPhone and watch no audio (§7.5).
- **Notes and work with them.** Conversations are ordinary recordings:
  search (free), typed notes (**Type a note** goes into the current
  conversation, starting one if none is open), marks, Chat, Notes and
  automatic notes (Pro, with the usual settings and consent), export,
  Delete and Strike. **Your day** (E3) turns the day into notes.
- **Yielding.** When any recording starts (Today, Up next, the owner's
  Record), Always on ends its conversation and gives the microphone up;
  it resumes when that recording stops. A call app taking the microphone
  while Always on runs shows the Up next call card (Mac) as today.
- **Pauses.** Mac: the Mac sleeps (resumes on wake), battery below 20%
  and not charging (resumes at 25% or on power), quiet hours (resumes at
  their end), free disk below 500 MB (resumes above 1 GB). iPhone and
  watch: see §7.5 and §8: iOS and watchOS don't let the app start the
  microphone again from the background, so there a pause is a stop with a
  notification and one tap to start again (§15).
- **Retention (D10, amended 1b).** Settings → Recording → **Keep Always
  on for**: **90 days if unused** (default, listed first), Forever, 1
  year, 90 days, 30 days, 7 days. The default applies whenever the setting
  was never written, so existing installs get it; a saved Forever stays
  Forever. **90 days if unused** deletes Always on recordings older than
  90 days that were never opened, marked (a typed note is a mark) or used
  in a Your day. "Opened" (Mac `meetings.opened_at`, iPhone
  `Meeting.openedAt`) is set when the conversation is first opened or
  used in a Your day, and syncs with the recording (`opened`, earliest
  wins, never cleared), so a conversation touched on one device is kept by
  the other device's sweep too; marks sync as marks. The
  explicit choices delete every Always on recording older than that (a Delete, with the
  full purge; with sync, the other device deletes them too, and the
  confirmation says so). It runs when chosen (after a confirmation with the
  count), 90 seconds after launch and once a day, never while recording.
  iPhone/iPad also: **Always on audio is kept 7 days**, then only the
  transcript (Storage's Remove audio, `audioRemovedAt`). Meetings keep the
  owner's normal Storage settings.
- **Quiet hours (E6).** Settings → Recording → **Quiet hours**: off by
  default; when on, a start and end time (default 9:00 PM to 7:00 AM).
  Always on doesn't listen then. Mac: pauses and resumes by itself.
  iPhone and watch: stops at the start, and at the end posts "Quiet hours
  are over" / "Tap to turn Always on back on." On iPhone, when a Today
  plan is made in the background while that reminder is pending, the two
  become one notification at the end of quiet hours: the plan's title
  ("Today: 4 meetings, 3 will record") with "Tap to turn Always on back
  on.", and no separate plan notification. Today recordings are not
  affected by quiet hours.
- **Indicator (D3).** Mac: the menu bar icon is the recording icon (red
  dot) while anything records, Always on included, plus macOS's own
  microphone indicator. iPhone: the Live Activity (E4) and iOS's
  microphone indicator. Watch: the recording screen and watchOS's
  microphone indicator.

### 5.6 Notices and the recording notice (D3, E7)

- **Today notice**, once per device, before Plan today from my calendar
  is turned on. Mac: "noFriction will start recording the meetings you
  pick, by itself, when they start. In California and some other places
  everyone in a conversation has to agree to be recorded. Tell people
  you're recording; noFriction reminds you every time it starts." iPhone
  and iPad (amended 2026-12-04, A-4): "noFriction records the meetings you
  pick by itself while the app is open or Always on is listening, and
  otherwise asks for one tap when they start. In California and some
  other places everyone in a conversation has to agree to be recorded.
  Tell people you're recording; noFriction reminds you every time it
  starts." Buttons **Continue** / **Not now** (never "Allow", 5.1.1).
- **Always on notice**, once per device, before Always on starts: "Always
  on keeps the microphone on and writes down everything it hears,
  including people who aren't in a meeting with you. Turn it off where
  recording isn't allowed, and tell people nearby." Buttons **Continue** /
  **Not now**.
- The backend refuses to turn either on until its notice was accepted on
  that device (§12), so no path (tray, control, intent, sync) bypasses it.
- The existing first-recording notices (`RecordingNotice.text`, the
  one-time Class notice) still show where they do today.
- **Copy recording notice (E7).** One click puts the notice text on the
  clipboard for the meeting chat. Default text: "This meeting is recorded
  and transcribed with noFriction." Editable in Settings → Recording (1 to
  280 characters). Mac: a button in the capture bar while recording, and
  the tray item **Copy recording notice**, and a **Copy recording notice**
  action on every automatic start notification (Today and Record by
  itself, both flavors, through the Swift bridge's
  `UNUserNotificationCenter` category `NF_RECORDING_STARTED`; when the app
  isn't bundled, the plain notification is posted). iPhone/iPad: a button
  on the Record screen while recording, and a **Copy recording notice**
  action on the Today start notification (starts the recording and
  copies) and on the "Recording <title>" notification (copies and opens
  the Record tab). No clipboard from a Live Activity. Watch: none (no
  clipboard).

### 5.7 Your day (E3, Pro)

- **What.** One page of notes for a day: what was decided, to-dos,
  follow-ups, people, and a short line per conversation and meeting, each
  linking to its recording. Made from the day's recordings (Always on
  conversations and every other recording of that day).
- **Where (amended 2026-12-04, 2b).** At the top of the **Always on**
  notebook's page, one entry per day (newest first), and on a day's group
  in Recordings when that day has 2 or more recordings or any Always on
  conversation, or already has a Your day. On iPhone the Always on card
  shows Your day only once today has an Always on conversation (or
  today's Your day exists). Button
  **Make Your day** (Pro; paywall `your_day`), **Make again** when one
  exists.
- **Automatically**, when **Make notes automatically** is on, Pro is
  active, AI is set up and consent was already given (the existing
  automatic-notes rules): made for day D when the plan for D+1 is made, or
  at the start of quiet hours on D, whichever is first. Never with screens:
  text only.
- **How (bounded).** Each recording of the day gets its notes first (the
  existing notes pipeline, same prompt per type, skipped when it has
  notes made after its last edit). Your day is then made from those notes
  and the typed notes, at most 40 recordings (the 40 longest) and at most
  1,500 characters of notes each, in one `ai::client::complete` call
  (Mac) / one request through the iOS AI client.
- **Kept**: Mac `day_notes` + `day_note_sources`; iOS `DayNote`. Not
  synced (each device makes its own, like chats and guides). Purged with
  its recordings (§10).

### 5.8 By platform

| | Mac, Developer ID (DMG) | Mac, App Store (`--features mas`) | iPhone | iPad | Apple Watch |
|---|---|---|---|---|---|
| Plan made once a day | Launch, front, 4 AM wake/activity | Same | Launch, foreground, 4 AM refresh task | Same as iPhone | Shows the iPhone's plan |
| Open at login | `SMAppService` | `SMAppService` (allowed in the sandbox) | n/a | n/a | n/a |
| Today records by itself | Yes, window closed or not | Yes | In the foreground or under Always on; else one tap (§7.3, §15) | Same as iPhone | Under the watch's Always on; else one tap (§8.4) |
| Audio | Mic + computer audio | Mic + computer audio | Mic | Mic | Mic |
| Screens | None / Whole screen / Meeting window (screenshots) | Same (no Accessibility, no ffmpeg needed) | None / Ask me (broadcast sheet, a tap) | Same as iPhone | None |
| Meeting apps detected | Launch Services lookup | Same, in the sandbox | n/a (iOS can't see other apps) | n/a | n/a |
| Always on | Mic, live Whisper, resumes by itself | Same | Mic, live Apple speech; a pause is a stop + one tap | Same as iPhone | Parts to the iPhone; a pause is a stop + one tap |
| Record on | This Mac (others with sync) | Same; other devices need Pro (Sync gate) | iPhone / Apple Watch (Mac with sync) | iPad (Mac with sync) | n/a |
| Live Activity, controls | n/a | n/a | Yes (E4) | Live Activity on the Lock Screen; controls in Control Center | Complication (E5) |
| Your day | Pro, AI gate never enforced (owner's build) | Pro through `ai::client::complete` | Pro (`store.isPro`) | Same as iPhone | n/a |
| Indicator | Red menu bar icon | Same | Live Activity + system mic dot | Same | Recording screen + system mic indicator |

## 6. Mac design (both flavors)

Stack (locked): Rust in `src-tauri/` (tokio, sqlx SQLite, `objc 0.2` for
EventKit, ServiceManagement and NSWorkspace calls, as `calendar_client.rs`
does), React + TypeScript in `src/`. No new crates. Everything below
builds in the default (Developer ID) flavor and in `--features mas`; no
part uses ffmpeg, Accessibility, osascript or a shell.

### 6.1 Architecture

```
                       ┌──────────────── up_next::live monitor (every 5 s, one loop) ───────────────┐
EventKit ──fetch day──▶│ autorecord::live::tick                                                     │
 (calendar_client)     │   plan_due? ──▶ make_plan ──▶ autorecord_plan_items (SQLite)               │
                       │   due_action(items, now, active) ──▶ Start(item) / Stop / Switch / Miss     │
                       │ always_on::live::tick                                                      │
                       │   ConversationClock(last_real_speech, now) ──▶ finish / pause / resume      │
                       │ up_next compute (routine, call app; calendar only as a suggestion)         │
                       └───────────────┬────────────────────────────────────────────────────────────┘
                                       │ start_recording_core(app, StartPlan{started_by, plan_item_id, screens})
                                       ▼
 tray / Record view / Today card ──▶ commands::start_recording ──▶ start_recording_core ──▶ capture_engine
                                                                    │  (yields Always on first)   audio_mixer (mic + system)
                                                                    │                             screens: targets override
                                                                    ▼                             (meeting window resolver)
                                       local_whisper ──segments──▶ MeetingResolver ──▶ transcripts (meeting_id)
                                                                    ▲ fixed id (recording) or
                                                                    │ always_on::conversation_for(t) (lazy row)
 meeting_end (forced on for Today; HardStop reason) ──▶ stop_recording_core ──▶ finish_meeting ──▶ end_meeting,
                                                                                 auto notes, Obsidian export
 sync (E2): plan / rule items ◀──────▶ iPhone          redaction: day_notes purge     space: Keep Always on for
```

New modules: `src-tauri/src/autorecord.rs` (pure plan logic + `pub mod
live`), `src-tauri/src/always_on.rs` (pure `ConversationClock` + `pub mod
live`), `src-tauri/src/meeting_apps.rs` (the one app table, installed-app
lookup, link → app, window choice), `src-tauri/src/day_notes.rs` (Your
day), `src-tauri/src/login_item.rs` (Open at login), `src-tauri/src/commands/today.rs`
(Tauri commands). Frontend: `src/components/TodayCard.tsx` + `.css`,
`src/components/AlwaysOnCard.tsx`, `src/lib/today.ts` +
`src/lib/todayLogic.ts` (+ tests), `src/features/settings/TodaySettings.tsx`,
`src/components/YourDay.tsx`.

The pure logic of `autorecord.rs` and `always_on.rs` has a Swift twin in
`ios/NoFriction/Today/TodayPlan.swift` and
`ios/NoFriction/Today/ConversationClock.swift`. Rust tests write golden
fixtures to `ios/NoFrictionTests/TodayFixtures/*.json` (the SyncFixtures
pattern); `TodayFixtureTests.swift` replays them, so the two can't drift.

### 6.2 Data model (one migration, one connection)

Added in `autorecord::ensure_schema`, called from `run_migrations` on its
single acquired connection (CLAUDE.md lesson), additive only:

```sql
CREATE TABLE IF NOT EXISTS autorecord_plan_items (
  id TEXT PRIMARY KEY,                 -- uuid
  sync_id TEXT NOT NULL UNIQUE,        -- uuid, stable across devices (E2)
  day TEXT NOT NULL,                   -- local 'YYYY-MM-DD' of the plan
  event_key TEXT NOT NULL,             -- cross-device key, below
  event_id TEXT,                       -- this Mac's EKEvent eventIdentifier
  title TEXT NOT NULL,                 -- trimmed, at most 200 chars
  start_at TEXT NOT NULL, end_at TEXT NOT NULL,   -- RFC 3339 UTC
  meeting_url TEXT,
  record INTEGER NOT NULL,             -- 0/1
  record_on TEXT NOT NULL,             -- 'mac' | 'iphone' | 'watch'
  screens TEXT NOT NULL,               -- 'none' | 'whole' | 'window' | 'ask'
  why TEXT NOT NULL,                   -- 'rule' | 'declined' | 'recorded_before' | 'call_link' | 'picked' | 'none'
  user_set INTEGER NOT NULL DEFAULT 0,
  recording_kind TEXT, notebook TEXT,
  state TEXT NOT NULL,                 -- 'planned' | 'recording' | 'recorded' | 'missed' | 'canceled'
  reason TEXT,                         -- for 'missed': 'busy_user' | 'overlap' | 'asleep' | 'mic' | 'model' | 'start_failed'
  meeting_id TEXT REFERENCES meetings(id) ON DELETE SET NULL,
  modified_at TEXT NOT NULL,
  UNIQUE(day, event_key)
);
CREATE INDEX IF NOT EXISTS idx_plan_items_day ON autorecord_plan_items(day, start_at);

CREATE TABLE IF NOT EXISTS autorecord_rules (
  id TEXT PRIMARY KEY, sync_id TEXT NOT NULL UNIQUE,
  kind TEXT NOT NULL,                  -- 'series' | 'person' | 'call_link'
  value TEXT NOT NULL,                 -- series external id | lowercased email | ''
  label TEXT NOT NULL,                 -- what the list shows: the title or the person's name
  action TEXT NOT NULL,                -- 'always' | 'never'
  record_on TEXT NOT NULL, screens TEXT NOT NULL,
  created_at TEXT NOT NULL, modified_at TEXT NOT NULL,
  UNIQUE(kind, value)
);

CREATE TABLE IF NOT EXISTS day_notes (
  id TEXT PRIMARY KEY, day TEXT NOT NULL UNIQUE, markdown TEXT NOT NULL,
  model_used TEXT, created_at TEXT NOT NULL, removed_note TEXT   -- 'edited' after a purge removed the previous one
);
CREATE TABLE IF NOT EXISTS day_note_sources (
  day_note_id TEXT NOT NULL REFERENCES day_notes(id) ON DELETE CASCADE,
  meeting_id TEXT NOT NULL,            -- no FK: the purge deletes the note explicitly first
  PRIMARY KEY(day_note_id, meeting_id)
);
CREATE INDEX IF NOT EXISTS idx_day_note_sources_meeting ON day_note_sources(meeting_id);
```

`meetings` gains two nullable columns through `database::ensure_columns`:
`started_by TEXT` (NULL = the owner; `'today'`, `'up_next'`,
`'always_on'`) and `plan_item_id TEXT`. Existing rows stay NULL. The sync
`recording` item gains an optional `startedBy`: both decoders already
ignore JSON keys they don't know, the Rust field is
`#[serde(default, skip_serializing_if = "Option::is_none")]`, and a test
feeds a recording with `startedBy` to a copy of the previous parser.

**event_key.** `"x:" + calendarItemExternalIdentifier + "@" + start minute
UTC` when EventKit has an external identifier (the same id on the Mac and
the iPhone for iCloud, Exchange, Google and CalDAV calendars), else `"l:" +
eventIdentifier + "@" + start minute`. `calendar_client.rs` gains
`external_id: Option<String>` (`calendarItemExternalIdentifier`) and
`self_status: Option<i64>` (the `participantStatus` of the participant
with `isCurrentUser`) on `CalendarEventNative`; iOS `CalendarService`
gains the same two fields. A moved occurrence is matched by
`(external_id or event_id)` within the day before `event_key` is
recomputed, so moving a meeting keeps its item.

Settings keys (all in `settings`): `autorecord_enabled` ("false"),
`autorecord_notice_accepted`, `autorecord_last_plan_day`,
`always_on_enabled`, `always_on_notice_accepted`, `always_on_keep`
("unused_90" | "forever" | "365" | "90" | "30" | "7"; absent means
"unused_90"), `quiet_hours` ("off" or
"HH:MM-HH:MM"), `recording_notice_text`, `today_screens_default_link`
("window"), `today_screens_default_other` ("none").

### 6.3 Making and merging the plan

`autorecord::make_plan(events, past, rules, existing, now, paired) ->
Vec<PlanItem>` is pure: the §5.2 rules, the merge, `why`, the defaults for
Record on and Screens. `past` is `(calendar_event_id, title, started_at,
recording_kind, class_name)` for recordings of the last 90 days (one
query, indexed by `started_at`; titles compared in Rust, lowercased).
`live::plan_now(state)` runs it single-flight (a `tokio::sync::Mutex`
held across read → compute → write, so a launch and a window focus at the
same moment make one plan), reading the day with
`fetch_events_between(day_start, day_end)` on `spawn_blocking`, then
writes the items in one transaction (`INSERT ... ON CONFLICT(day,
event_key) DO UPDATE` only for rows with `user_set = 0` and `state =
'planned'`), then sets `autorecord_last_plan_day`, then emits
`today_changed` and posts the §5.1 notification.

Commands (`commands/today.rs`, registered in `lib.rs`, cases added to
`marketing/film/mac-harness/mock/backend.ts`):

| Command | Does |
|---|---|
| `today_get()` | Today's items, sorted by start |
| `today_refresh()` | `plan_now` again (the list was opened) |
| `today_set_item(id, patch)` | Record, Record on, Screens, Type, Notebook; sets `user_set` |
| `today_set_enabled(enabled, notice_accepted)` | The setting (§12) |
| `today_rules_list()`, `today_rule_add(rule)`, `today_rule_delete(id)` | E1 |
| `meeting_apps_installed()` | §6.6 list for Settings |
| `always_on_set(enabled, notice_accepted)`, `always_on_status()`, `always_on_pause()`, `always_on_resume()` | §6.7 |
| `login_item_status()`, `login_item_set(enabled)` | §6.9 |
| `recording_notice_get()`, `recording_notice_set(text)`, `recording_notice_copy()` | E7. The capture bar copies with `navigator.clipboard.writeText` (as the Links panel does); the tray item calls `recording_notice_copy`, which writes `NSPasteboard.generalPasteboard` through `objc` (the counterpart of `ai/connect.rs::clipboard_text`) |
| `your_day_get(day)`, `your_day_make(day)` | E3 |
| `quiet_hours_set(value)`, `always_on_keep_set(value)` | E6, retention |

### 6.4 The monitor: who starts what

`up_next::live::start_monitor` already loops every 5 seconds. Each tick
now runs, in order:

1. `autorecord::live::tick(&state)`: plan if `plan_due`; then
   `due_action(items, now, active)` (pure) with `active` from
   `recording_state::active()` (new, below). Results:
   - `Start(item)`: compare-and-set `UPDATE autorecord_plan_items SET
     state='recording' WHERE id=? AND state='planned'`; if one row
     changed, call `start_recording_core(app, plan_for(item))`. The CAS
     is the only guard against a double start (two ticks, a tray click);
     the DB owns it because the UI, the tray and the monitor can all
     start.
   - `Switch(from, to)`: back to back: `stop_recording_from_backend`, then
     `Start(to)`.
   - `Miss(item, reason)`: set `missed` + reason, notify.
   - `HardStop(meeting)`: `meeting_end::request_end(meeting_id,
     EndReason::PastEventEnd)` (new: shows the existing countdown).
2. `always_on::live::tick(&state)` (§6.7).
3. The existing Up next `compute` and call sampling, with one change: a
   `calendar` suggestion is never auto-started by Record by itself
   (D12 A); a calendar event that has a ticked plan item for this device
   is not suggested at all (Today owns it). In Settings the Record by
   itself switch reads **Record usual notebooks and calls by itself**
   ("Records instead of asking, and tells you it did. Calendar meetings
   are recorded by Today. Tell people you're recording.").

`up_next`'s `is_recording(state)` (used by `compute` and by the call
tracker's `recording` input) is replaced by `recording_state::active()`,
so Always on neither hides Up next nor blocks the call card.

`recording_state::active() -> Active` (new, `src-tauri/src/recording_state.rs`):
`None`, `AlwaysOn { conversation: Option<String> }`, or `Recording {
meeting_id, started_by, plan_item_id }`. Up next and Today treat
`AlwaysOn` as "nothing recording" for starting; the capture bar and the
tray icon treat it as recording.

When the monitor can't start (no `AppState`, the database not open), the
tick is skipped and retried 5 s later; an item stays `planned` until its
event ends minus 5 minutes, then becomes `missed` (`asleep` if the last
tick was more than 60 s earlier, else `start_failed`).

### 6.5 Starting from the backend

`commands::start_recording` becomes a thin wrapper over
`start_recording_core(app: &AppHandle, plan: Option<StartPlan>) ->
Result<String, StartError>`. `StartPlan` gains optional `started_by`,
`plan_item_id`, `screens` and `event_id` fields (serde defaults, so the
existing frontend calls are unchanged). The core:

1. If `recording_state::active()` is `Recording`, returns
   `StartError::Busy` (one recording at a time; the backend owns this
   invariant because every start path reaches it).
2. If it is `AlwaysOn`, calls `always_on::live::yield_now()` (finishes the
   conversation, stops the microphone-only capture) and records that
   Always on must resume.
3. Everything `start_recording` does today (type, length, notebook,
   calendar match, capture engine, transcription, meeting_end monitor,
   `prevent_sleep` on the DMG build). For `started_by = 'today'`:
   `timed_recording` gets **No limit**; `meeting_end` is started with
   `force = true`; the calendar match uses the item's `event_id`;
   screens per §6.6; on the DMG build `accessibility_capture` gets the
   meeting id (what `useRecording` does from the UI today).
4. Emits `recording-started {meetingId, startedBy, planItemId}`.
   `useRecording` listens and adopts the recording, so a window that was
   closed or asleep shows the capture bar when it comes back.

`stop_recording_core` gains, at its end, `always_on::live::resume_after_recording()`
and, for a Today recording, the item's `state = 'recorded'`. The part of
`stop_recording_core` after the capture stops (`end_meeting`, the
auto-report, automatic notes, Obsidian auto-export) is extracted to
`finish_meeting(state, meeting_id, ended_at)` so Always on can finish a
conversation without stopping the microphone. `end_meeting` is called in
exactly one place, `finish_meeting`, and every stop and every
conversation end goes through it. `finish_meeting` does only the
per-recording work (the database `end_meeting`, the auto-report,
automatic notes, the Obsidian export); the capture-session builders
(`state_builder`, `timeline_builder`, `metrics_collector`,
`episode_builder`) stay in `stop_recording_core`, because Always on
conversations don't start them.

The Up next path (`START_EVENT` to the UI, then `confirm_started`) stays
for Up next. Today calls `start_recording_core` directly: a window that is
closed or asleep can't start a recording, and Today must start with
nobody at the Mac.

### 6.6 Screens and meeting apps (D7)

**One table.** `meeting_apps.rs` holds `MEETING_APPS: &[MeetingApp]`, each
with a display name, exact bundle ids (for "installed"), bundle-id
prefixes (for "on the microphone"), link hosts and a window matcher.
`meeting_end::CALL_APPS`, `call_app_name` and `meeting_window_label` are
rewritten to read it (same results; their existing tests stay and must
pass unchanged), so detection, the microphone signal, links and windows
can't disagree.

| App | Bundle ids (installed) | Link hosts |
|---|---|---|
| Zoom | `us.zoom.xos` | `zoom.us`, `*.zoom.us`, `zoomgov.com` |
| Microsoft Teams | `com.microsoft.teams2`, `com.microsoft.teams` | `teams.microsoft.com`, `teams.live.com` |
| Webex | `Cisco-Systems.Spark`, `com.webex.meetingmanager` | `*.webex.com` |
| Slack | `com.tinyspeck.slackmacgap` | `app.slack.com/huddle` |
| FaceTime | `com.apple.FaceTime` | `facetime.apple.com` |
| Discord | `com.hnc.Discord` | `discord.com`, `discord.gg` |
| Google Meet | (a browser) | `meet.google.com` |
| Whereby, Around, GoTo Meeting, RingCentral, Amazon Chime, Skype, WhatsApp, Telegram | their bundle ids from `CALL_APPS` | their meeting hosts |
| Browsers | Safari, Chrome, Arc, Edge, Firefox, Brave, Vivaldi, Opera | |

**Installed.** `installed_meeting_apps()` asks Launch Services for each
exact bundle id (`NSWorkspace.URLForApplicationWithBundleIdentifier:`;
allowed in the sandbox, no file scanning, nothing launched), plus the
default browser (`URLForApplicationToOpenURL:` with
`https://meet.google.com`). Cached for 10 minutes. Settings → Recording
shows **Meeting apps on this Mac: Zoom, Microsoft Teams, Safari (for Google
Meet)**.

**Which app a meeting uses.** `app_for_link(url, installed)` (pure): the
app whose host matches; if that app isn't installed, the default browser
(a Zoom or Teams link opens in the browser then); Meet is always the
browser. No link: any meeting window of any installed app.

**Choosing the window** (`choose_window(sources, app)`, pure, tested with
fixtures of `CaptureSource` lists):

1. Windows of that app whose `meeting_window_label(owner, title)` is
   `Some` (the rule automatic stop already uses), largest first.
2. For a browser: a window whose title starts with `Meet - ` or contains
   the meeting host.

**While the Today recording runs** with Screens:

- **None**: no screens (`set_sources(mic, system, screen = false)`).
- **Whole screen**: the displays chosen in the capture picker
  (`capture_targets` setting; empty means the main display).
- **Meeting window**: every 10 seconds, `list_capture_sources(false)` on
  `spawn_blocking`, then `choose_window`. When found, the engine's targets
  are set to that window **for this recording only**
  (`CaptureEngine::set_recording_override(Some(targets))`; the persisted
  `capture_targets` is never written). Nothing is captured until a window
  is found; after 2 minutes without one it uses Whole screen and keeps
  looking. A window that goes away is replaced by the next match; after 30
  s without any, Whole screen. At stop, the override is cleared.

**Permission.** Every capture already checks `screen_access_granted()`
(`CGPreflightScreenCaptureAccess`) before capturing; window titles also
need it. Today never asks for Screen Recording: without it the recording
is audio only, the capture bar says "Screens are off: Screen Recording
isn't allowed", and the item shows it. The privacy filter (password apps,
private browser windows) applies to every screen as today.

### 6.7 Always on on the Mac

- **Capture.** `always_on::live::start` sets the engine to microphone only
  (`set_sources(true, false, false)`), starts the capture engine and the
  Whisper provider with a **meeting resolver** instead of a fixed id
  (below), and sets `recording_state` to `AlwaysOn`. It never holds the
  sleep assertion (`prevent_sleep` is only for recordings). It needs the
  Whisper model: without it, `always_on_set(true)` fails with
  `MODEL_MISSING` and the card offers the download.
- **Meeting resolver.** The Whisper job's `meeting_id: Option<String>`
  becomes `MeetingResolver`: `Fixed(id)` for recordings (today's
  behavior), `AlwaysOn` for Always on. With `AlwaysOn`, the writer thread
  calls `always_on::conversation_for(segment_start)` for each kept
  segment, which returns the open conversation's id or creates the row
  (`create_meeting`, type Personal, notebook "Always on", `started_by =
  'always_on'`, `started_at` = the segment's start, calendar match for that
  moment). Segments the filter drops never create a row. Live text still
  goes to the UI as `live_transcript`.
- **The clock.** `ConversationClock` (pure): state `Idle | Open { id,
  started, last_speech }`, inputs `speech(t)`, `tick(now)`, `yield`,
  `pause`, `stop`. `tick` finishes the conversation when `now -
  last_speech >= 10 min`, when the local date of `now` differs from
  `started`'s, or when `now - started >= 3 h`. A finished conversation
  goes through `finish_meeting(id, ended_at = last_speech + 5 s)`.
  `last_speech` comes from `meeting_end::note_real_speech` (already fed by
  every provider after the filter); a new getter
  `meeting_end::last_real_speech()` reads it.
- **Sleep and wake.** The 5-second tick detects a wall-clock jump of more
  than 30 s since the previous tick: the Mac slept. It finishes the open
  conversation at its last speech, restarts the microphone (the CoreAudio
  stream doesn't survive sleep), and resumes. No NSWorkspace observer is
  needed (`power_manager::register_sleep_wake_notifications` is a stub and
  stays one).
- **Battery.** `power_manager::battery()` (new; IOKit
  `IOPSCopyPowerSourcesInfo` / `IOPSGetPowerSourceDescription`, FFI like
  the existing `IOPMAssertion` calls; both flavors): on battery below 20%
  Always on pauses ("Paused: battery low"); it resumes at 25% or on power.
  A Mac without a battery never pauses.
- **Quiet hours, disk.** Paused while `quiet_hours` covers now (pure
  `in_quiet_hours(value, now_local)`, across midnight) or while free space
  (`space::free_bytes`) is under 500 MB (resumes above 1 GB).
- **Pause and resume** stop and start the capture engine and the provider;
  the clock finishes the conversation first.
- **UI.** The idle Record screen shows the **Today** card first, then the
  **Always on** card: a red dot and "Listening" with a neutral level
  meter, the current conversation's live lines (the same component as the
  live transcript), **Type a note**, **Pause for 1 hour**, **Turn off**,
  and the reason when paused. The screen's headline says "Always on is
  listening" (or "Always on is paused until 11:20 AM", or the pause's
  reason) instead of "Ready when you are". **Pause for 1 hour** (amended
  2026-12-04, A-11) is an owner pause that ends by itself after an hour
  (`paused_until`); then quiet hours, battery and disk decide as usual.
  Resume, Turn off and a new start clear it. Off, the card is one row:
  "Always on", "Write down every conversation on this Mac.", a switch and
  **Not now** (hides the card on this Mac; the tray still turns it on). The capture bar shows while a
  conversation is open. The tray gets a checkable **Always on** item and
  the recording icon (`icons/tray-recording.png`, not a template, so the
  dot is red) whenever `recording_state::active() != None`.

### 6.8 Recordings, notebooks and the rest of the app

- Always on conversations appear in Recordings like any recording, in the
  **Always on** notebook, with a small "Always on" tag beside the type tag.
  The Recordings list groups them under the day ("Always on · 6
  conversations · 3 h 10 min") so a day of them doesn't push meetings off
  the screen; the group expands in place.
- Today recordings show "Recorded by itself (Today)" in the recording's
  detail line.
- The notebook page of **Always on** shows Your day entries above its
  usual sections.
- `docs/USER_GUIDE.md` (in-app Help) gets a Today section, an Always on
  section and the troubleshooting rows (§11).

### 6.9 Open at login

`login_item.rs`: `status()` calls `[SMAppService mainAppService] status`
(0 not registered, 1 enabled, 2 requires approval, 3 not found);
`set(true)` calls `registerAndReturnError:`, `set(false)`
`unregisterAndReturnError:`. Errors return `LOGIN_ITEM_FAILED: <the
NSError's localizedDescription>` and are logged at warn. Opened at login,
the app starts as it does today (the window opens, the tray icon is
there); Today and Always on start from the backend whether or not the
window is ever looked at.

## 7. iPhone and iPad design

Stack (locked): Swift, SwiftUI, SwiftData, EventKit, AVFoundation, Speech
(on-device only), ActivityKit, WidgetKit, AppIntents, BackgroundTasks,
UserNotifications, WatchConnectivity. Minimum iOS stays 18.0. No new
packages.

### 7.1 Files

- `ios/NoFriction/Today/TodayPlan.swift` (pure twin of `autorecord.rs`),
  `ConversationClock.swift` (pure twin), `TodayStore.swift` (SwiftData
  reads and writes, single-flight planning, notifications),
  `TodayScheduler.swift` (starts, misses, the BGAppRefresh task),
  `AlwaysOnController.swift` (§7.5), `DayNoteMaker.swift` (E3),
  `TodayViews.swift` (Record tab card, list, item sheet, rules),
  `AlwaysOnViews.swift`.
- `ios/NoFrictionWidgets/` (new widget extension target
  `com.nofriction.meetings.widgets`, embedded at `PlugIns/`): the Live
  Activity UI (`RecordingActivityWidget`) and two Control Center controls
  (E4). No network code; the policy guard covers it (§10.4).
- `ios/Shared/RecordingActivity.swift` (in the app and the extension): the
  `ActivityAttributes` and the App Intents the controls and the Live
  Activity run.
- Changes: `Models/Models.swift`, `Calendar/CalendarService.swift`,
  `Capture/RecordingSession.swift`, `Capture/AudioCapture.swift`,
  `Capture/MeetingEndDetector.swift`, `Views/LiveView.swift`,
  `Views/SettingsView.swift`, `Store/ProFeature.swift`,
  `Watch/PhoneWatchLink.swift`, `Watch/WatchImporter.swift`,
  `Space/` (Always on audio), `Sync/` (E2), `Redaction/` (Your day),
  `project.yml` (the two new targets, the watch App Group), and
  `NoFriction/Info.plist` (`UIBackgroundModes` adds `fetch`;
  `BGTaskSchedulerPermittedIdentifiers` = `com.nofriction.meetings.today`;
  `NSSupportsLiveActivities` = true). The entitlements add Time Sensitive
  Notifications; automatic signing registers it.

### 7.2 Data model (SwiftData, lightweight migration)

- `Meeting` gains optional `startedBy: String?` and `planItemID: String?`,
  and `audioPartsJSON: String?` (§7.5). Optional fields migrate
  automatically, as earlier additions did.
- New `@Model PlanItem` with the Mac's columns (§6.2) as properties,
  `syncID` unique, `day` + `eventKey` unique together (enforced in
  `TodayStore.upsert`, which fetches by both before inserting; SwiftData
  `#Unique` needs iOS 18, which is the minimum, so it is declared too).
- New `@Model TodayRule` (E1) and `@Model DayNote` (`day`,
  `markdown`, `modelUsed`, `createdAt`, `sourceMeetingIDs: [String]`).
- Settings in `UserDefaults`: `todayEnabled`, `todayNoticeAccepted`,
  `todayLastPlanDay`, `alwaysOnEnabled`, `alwaysOnNoticeAccepted`,
  `alwaysOnListenOn` ("iphone" | "watch"), `alwaysOnKeep`,
  `quietHours`, `recordingNoticeText`.

### 7.3 Starting a Today recording on iPhone and iPad

iOS doesn't let an app start the microphone from the background (§15), so
an iPhone Today item starts:

1. **By itself** when the app is in front at the item's start time
   (`TodayScheduler` checks every 15 seconds while active, and at
   `scenePhase` changes).
2. **By itself** when Always on is running on this iPhone: the microphone
   is already on, so the conversation ends and the meeting recording
   begins in the same audio session (§7.5) with no tap.
3. **With one tap** otherwise: a local notification planned at start − 1
   min ("<title> is starting" / "Tap to record it. Tell people you're
   recording."; Ask me items add that Capture screen is on the Record
   screen), category `TODAY_START`, time-sensitive interruption level
   (the Time Sensitive Notifications capability is added). Tapping it
   opens noFriction, which starts the recording at once (no sheet), the
   same as rule 1, and posts no "Recording <title>" notification: the
   Record screen shows "Tell people you're recording." The **Copy
   recording notice** action does the same and also copies the notice.
4. **With one tap without opening the app**: the **Record** control in
   Control Center, on the Lock Screen or on the Action button (E4) runs
   `RecordNowIntent` (`AudioRecordingIntent`), which records the item that
   is on now or starts within 15 minutes (else a plain recording with the
   remembered type and length), in the background, with its Live Activity.

Notifications are planned when the plan is made and after every change
(at most 30, all removed and re-added; iOS keeps 64 pending per app:
Today takes at most 30, `RoutineReminders` keeps its 24, and 10 stay
free for time-limit warnings and the rest). Notification permission is asked in context when Plan
today from my calendar is turned on (after the notice). An item still not
started at its end − 5 min becomes **Missed** ("Not started: the app
wasn't open").

`RecordingSession.start(limit:kind:notebook:startedBy:planItem:)` gets the
two new parameters. A Today start: no limit, `MeetingEndDetector` forced
on with the hard stop at end + 30 min, the item's event for the calendar
match, Screens per §7.4.

### 7.4 Screens on iPhone and iPad

iOS can't capture another app's window, and screen capture starts only
from a tap on Apple's broadcast sheet (§15). So an iPhone item's Screens is
**None** (default) or **Ask me**: with Ask me, the start notification and
the Live Activity show **Capture screen**, which opens noFriction with the
broadcast sheet shown (the existing `ScreenCaptureCenter` path; Transcribe
what's playing stays Pro). Watch items have no screens.

### 7.5 Always on on iPhone and iPad

- **Start**: the **Always on** button (foreground), the Control Center
  **Always on** toggle (`AlwaysOnIntent`, an `AudioRecordingIntent`, runs
  in the background), or at launch when it was on (foreground launch only;
  a background launch posts "Always on is off" / "Tap to turn it back on."
  because the microphone can't start then). The Live Activity starts with
  it (required for `AudioRecordingIntent`, and it is the D3 indicator).
- **Capture**: `AudioCapture` keeps one engine running and writes
  **5-minute part files** in the watch format (AAC, mono, 16 kHz, 32
  kbit/s, about 14 MB an hour) to `Storage.audio/always-on/<session>/p<N>.m4a`.
  The transcriber gets the same buffers. A new `TranscriptionEngine`
  session is started per conversation (bounded memory for a day).
- **Conversations**: `ConversationClock` (shared rules). A conversation's
  audio is its whole parts, from the part with its first line to the part
  with its last; while it is open the meeting's `audioPartsJSON` lists
  them (`[{"file":..., "offset": seconds}]`); when it finishes they are
  joined into one file (`AudioChunks.join`, as for watch parts) and become
  `audioFileName`. Parts with no line in any conversation are deleted
  when the conversation before them finishes and the clock is idle. A
  conversation's line `audioOffset`s are in joined-file seconds (offsets
  of the parts added), so Delete and Strike silence exactly (§10).
- **Interruptions**: a call or Siri ends the session's input. On
  `AVAudioSession.interruptionNotification` `.ended` with `.shouldResume`,
  the engine restarts; if iOS refuses in the background (hardware check,
  §13.3), the conversation is finished, Always on stops, and the
  notification "Always on stopped for a call" / "Tap to turn it back on."
  is posted.
- **Battery, disk, quiet hours**: below 20% and not charging, free space
  under 1 GB, or quiet hours: Always on stops with a notification saying
  why and, for quiet hours, a second one at their end (E6).
- **Yielding**: any recording start on the iPhone finishes the
  conversation and hands the engine to `RecordingSession` without stopping
  it; at its stop, Always on continues (same engine, so iOS allows it).
- **Listen on Apple Watch**: the iPhone does not use its microphone; the
  watch records (§8) and the iPhone builds the conversations from the
  parts as they arrive. The card then says "Apple Watch: listening since
  9:14 AM" while parts keep arriving (the last one ended less than 11
  minutes ago), "Apple Watch: off since 10:02 AM" after the final part,
  and otherwise the instruction to start it on the watch.
- **Screen (amended 2026-12-04).** The Record tab's headline reads
  "Always on is listening" with a red dot while it listens ("Ready"
  otherwise). The card says "Listening"; when yielding, "Paused while a
  recording runs. Listens again after." Off, the card is one row: a
  switch **Always on** with "Write down every conversation on this
  iPhone." (or iPad) and **Not now**, which hides the card on this device;
  a card stopped for a reason always shows.
- **Retention**: Always on recordings' audio is removed 7 days after they
  end (Storage's Remove audio; `sweep` at launch and when Storage opens),
  and Keep Always on for deletes the whole recording (§5.5).

### 7.6 Live Activity and controls (E4)

- `RecordingActivityAttributes { kind: "meeting" | "class" | "personal" |
  "always_on" }`, content state `{ startedAt, paused, listening, marks,
  conversationStartedAt }`. Lock Screen and Dynamic Island show
  "Recording · Meeting · 12:04" or, for Always on, "Listening" with the
  open conversation's timer (nothing when no conversation is open;
  `AlwaysOnController` updates it when a conversation opens, finishes or
  is deleted, and the marks count resets with each new conversation). No
  title, no notebook, no transcript text (the Lock Screen is visible to
  others).
- Buttons (`LiveActivityIntent`s, run in the app): **Mark** (★),
  **Pause/Resume**, **Stop** (Always on: **Mark** and **Turn off**), and
  **Capture screen** for an Ask me item (opens the app). Under Always on,
  **Mark** marks the open conversation, opening one if none is open
  (amended 2026-12-04, A-17).
- Controls (`ControlWidget`, iOS 18): **Record** (`RecordNowIntent`) and
  **Always on** (a toggle, `AlwaysOnIntent`). Both are
  `AudioRecordingIntent`s; both refuse with a message until the matching
  notice was accepted in the app. The intent types are compiled into the
  app and the extension (`ios/Shared/RecordingActivity.swift`); the
  system runs their `perform()` in the app's process, where
  `RecordingSession` and `AlwaysOnController` live.
- Every Live Activity ends when its recording ends; one is restarted at
  foreground if a recording runs without one (a crash).

## 8. Apple Watch design

Stack (locked): Swift, SwiftUI, AVFoundation, WatchConnectivity,
UserNotifications, WidgetKit (complication). Minimum watchOS stays 10.0.
The watch still only records: no Speech API and no network API (the
policy guard, §10.4). The iPhone transcribes.

### 8.1 Always on recorder

- `ios/NoFrictionWatch/Core/AlwaysOnRecorder.swift` (new): an
  `AVAudioEngine` input tap writing `AVAudioFile`s in the existing watch
  format (AAC, mono, 16 kHz, 32 kbit/s), rotating every 5 minutes without
  stopping the engine. The microphone never stops between parts, which
  watchOS requires: an app can't start recording from the background.
- Its state machine (`AlwaysOnStateMachine`, pure, next to
  `RecorderStateMachine`): `off → listening(part n) → listening(part n+1)
  … → stopped(reason)`. Reasons: user, interruption, battery, disk, quiet
  hours, ended by watchOS. Every stop closes the current part, so nothing
  heard before it is lost.
- Each closed part is queued for transfer at once, while recording
  continues. The existing rule "nothing is sent while recording" applies to
  ordinary recordings only.
- Parts are deleted only after the iPhone acknowledges them (the existing
  `ack` flow, unchanged).
- **Start** happens only in the foreground (watchOS rule): the Always on
  row in the Record flow, the complication (E5, which opens the app and
  starts), or a notification tap.
- **Interruption** (call, Siri): the part is closed, Always on stops, the
  watch buzzes and shows "Always on stopped for a call. Tap to turn it
  back on." A local notification says the same. Resuming needs that tap
  (§15).
- **Battery** below 15% stops it ("Always on stopped: battery low").
  `WKInterfaceDevice.current().isBatteryMonitoringEnabled` is turned on
  while it runs.
- **Disk**: more than 24 hours of parts waiting for the iPhone, or free
  space under 500 MB, stops it with "Always on stopped: waiting for your
  iPhone".
- **Quiet hours** (from the iPhone's settings, sent in the application
  context): stops at the start. At the end, a local notification says
  "Quiet hours are over. Tap to turn Always on back on."
- **Screen**: the recording screen says "Always on · listening" with the
  elapsed time, **Mark**, and **Turn off** (two steps, like Discreet's
  Stop). Discreet works as it does for recordings.
- **Capability check**: Always on is offered only when the iPhone's
  application context has `caps` containing `"alwaysOn1"`. An older
  iPhone app wouldn't import parts whose recording never ends, so the watch
  doesn't send them to one.

### 8.2 Transfer contract additions (`ios/Shared/WatchTransfer.swift`)

Additive optional keys. `v` stays 1. An older iPhone never receives these
parts, because of the capability check.

| Key | Value |
|---|---|
| `mode` | `"always_on"` (absent for an ordinary recording) |
| `sessionId` | UUID of the Always on run |
| `seq` | 0, 1, 2, … within the session |
| `partStart`, `partEnd` | wall-clock `Date`s of this part |
| `final` | `true` on the last part of the session |
| `markers` | as today, the marks made during this part |

For Always on parts, `recordingId` is `sessionId` and `part` is `seq`.
`parts` is absent: an Always on session is never imported as one
recording.

### 8.3 iPhone import of Always on parts

`AlwaysOnImporter` (in `ios/NoFriction/Watch/`) is a sibling of
`WatchImporter` and uses the same inbox:

1. **Stage and acknowledge.** Each part is staged and acknowledged as
   today.
2. **Transcribe the part** with `FileTranscription` (on-device, in
   chunks, `TranscriptFilter`, word timings), in `seq` order per session.
   A later part waits for the earlier ones.
3. **Feed the lines** to the session's `ConversationClock`, with
   wall-clock times. For a watch session the clock runs on the parts' own
   time (`partEnd`), never the iPhone's clock, so parts that arrive late
   (the iPhone was asleep or out of range) still split exactly where the
   silences were. Conversations are made and finished exactly as in
   §7.5. A conversation's audio is its whole parts, joined when it
   finishes.
4. **Parts with no line in any conversation** are deleted once the clock
   has moved past them.
5. **Timing.** This runs while the iPhone app runs, or while a background
   delivery gives it time. Transcription is resumable per part. The text
   is usually 5 to 10 minutes behind the watch; with the iPhone app
   suspended, it catches up when the app next runs.
6. **One recognizer at a time** (the existing rule): parts wait while the
   iPhone records, and transcription stops after the current chunk when a
   recording starts.

### 8.4 Ordinary watch recordings with Today

A Today item with Record on **Apple Watch**:

- **When Always on runs on the watch**, no action is needed on the watch.
  The iPhone assigns the conversation that overlaps the item's time to the
  item: title, attendees, `startedBy = "today"`, the item's type and
  notebook. A conversation that covers more than the meeting is split at
  the meeting's start and end: lines by their exact times. The audio of
  each side is the whole parts it touches, with the stretch that belongs
  to the other side overwritten with digital silence (the existing
  silencer). So no recording keeps audio of words that are in another
  recording's transcript, and a Strike in one leaves nothing in the
  other. The watch gives a light haptic at the start ("Recording
  <title>").
- **Otherwise**, the watch schedules a local notification at start − 1 min
  ("<title> is starting" / "Tap to record it.") as soon as it receives the
  plan. Tapping it opens the watch app, which starts an ordinary recording
  at once. That recording's metadata adds `planItemId`, and its `kind`
  and `notebook` come from the item. The iPhone links it to the item on
  import.
- **Stop**: the watch can't see the meeting end signals the iPhone uses.
  The watch recording therefore gets a time limit at the event's end + 10
  minutes (the existing `TimeLimitPlan`, with its warning, +15 min and No
  limit), and stops there unless extended.

### 8.5 The watch's Today page

A page after Recordings lists today's items that the iPhone sent:

- **What the iPhone sends**: in the application context,
  `todayPlan: [[id, title, start, end, recordOn, record, state]]`
  (today's items only, at most 40, titles trimmed to 80 characters), and
  `quietHours`. This is the first time event titles reach the watch, and
  only for today.
  Amended 2026-12-04 (A-9): an optional 8th field carries a missed
  item's reason as the iPhone's own label (at most 80 characters). Older
  watches read 7 fields and ignore it; from an older iPhone the watch
  shows "Missed".
- **What the page shows**: each meeting's time and title, and under the
  title: planned and recording on the watch, the switch **On Apple
  Watch**; planned and recording on the iPhone, "Records on iPhone" and
  the switch; planned and recording on the Mac, "Records on your Mac";
  planned and not ticked, "Not recording" and the switch; missed,
  "Missed: <reason>" (or "Missed"); other states as before.
- **Flipping the switch** sends `transferUserInfo(["todayChange": [id,
  recordOn]])`. The iPhone applies it as a change made by hand
  (`user_set`) and sends the context again.
- **Notification permission** is asked in context, the first time an item
  is assigned to the watch (a card with **Continue**).

### 8.6 Complication (E5)

- **Target**: `NoFrictionWatchWidgets` (new watch widget extension,
  `com.nofriction.meetings.watchkitapp.widgets`), with an App Group
  `group.com.nofriction.meetings.watch` shared with the watch app.
- **Families**: `accessoryCircular`, `accessoryCorner`,
  `accessoryRectangular`, `accessoryInline`.
- **What it shows**:
  - Always on: a filled dot plus "On", or "Off". Inline: a filled or
    empty circle with "Always on: On" / "Always on: Off".
  - Rectangular only: the next watch Today item's time ("Next 10:00").
    No title, because the watch face is visible to others.
- **Tap**: opens the app with `widgetURL` `nofriction-watch://always-on`.
  When Always on is off, the app shows its start confirmation (one tap,
  in the foreground).
- **Refresh**: the watch app writes the state to the App Group and calls
  `WidgetCenter.shared.reloadAllTimelines()` on every change.

## 9. Today across Mac and iPhone (E2, Pro)

Sync already moves recordings between the Mac and the iPhone directly on
the local network (docs/SYNC.md). This adds two item kinds. There is
still no server, relay or iCloud.

- **`plan`**: `{sync_id, day, event_key, title, start, end, meeting_url,
  record, record_on, screens, why, user_set, kind, notebook, state,
  reason, recording (the recording's sync id, when recorded), mod}`.
- **`rule`**: `{sync_id, kind, value, label, action, record_on, screens,
  mod}`.
- **Removals**: an item that is removed (a rule deleted, a day pruned)
  travels as `gone {kind: "plan" | "rule", id}`. Removals go first, as for
  everything else.
- **Older versions** skip item kinds they don't know (SYNC.md), so a Mac
  or iPhone without this feature syncs as before.
- **Merge**:
  - Last writer wins per item by `mod`, with the iPhone winning a tie, as
    for recordings.
  - Two items with the same `(day, event_key)` but different `sync_id`s
    can happen when both devices planned before syncing. Both devices keep
    the one with `user_set` (if both or neither have it, the later `mod`)
    and turn the other into a `gone`.
  - The default **Record on** (§5.4) is the same on both devices, so
    untouched duplicates agree anyway.
  - `state` only moves forward (`planned → recording → recorded` or
    `missed` or `canceled`). An older state never replaces a newer one,
    whatever `mod` says.
- **What it guarantees**: only the device named in `record_on` starts an
  item. Before the two devices have synced that day, each follows its own
  copy, so a meeting can be recorded twice. Once synced, it can't. This
  limit is stated in Settings → Sync.
- **Gates**:
  - The Mac's `sync::start_if_enabled` already requires Pro and sync to
    be on (`require_pro_feature(ProFeature::Sync)` in the App Store
    build); the iPhone requires `store.isPro`.
  - Without sync, Record on falls back to §5.4.
  - With Pro lapsed, the items already synced stay, and nothing new
    crosses.
- **Pruning**: items older than 30 days are deleted on both devices (a
  `gone`). Rules stay until deleted.
- **Not synced**:
  - Always on settings, notices and quiet hours, because each device
    decides for itself.
  - Your day: each device makes its own, like chats and guides.
- **Policy guard**: the sync code still has no URL, HTTP client or AI call
  (`check-ai-provider-policy.py`, unchanged rule).
- **Docs**: SYNC.md's "What syncs" table gets `plan` and `rule`. The
  sentence "Ticks on a notebook's page, 'Not now' and the iPhone's
  reminders stay on the device" stays true; the Today lists are the
  exception, and the table says so.

## 10. Privacy, purge, Pro and policy

### 10.1 Delete and Strike (docs/REDACTION.md)

- **Always on conversations and Today recordings** are ordinary
  recordings. Every existing step of the purge checklist applies to them
  unchanged: transcript, search index, audio, screens, AI outputs,
  exports, backups, links, and the other device.
- **Audio still in parts** (iPhone Always on, or watch parts not joined
  yet). Step 3 (audio) silences the affected part files, using
  `audioPartsJSON` offsets. The iPhone silencer is given the part list
  instead of one file. Delete Recording removes the parts and anything of
  the session still in the inbox for that recording's span.
- **Your day is a new store of text made from transcripts**, so it joins
  the purge (CLAUDE.md invariant). Add to REDACTION.md step 5:
  - **When it goes**: any Delete or Strike of transcript text, a time
    range, or a whole recording, in any recording listed in
    `day_note_sources` (Mac) or `DayNote.sourceMeetingIDs` (iOS), deletes
    that day's note. It is not rewritten, because it paraphrases the
    transcripts the way a study guide does.
  - **What remains**: the day keeps a marker, "Your day was removed
    because a recording changed. Make again.", stored in `removed_note`.
  - **Where**: Mac `day_notes::purge_for_meeting` in `redact_ai_outputs`,
    in the live database and in every app backup (`purge_one_backup`,
    independent of the job kind, like lessons). iOS `DayNoteStore.purge`
    in the same places `ChatStore.purge` runs.
  - **A note being made while a source changes** is not saved. The Mac
    re-checks every source's transcript fingerprint inside the same
    `BEGIN IMMEDIATE` save transaction that study guides use; iOS uses
    the guide's fingerprint check.
  - **Screen-only edits** keep it, because it is made from text only.
  - **The Mac preview** says "Your day for Dec 3, made from this
    recording: deleted; make it again after the edit".
- **Plan items and rules hold event titles, times and links**, which is
  calendar data, not transcript or screen text. They are like a
  recording's title. Deleting a recording sets its item's `meeting_id` to
  NULL (`ON DELETE SET NULL`) and keeps the item ("Recorded", nothing to
  open), so the meeting isn't recorded again. A Strike never touches
  them. The "Recording metadata" paragraph of REDACTION.md says so.
- **Retention deletes** (Keep Always on for) call the existing
  `delete_meeting` / iOS Delete Recording, so they purge fully and send
  tombstones.

### 10.2 Pro (docs/PRO.md)

- **Free list additions**:
  - Record: "Today (your day's meetings record by themselves), Always on,
    rules, quiet hours, Open at login, Copy recording notice".
  - Devices: "Live Activity and Control Center controls (iPhone), watch
    complication".
- **Pro list additions**:
  - Review: **Your day**.
  - Devices: "Today on both devices (part of Sync)".
- **Feature key** `your_day` in `src/lib/pro.ts` and
  `ios/NoFriction/Store/ProFeature.swift` (`.yourDay`), with the paywall
  title "Your day is part of noFriction Pro". `ProFeatureTests` keeps the
  two lists equal.
- **Enforcement**:
  - Mac: Your day goes through `ai::client::complete` (the single AI gate
    in the App Store build).
  - iOS: `store.isPro` before `DayNoteMaker.make`.
  - Choosing another device in Record on uses the Sync gate.
- **Never Pro**: starting, stopping, transcribing, Today, Always on.
  Recording and microphone transcription stay free (CLAUDE.md).

### 10.3 What is logged and shown

- **Logs** say what happened with ids only: plan made (day, counts),
  item started, missed, recorded (item id and reason), Always on
  started, paused, stopped, conversation finished (meeting id, length).
  Never titles, attendees, notebook names or transcript text.
- **Logging levels**: `info` for state changes, `warn` for recoverable
  failures, `error` for database writes that failed.
- **Notifications** carry event titles, as Up next's already do. Never
  transcript text.

### 10.4 Policy guard (`scripts/check-ai-provider-policy.py`)

New checks; the script must pass:

1. **Watch widget extension**: `ios/NoFrictionWatchWidgets/**/*.swift`
   gets the watch rule (no `URLSession`, `URLRequest`, `NWConnection`,
   `SFSpeechRecognizer` or `SpeechAnalyzer`).
2. **iPhone widget extension**: `ios/NoFrictionWidgets/**/*.swift` has no
   network or AI client (no `URLSession`, `URLRequest`, `NWConnection`,
   and no reference to the AI client types).
3. **Your day uses the AI gate**: `day_notes.rs` calls
   `ai::client::complete` and nothing else that sends.
4. **No new URL or host** in `autorecord.rs`, `always_on.rs` or
   `meeting_apps.rs`. Link hosts are matched as plain strings in
   `meeting_apps.rs` and nothing there is fetched. The check allows host
   names only as match patterns in `MEETING_APPS`.

### 10.5 App Review notes (for the release session)

- **Background audio** on iPhone and Watch is used to record what the user
  started (Always on, a recording). App Review guideline 2.5.4 is
  satisfied by Always on being a recording.
- **Recording indication** (guideline 2.5.14) is provided by the Live
  Activity and the system microphone indicator on iPhone, and the menu
  bar icon on the Mac.
- **App Privacy answers** don't change: nothing is collected.
- **Review notes** need one paragraph each on Today and Always on.
- **Versions and uploads** belong to the release session (COORDINATION.md).
  This branch bumps no version.

## 11. Errors: what fails, what the owner sees, what is logged

"Recoverable" means the feature keeps running and the next tick or tap
can succeed. "Fatal" means the operation fails for this item or session
and tells the owner. No failure is silent. Every row has a test (§13).

| Operation | Failure | Kind | Caller gets / owner sees | Log |
|---|---|---|---|---|
| Make the plan | Calendar access not granted or revoked | Fatal for the plan | `CALENDAR_DENIED`; the Today card says "noFriction can't read your calendar" and offers **Open System Settings**; nothing is prompted | warn |
| | EventKit error or timeout (5 s on `spawn_blocking`) | Recoverable | Today's plan stays as it was (empty if none yet); retried at the next trigger and at list open; the card says "Couldn't read your calendar. Try again" | warn |
| | DB write fails | Recoverable | No partial plan (one transaction); `autorecord_last_plan_day` not set, so the next trigger retries | error |
| Start a Today item | CAS updated 0 rows (already started or changed) | Expected | Nothing happens | debug |
| | `StartError::Busy` (the owner is recording) | Fatal for the item | Missed, "You were recording"; notification | info |
| | Microphone permission missing | Fatal for the item | Missed, "Microphone access is off"; notification "Couldn't record <title>" | warn |
| | Whisper model missing (Mac) | Fatal for the item | Missed, "Download the speech model"; notification; the card offers the download | warn |
| | Capture engine or provider error | Fatal for the item | Missed, "Couldn't start recording"; notification; the meeting row created by the failed start is deleted (no empty recording) | error |
| | Screen Recording not allowed | Recoverable | Records audio; the capture bar and item say "Screens are off" | info |
| | No meeting window in 2 min | Recoverable | Whole screen; the item says "Meeting window not found, used the whole screen" | info |
| Stop | `stop_recording_core` error | Recoverable | The existing behavior: the UI shows the error and Stop can be retried; the backend fallback retries once 5 s later | error |
| Hard stop | The UI doesn't answer | Recoverable | Backend stop after 30 s (`meeting_end`'s existing fallback) | info |
| Always on start | Notice not accepted | Fatal | `NOTICE_REQUIRED`; the UI shows the notice | info |
| | Model missing / mic missing | Fatal | `MODEL_MISSING` / `MIC_DENIED`; the card explains | warn |
| Always on run | Stream error after wake (Mac) | Recoverable | Restart once; if that fails, paused "Microphone unavailable" with **Try again** | warn |
| | Battery, disk, quiet hours | Recoverable (Mac) / fatal for the session (iPhone, watch) | Paused with the reason (Mac); stopped with a notification and one tap to start again (iPhone, watch) | info |
| | Creating a conversation row fails | Recoverable | That segment is kept in memory (at most 200 segments or 10 min) and written when the row is made at the next segment; past the cap, Always on pauses "Couldn't save" | error |
| iPhone engine | Interruption not resumable | Fatal for the session | Stopped, notification "Always on stopped for a call" | info |
| Watch Always on | Interruption, battery, disk, watchOS ended the app | Fatal for the session | Stopped; screen, haptic and notification; parts already closed are kept and sent | info (watch log, no titles) |
| Watch part import | Bad metadata | Fatal for the part | Not acknowledged (the watch keeps it, as today); "A part from your watch couldn't be read" in Settings → Apple Watch | warn |
| | Transcription fails | Recoverable | Retry with the existing per-launch retry; the conversation shows "Transcribing…" then **Retry** | warn |
| Sync plan/rule | Malformed item | Fatal for the item | Skipped; the session continues (the existing per-item error rule) | warn |
| Your day | Not Pro / no AI / no consent | Fatal | The paywall `your_day` / the AI setup / the consent dialog, as for Notes | info |
| | Endpoint error, timeout, empty or unparseable answer | Fatal for that run | "Couldn't make Your day: <the endpoint's message>" with **Try again**; nothing saved | warn (no text) |
| | A source changed while making | Fatal for that run | "A recording changed while Your day was being made. Make again." | info |
| Open at login | `SMAppService` error | Fatal for the switch | The switch returns to its state and shows the system's message | warn |
| Copy notice | Clipboard write fails | Fatal | Toast "Couldn't copy" | warn |
| Retention sweep | Delete fails for one recording | Recoverable | The others continue; retried at the next sweep; Storage shows "1 recording couldn't be removed" | error |

No `catch`-all: Rust functions return the typed `StartError`,
`TodayError` or `AlwaysOnError` enums (plain enums with a `Display` impl
giving the wire code; no new crate). Tauri commands map them to `CODE: message`
strings, the convention `PRO_REQUIRED:` already uses. Swift uses
`enum TodayError: Error` and `enum AlwaysOnError: Error`.

## 12. Inputs, validation and invariants

Every command validates in the backend. The UI's checks are only for
display.

| Input | Rules | On failure |
|---|---|---|
| `today_set_item.id` | Required; an item of today's day | `NOT_FOUND` |
| `patch.record` | Optional bool | `INVALID: record` |
| `patch.record_on` | Optional; `mac` \| `iphone` \| `watch`. On the Mac, `iphone`/`watch` only when sync is paired (and Pro in the App Store build) | `INVALID: record_on` / `PRO_REQUIRED:sync:` |
| `patch.screens` | Optional; Mac `none` \| `whole` \| `window`; iOS `none` \| `ask` | `INVALID: screens` |
| `patch.kind` | Optional; `recording_kind::parse` | `INVALID: kind` |
| `patch.notebook` | Optional; `notebooks::normalize` (cleans whitespace and control characters, caps at 80 chars); empty clears it | Never rejected; stored cleaned |
| Patch on an item `recording`/`recorded`/`missed`/`canceled` | Only `kind` and `notebook` of a `recording` item; nothing else | `ALREADY_STARTED` |
| `today_set_enabled(true, notice_accepted)` | `notice_accepted` must be true unless `autorecord_notice_accepted` is already set | `NOTICE_REQUIRED` |
| `today_rule_add.kind` / `.value` | `series`: the external id or event id of an event in today's plan, at most 512 chars; `person`: an email of an attendee in today's plan, lowercased, at most 254 chars; `call_link`: empty | `INVALID: rule` |
| Rules count | At most 200 | `LIMIT: rules` |
| `always_on_set(true, notice_accepted)` | As for Today | `NOTICE_REQUIRED` |
| `quiet_hours_set` | `off` or `HH:MM-HH:MM`, 00:00 to 23:59, start ≠ end | `INVALID: quiet_hours` |
| `always_on_keep_set` | `unused_90` \| `forever` \| `365` \| `90` \| `30` \| `7` | `INVALID: keep` |
| `recording_notice_set` | Trimmed, 1 to 280 characters, no control characters | `INVALID: notice` |
| `your_day_make.day` | `YYYY-MM-DD`, from 90 days ago to today | `INVALID: day` |
| Calendar event title | Trimmed, cut to 200 chars (80 on the watch) | Stored cut, never rejected |
| Watch `todayChange` | `id` known, `recordOn` `watch` \| `iphone` | Ignored, warn |
| Watch Always on part metadata | `sessionId` UUID, `seq` 0 to 100,000, `partStart < partEnd`, at most 6 minutes long, not in the future by more than 5 min | Not acknowledged (kept on the watch); warn |
| Sync `plan`/`rule` items | The same rules as the commands | Item skipped; warn |

### 12.1 Who enforces each invariant

| Invariant | Owner | Why there |
|---|---|---|
| One recording at a time | Mac `start_recording_core`; iOS `RecordingSession.start` | Every start path (UI, tray, monitor, intents) reaches it |
| A plan item starts at most once | Mac: DB compare-and-set; iOS: `TodayStore` on the main actor with a state check | Ticks, taps and sync can race; one serial place decides |
| Stop calls `end_meeting` | `finish_meeting` (the only caller) | Conversations end without a Stop; one function makes it impossible to forget |
| Screen Recording checked before every capture | `capture_engine` (`screen_access_granted`) | Already the single gate; Today never prompts |
| Notices before Today and Always on | The backend setters (Mac), `TodayStore` / `AlwaysOnController` (iOS); intents check the same flags | The tray, controls and sync can't bypass the UI |
| The watch deletes a part only after the ack | `WatchRecordingStore` (unchanged) | Same code path for Always on parts |
| The watch has no speech or network | Policy guard | Release scripts run it |
| Transcript text never logged | Code review and the existing logging conventions; tests assert the log lines of new modules contain no segment text (a capture logger in tests) | Logs outlive edits |
| Your day purged | `redact_ai_outputs` / `DayNoteStore.purge`; the policy guard checks `day_notes::purge_for_meeting` is called there | The purge is centralized |
| Pro | `ai::client::complete`, the Sync gate, `store.isPro` | The existing single gates |
| Plan item `state` only moves forward | `autorecord::advance(state, to)` (pure), used by commands, the monitor and the sync merge | Three writers |

## 13. Tests and hardware checks

### 13.0 Automated tests

**Pure logic, unit tests on both platforms, sharing golden fixtures.**
Rust writes `ios/NoFrictionTests/TodayFixtures/*.json` and Swift replays
them.

- **`plan_due`**:
  - each trigger;
  - a launch at 1 AM, then the 4 AM rule;
  - the app running across midnight and across several days;
  - DST changes and a time zone change;
  - the last plan day being in the future (the clock moved back).
- **`make_plan`**:
  - every Why;
  - the precedence of Never, Always, recorded before and call link;
  - declined events;
  - all-day events left out;
  - the 40-event cap;
  - merging: a new event, a moved event, a deleted event, a `user_set`
    item kept as set, an event that recorded and then left the day.
- **`due_action`**:
  - a start 1 minute early;
  - learning of an item late with more than 5 minutes left, and with
    less;
  - back to back;
  - double-booked;
  - the owner recording;
  - Always on running;
  - the hard stop at end + 30;
  - a Missed item after a sleep.
- **`ConversationClock`**:
  - first speech;
  - 10 minutes of silence;
  - filtered-only segments that never open a conversation;
  - midnight;
  - the 3-hour cap;
  - yield and resume;
  - pause;
  - a clock jump (sleep).
- **`advance`**: every legal state move, and every illegal one rejected.
- **`in_quiet_hours`**: across midnight, start = end rejected, `off`.
- **Mac `app_for_link` and `choose_window`**: fixtures of real link
  shapes (Zoom vanity domains, Teams v2, Meet, Webex), app not installed
  → browser, no window → `None`. The existing `meeting_end` tests still
  pass after the table refactor.
- **`MeetingResolver`**: a fixed id; Always on creating the row at the
  first kept segment and none for dropped segments.

**Mac integration tests (`cargo test --lib`, and again with `--features
mas`)**:

- the migration on a fresh database and on one from `main`
  (`schema_drift_tests.rs`);
- the plan transaction;
- the CAS under 32 concurrent attempts (one start);
- `start_recording_core` with a fake engine: Busy, yield of Always on,
  the meeting row deleted on a failed start;
- `finish_meeting` called once per stop and per conversation;
- Keep Always on for: the count, the delete, waiting while recording;
- `day_notes::purge_for_meeting` from every Delete and Strike kind, in
  the live database and in backups;
- the fingerprint recheck refusing a stale Your day;
- sync `plan` and `rule` round trips, the duplicate merge, `state` only
  moving forward, older fixture parsers skipping the new kinds and the
  `startedBy` field.
- Run the migration tests with `--test-threads=32` ten times (the
  CLAUDE.md flaky-schema lesson).

**Frontend (vitest)**:

- `todayLogic.ts`: the labels, Why lines, the sorting and grouping of
  Always on days.
- `pro.test.ts` with `your_day`.
- The mock backend gains `today_*` and `always_on_*` cases, so the film
  harness shows the Today card (`?today=4`) and the Always on card
  (`?alwayson=1`).

**iOS (`NoFrictionTests`)**:

- `TodayFixtureTests`.
- `TodayStore` upsert and uniqueness.
- `TodayScheduler` with an injected clock: a foreground start, Always on
  yielding, notifications planned and capped at 40 (with the routine at
  24), and Missed.
- `AlwaysOnController` with a scripted fake engine and fake audio: parts
  every 5 minutes, conversation audio = whole parts joined, unspoken
  parts deleted, line offsets in joined-file seconds, an interruption
  stopping the session.
- `AlwaysOnImporter`:
  - parts out of order (they wait);
  - a duplicate part;
  - bad metadata (no ack);
  - a meeting split out of a watch conversation, with the other side's
    stretch silenced;
  - Delete and Strike on a conversation still in parts (the right part
    files silenced).
- `DayNoteStore.purge`.
- The Remove-audio sweep after 7 days, for Always on recordings only.
- `ProFeatureTests` with `your_day`.
- The sync fixtures for `plan` and `rule`.

**Watch (`NoFrictionWatchTests`)**:

- `AlwaysOnStateMachine`: rotation; every stop reason closes the part;
  battery, disk and quiet hours.
- The transfer queue sending Always on parts while recording, and still
  holding ordinary recordings until Stop.
- Delete only after the ack.
- The capability check hiding Always on for an older iPhone.
- The metadata round trip, read by a copy of the first-version parser.
- The Today context parsed with titles capped.
- The complication state written to the App Group.

**Policy**: `python3 scripts/check-ai-provider-policy.py` passes with
the new checks (§10.4).

**Before claiming done** (CLAUDE.md):

- `cargo test --lib` and `cargo test --lib --features mas`
- `npx tsc --noEmit` and `npx vitest run`
- `xcodebuild test -project ios/NoFriction.xcodeproj -scheme NoFriction
  -only-testing:NoFrictionTests` on a simulator
- the watch scheme's tests
- both Mac flavors built (`cargo build` and `cargo build --features mas`)

### 13.1 Watch hardware spike (D9: first, before the watch UI is built)

Casey must run this on his own Apple Watch and iPhone; simulators can't
deliver WatchConnectivity files. A debug build adds `-NFWatchAlwaysOnSpike`,
which runs the real `AlwaysOnRecorder` for 60 minutes and logs, with no
text, the part times, the transfer results and the battery level.

| # | Check | Pass |
|---|---|---|
| S0 | `AVAudioEngine`'s input node delivers microphone buffers on watchOS 10 (Series 6 or later) | A 60 s part plays back with speech |
| S1 | The engine keeps recording for 60 min with the wrist down and the watch face showing | No gap at any part boundary longer than 100 ms |
| S2 | A new part file is created in the background on rotation | Every part is readable |
| S3 | `transferFile` delivers parts while recording continues | The iPhone acknowledges every part within 10 min while in range |
| S4 | Battery | Projected at least 6 hours from 100% to 15% |
| S5 | A call mid-run | The part closes, the stop notification arrives, nothing before the call is lost |

**If S0 fails**, `AlwaysOnRecorder` uses `AVAudioRecorder` instead and
rotates as below. **If S1 or S2 fails**, the watch rotates parts only while the app is in
the foreground (each wrist raise that shows the app) and otherwise at
Stop. The iPhone then transcribes whenever parts arrive, possibly at the
end of the session. The spec still holds; only the delay changes. The
result is recorded in `docs/WATCH_APP.md`.

**If S4 fails**, the battery stop moves from 15% to 30% and the
notice states the measured hours.

### 13.2 iPhone checks (real device)

1. The **Record** and **Always on** controls start recording from the
   Lock Screen without opening the app, and the Live Activity shows.
2. A Today notification tap starts the item with no sheet.
3. Always on runs 4 hours with the screen locked: memory stays flat
   (a new analyzer per conversation) and the audio parts are right.
4. Always on yields to a Today item and resumes after it, with no tap.

### 13.3 iPhone interruption check

A phone call during Always on, with the app in the background: whether
`AVAudioEngine` can restart after the interruption ends.

- **If it can**: Always on resumes by itself.
- **If not**: the stop and the notification (§7.5) are what ships.
- **Either way**: the result is written in this file.

### 13.4 Mac checks (real Mac, both flavors)

1. Open at login in the App Store build.
2. A Zoom meeting and a Meet tab both found as Meeting window.
3. Screen Recording turned off: an audio-only recording, and no prompt.
4. Sleep and wake during Always on.
5. Battery below 20% pauses Always on.
6. A Today start with the window closed.
7. Before reinstalling the app, check no recording is running
   (CLAUDE.md).

## 14. Delivery

- **One branch** (`feat/auto-recording`) and **one PR**, opened as a
  draft. It is marked ready once all of the following pass locally:
  - every test in §13.0;
  - both Mac flavors build;
  - the policy guard.
- **CI**: one CI run (it touches `ios/**`, so the macOS runner runs once).
  No reruns without a code change (the CI cost rule).
- **Order of work inside the branch**:
  1. The shared pure logic and fixtures.
  2. The Mac: data, monitor, start core, screens, Always on, UI, Open at
     login, the notice, Your day.
  3. Sync items.
  4. iPhone and iPad: Today, Always on, Live Activity and controls, Your
     day.
  5. Watch: after the §13.1 spike.
  6. Docs.
- **Docs updated in the same PR**:
  - `docs/ARCHITECTURE.md`
  - `docs/USER_GUIDE.md`
  - `docs/PRO.md`
  - `docs/REDACTION.md`
  - `docs/SYNC.md`
  - `docs/WATCH_APP.md`
  - `docs/TIMED_RECORDING_AND_NOTEBOOKS.md` (the "Which starts show the
    sheet" table: Today and Always on rows)
  - `docs/STORAGE.md` (Always on audio and Keep Always on for)
  - `docs/design/FADELL_V2.md` §9 (the iPhone differences table)
  - `DESIGN.md` (the vocabulary in §4)
  - `docs/CHANGELOG.md`
  - `CLAUDE.md` (the subscription bullet's free list)
- **Shared files**: claimed in `COORDINATION.md` (auto-recording
  section): `lib.rs`, `commands/mod.rs`, `up_next.rs`, `meeting_end.rs`,
  `capture_engine.rs`, `calendar_client.rs`, `transcription/`,
  `tray_builder.rs`, `database.rs` (migration registration), `redaction/`,
  `sync/`, `useRecording.ts`, `RecordView.tsx`, `Settings.tsx`, `pro.ts`,
  the mock backend, `ios/project.yml`, `Info.plist`, `Models.swift`,
  `RecordingSession.swift`, `AudioCapture.swift`, `LiveView.swift`,
  `SettingsView.swift`, the iOS `Sync/` and `Watch/` folders, the watch
  `Core/` and `Views/`, `ios/Shared/WatchTransfer.swift`, and the policy
  script.
- **Release**: versions, build numbers, TestFlight and submission belong
  to the release session. The App Store review notes in §10.5 go to it.

**Rollback**:

- Every new behavior is off until turned on (Plan today from my calendar,
  Always on, Open at login).
- The migration is additive: new tables and nullable columns, so an older
  build opens the database unchanged.
- Reverting the PR leaves the unused tables and columns, which are
  harmless.
- Sync items are skipped by older versions.
- A watch build without Always on keeps any parts it has (none are
  deleted without an ack).

## 15. What can't be built, and what Casey chose not to build

There is no "later" list. Everything in §2 is in this PR.

### 15.1 Technically impossible (each with the reason and what ships instead)

| Can't | Why | What ships |
|---|---|---|
| iPhone/iPad: start the microphone by itself while the app is in the background and Always on isn't running | iOS doesn't let a background app start audio input. Only an `AudioRecordingIntent` (a control, Shortcut or Action button) or the foreground can start it | By itself in the foreground or under Always on; otherwise one tap on the notification or the **Record** control (§7.3) |
| iPhone/iPad: capture another app's window, or start screen capture without a tap | ReplayKit captures the whole screen and only after the user taps Start Broadcast on Apple's sheet | Screens **None** or **Ask me** with a **Capture screen** button (§7.4) |
| iPhone and Watch: resume Always on by itself after a call, Siri, quiet hours or low battery | Neither OS lets an app start recording from the background. iPhone resume after a call is checked on hardware (§13.3) and used if iOS allows it | A notification and one tap to start again |
| Watch: start Always on or a Today recording without a tap | watchOS starts recording only in the foreground ("Audio recording must begin when the app is in the foreground", Apple forum 751866) | Under Always on, a Today item needs no tap; otherwise one tap on the notification or the complication |
| Watch: resume Always on when watchOS ends the app | An ended app can't start recording in the background | At the next launch, the closed parts are sent; Always on is off until tapped |
| Watch: transcribe | No Speech framework on watchOS, and the invariant "the watch only records" | The iPhone transcribes each part (§8.3) |
| Watch: screens | No screen capture API on watchOS | Audio only |
| Watch: live text within seconds | WatchConnectivity delivers files, not a live stream, and a stream would break delete-after-ack (D9 B was declined for this) | 5-minute parts, text 5 to 10 minutes behind |
| Mac: record a meeting while the Mac is asleep, or wake it for one | Waking the Mac on a schedule needs root (`IOPMSchedulePowerEvent`, `pmset`); the sandboxed build and an unprivileged app can't | The item becomes Missed ("Your Mac was asleep"). If the Mac wakes with more than 5 minutes of the meeting left, it starts then |
| Mac: record with the lid closed and no external display | The Mac sleeps | As above |
| Lock Screen, watch face, complication: show what is being recorded without others seeing it | They are visible to anyone nearby | No title or text there, by choice (§16) |

### 15.2 Not built, by Casey's decisions (2026-12-03)

- **Screen video** (D7): screenshots only. Screen video stays off, as
  decided in Storage on 2026-11-24.
- **Screenshots or computer audio during Always on** (D8 B and C not
  chosen).
- **A live stream from the watch** (D9 B), and **sending at Stop** as the
  design (D9 C). C remains only as the fallback if the spike fails (§13.1).
- **Re-reading the calendar every 15 minutes** (D4 C not chosen). The
  list re-reads it when opened, and Up next still sees events about to
  start.
- **A tap to confirm each automatic start** (D3 B not chosen).
- **Today or Always on behind Pro** (D11 B and C not chosen).

## 16. Choices this spec made inside Casey's answers

These are engineering and copy choices. Each one keeps to his decisions,
and he can overrule any of them without changing the design.

1. **Starting time.** A Today recording starts 1 minute before the
   meeting. One learned of late starts if more than 5 minutes are left.
2. **Conversation length.** Conversations also end at local midnight and
   after 3 hours. This keeps a day's recordings separable and bounds the
   notes.
3. **Mac Always on resumes by itself** at launch (with a notification).
   With Open at login, turning on the Mac turns it on.
4. **No titles on the Lock Screen, watch face or complication.** Titles
   do appear in notifications, as Up next's already do.
5. **Default devices with sync.** This Mac for meetings with a call link,
   iPhone otherwise.
6. **A watch Today recording without Always on** stops at the event's end
   + 10 minutes, because the watch can't see the end signals.
7. **Always on audio on iPhone** uses the watch's format (32 kbit/s,
   about 14 MB an hour) and keeps only conversation parts. That is
   roughly 60 MB for a day with 4 hours of talk, so about 400 MB for the
   7 days kept.
8. **Battery and disk thresholds.** Mac 20% (resumes at 25%), iPhone 20%,
   watch 15%. Disk: Mac 500 MB, iPhone 1 GB, watch 500 MB or 24 hours of
   waiting parts.
9. **Your day is made automatically** only under the existing "Make notes
   automatically" rules, at the next day's plan or at the start of quiet
   hours.
10. **The notice text** in §5.6 and the default recording notice "This
    meeting is recorded and transcribed with noFriction."
11. **The plan lists at most 40 meetings a day**; there are at most 200
    rules.
12. **"Always on" is also the notebook name.** A notebook the owner
    already named "Always on" is shared.

## 17. Acceptance criteria

Each criterion is testable. "Mac" means both flavors.

1. With **Plan today from my calendar** off, nothing in this feature
   reads the calendar, notifies or starts anything. The existing Up next
   behavior is unchanged.
2. Turning it on shows the Today notice. The backend refuses
   `today_set_enabled(true, false)` before the notice is accepted.
3. On a new local day, the plan is made exactly once: at launch,
   foreground, the first activity or wake after 04:00 (Mac), or the 4 AM
   refresh task (iOS). A second trigger the same day makes no new plan
   and posts no notification.
4. Pre-ticking follows §5.2, including Never rules and declined events.
   An item the owner changed keeps his values after any merge.
5. A ticked Mac item starts 1 minute before its start time with the
   window closed. It records the microphone and the computer's audio, has
   no time limit, and posts "Recording <title>" / "Tell people you're
   recording."
6. That recording stops through `stop_recording_core` / `end_meeting`,
   by automatic stop even when **Stop when it's over** is off. At end +
   30 min it shows the countdown whatever is happening.
7. Two monitor ticks, the tray and a sync at the same moment start an
   item once (the CAS test).
8. The owner's own recording is never stopped by Today; the item becomes
   Missed with "You were recording". Back-to-back items switch;
   double-booked ones keep the first.
9. Screens:
   - **Meeting window** captures only the meeting's window (Zoom, Teams,
     Webex, Slack huddle, Meet in the browser).
   - With no window found in 2 minutes, it uses the whole screen.
   - The capture picker's saved targets are unchanged after the
     recording.
   - Without Screen Recording permission, the recording is audio only and
     no prompt appears.
10. Settings lists the meeting apps installed on the Mac, in both
    flavors.
11. **Open at login** registers and unregisters through `SMAppService`
    in both flavors, and shows "requires approval" when macOS says so.
12. Mac Always on:
    - records the microphone only and shows live text;
    - makes one Personal recording in **Always on** per conversation (a
      new one after 10 minutes without speech, at midnight and after 3
      hours);
    - stores nothing while nobody speaks;
    - yields to any recording and resumes after it;
    - pauses on sleep, battery below 20%, quiet hours and low disk, and
      resumes by itself;
    - never holds the sleep assertion.
13. iPhone Always on:
    - starts from the app or the Control Center control (with the
      notice accepted);
    - keeps recording with the screen locked, with a Live Activity;
    - stores parts and conversations as in §7.5;
    - removes Always on audio 7 days after a recording ends and keeps the
      transcript.
14. iPhone Today:
    - an item starts by itself in the foreground or under Always on;
    - otherwise one notification tap starts it with no sheet;
    - the **Record** control starts it from the Lock Screen;
    - an item not started by its end − 5 min is Missed.
15. Watch Always on (after the spike passes, or with the §13.1 fallback):
    - parts of at most 5 minutes reach the iPhone while recording;
    - each part is deleted on the watch only after the iPhone
      acknowledges it;
    - the iPhone makes conversations from them with transcripts;
    - a call stops it with a notification;
    - the watch target has no speech or network API (policy guard).
16. A watch Today item starts from one notification tap (or with no tap
    under Always on), carries its title, type and notebook to the iPhone,
    and is linked to the item.
17. The complication shows Always on's state and opens the app to start
    it. The Today page lists the iPhone's plan and changes Record on.
18. With sync (Pro, paired), the plan and rules match on both devices
    after one sync, and only the device named records an item. Older
    versions sync without errors. Without Pro, no `plan` or `rule` item
    crosses.
19. **Keep Always on for** deletes, with the full purge and a tombstone,
    only Always on recordings older than the setting, never while
    recording.
20. **Your day**:
    - is Pro (paywall `your_day`) and goes through
      `ai::client::complete` (Mac);
    - is made automatically only under the automatic-notes rules;
    - is deleted (live database and backups) by any Delete or Strike of
      transcript text in any of its source recordings, and the day shows
      the "removed" line;
    - is not saved if a source changed while it was being made.
21. Quiet hours: Mac Always on pauses and resumes. iPhone and watch stop,
    with the end-of-quiet-hours notification. Today recordings are
    unaffected.
22. **Copy recording notice** puts the saved text on the clipboard (Mac
    capture bar and tray; the iPhone Record screen). The text is limited
    to 1 to 280 characters.
23. The indicator is visible while anything records: the red menu bar
    icon on the Mac, the Live Activity on iPhone, the recording screen on
    the watch.
24. No log line added by this feature contains a title, an attendee, a
    notebook name or transcript text (log-capture tests).
25. These all pass:
    - `cargo test --lib` and `cargo test --lib --features mas`
    - `npx tsc --noEmit` and the vitest suite
    - `NoFrictionTests` and `NoFrictionWatchTests`
    - `python3 scripts/check-ai-provider-policy.py`
    - both Mac flavors build

## 18. CEO review (/plan-ceo-review, SCOPE EXPANSION, 2026-12-03)

Mode: **SCOPE EXPANSION** (D2 B). Approach: **B** (D1). There were seven
expansion proposals, and all seven were accepted (E1–E7). The CEO plan,
with the questions Casey answered, is at
`~/.gstack/projects/Cpotenzone-nofriction-meetings/ceo-plans/2026-12-03-auto-recording-questions.md`.

**System audit**:

- `feat/auto-recording` had no commits of its own and was 130 commits
  behind `origin/main`. It was fast-forwarded to `64eec1d`.
- Every coordination branch is merged.
- No TODOs or FIXMEs in the files this touches bear on it, except
  `power_manager::register_sleep_wake_notifications`, a stub. This spec
  doesn't depend on it (§6.7).

**Dream state**:

```
NOW                                  THIS SPEC                                 12-MONTH IDEAL
Up next suggests; Record by itself   Today: the day's meetings picked once,    noFriction is a memory that is on
is one switch; watch sends at Stop;  recorded by themselves on the right       when you want it: every meeting and
no always-on audio                   device; Always on on every device;        conversation, kept, searchable and
                                     Your day; rules; sync of the plan         turned into notes, with no buttons
```

### 18.1 Architecture

The §6.1 diagram covers the system, with the new components and how they
connect to the existing ones.

**Coupling added**: Today and Always on run inside the Up next loop, so
one place decides every start. Whisper gains a meeting resolver.
`meeting_end` gains a forced mode and a hard-stop reason. Each is
justified by a single decision point, and none of the three is coupled
to the UI.

**Plan item state machine** (`advance`):

```
            ┌──────── merge: event left the day ────────┐
            │                                            ▼
 (new) ─▶ planned ──CAS at start──▶ recording ──stop/finish──▶ recorded
            │  │                       │
            │  └─ end−5min, not started ─▶ missed(reason)
            │                          └─ start failed ─▶ missed(start_failed)
            └─ (canceled) ◀─ event deleted/moved away (only from planned)
 Illegal: recorded/missed/canceled → planned or recording; recording → planned.
 canceled → planned only when the event comes back at a merge.
```

**Always on state machine**:

```
 off ──start(notice ok)──▶ listening ──kept segment──▶ open(conversation)
  ▲                          ▲   │                       │ 10 min silence / midnight / 3 h
  │                          │   │                       └──▶ finish ──▶ listening
  │        resume (Mac only) │   ├─ recording starts ──▶ yielded ──recording stops──▶ listening
  │                          │   └─ sleep/battery/quiet/disk ──▶ paused
  └──────── turn off (finishes the conversation) ◀── any state
 iPhone/watch: paused-by-system is stopped (= off) + a notification.
```

**Data flow with shadow paths** (the plan):

```
 EventKit ──▶ events ──▶ make_plan ──▶ tx write ──▶ today_changed / notification
   │nil: no access → CALENDAR_DENIED card (no prompt)
   │empty: no events → empty Today, no notification
   │error/timeout: keep, retry at next trigger, card says so
                         │ merge conflict: user_set wins; UNIQUE(day,event_key)
                                          │ tx fails: nothing written, last_plan_day unset → retry
```

**Rollback**: §14. Reversibility is 4/5. The tables and columns stay
after a revert and are harmless.

**Platform potential**: `recording_state::active`, `start_recording_core`,
`finish_meeting` and the meeting resolver make any future automatic start
(a Focus filter, a Shortcut, a location) a small change.

### 18.2 Error and rescue map

§11 is the complete registry: every operation, its failure, and whether
it is recoverable or fatal. There is no catch-all.

Three critical gaps were found while drafting, and the spec closes each:

1. **Today on the Mac needs the UI to start.** The UI path
   (`START_EVENT`) fails with the window closed. Fixed by
   `start_recording_core` (§6.5).
2. **Speech in Always on could be lost** if creating the conversation row
   failed. Fixed with an in-memory hold, a cap, and a pause (§11).
3. **A failed start could leave an empty meeting row.** It is now deleted
   (§11).

### 18.3 Security and threats

| Threat | Likelihood | Impact | Mitigation |
|---|---|---|---|
| Recording people without consent (Always on, automatic starts) | Med | High (legal: CA all-party) | Notices before each feature on each device (backend-enforced); "Tell people" at every start; indicators everywhere; Copy recording notice; off by default |
| Titles on lock screens, the watch face or notifications seen by others | Med | Low | No titles on the Lock Screen, watch face or complication; notifications as today |
| A synced item from a paired device starting a recording here | Low | Med | Only from the authenticated, pinned sync peer (Pro); it changes only what Today already allows; notices still required locally |
| Transcript text in logs | Low | High | Ids only; log-capture tests (criterion 24) |
| A new network path (widgets, watch, Your day) | Low | High | Policy guard checks (§10.4); Your day only through `ai::client::complete` with consent |
| An injected calendar title in an AI prompt (Your day) | Low | Low | Titles are passed as data in the existing notes prompt framing; the output is Markdown rendered as text, never HTML |
| Data left after a Delete | Low | High | Your day in the purge, audio parts silenced, retention through `delete_meeting` |

No new secrets, keys, hosts or dependencies.

### 18.4 Edge cases

The edge cases are in §5.3, §5.5, §6.6, §7.3–7.5, §8 and §11:

- a moved event, a deleted event or a declined one;
- DST and a time zone change;
- running across days;
- double-booked and back-to-back meetings;
- the owner recording when an item is due;
- a launch mid-meeting;
- no window found;
- permissions revoked;
- sleep mid-conversation;
- watch parts out of order or duplicated;
- an older iPhone or Mac;
- duplicate plans before a sync.

The list UI: with zero meetings, a "Nothing on your calendar today" line.
More than 40 shows "+N more". Toggling twice quickly is idempotent (the
patch sets a value).

### 18.5 Code quality

- **DRY**:
  - one meeting-app table (§6.6);
  - one `finish_meeting`;
  - one start core;
  - the Swift twins kept in step by shared fixtures.
- **Not over-built**:
  - no scheduler service, because the existing 5-second loop runs it;
  - no NSWorkspace sleep observer, because the clock jump is detected.
- **Method size**: `due_action` and `make_plan` are pure functions split
  by rule, each under 5 branches.

### 18.6 Tests

§13 lists every test, with the hardware checks separate.

**Flaky risk**: time. Every pure function takes `now` as a parameter, and
no test sleeps.

**The test for a Friday 2 AM ship**: criterion 7 (one start under a race)
plus the Your day purge from every Delete kind.

### 18.7 Performance

**Database**:

- The plan reads 90 days of meetings once a day (indexed `started_at`).
- The tick reads today's items (indexed `day, start_at`, at most 40 rows)
  every 5 s.

**Whisper on the Mac** runs only on detected speech: no more than a
recording uses while people talk, none in silence.

**iPhone memory**: an analyzer per conversation.

**Watch**: battery is the risk, gated by S4.

### 18.8 Observability

- **Logs**: §10.3 lines at every state change, with ids and reasons.
- **What the owner sees**:
  - The Today list shows every item's state and reason. Missed is never
    silent.
  - Settings → Apple Watch shows waiting parts.
  - Always on's card shows why it is paused.
- **A bug three weeks later** can be rebuilt from the log lines and
  `autorecord_plan_items` (states, reasons, times).

### 18.9 Deployment

- **Behind settings that are off by default** (§14). The migration is
  additive.
- **Old and new versions at once**: an old iPhone with a new watch hides
  Always on (the capability check), and an old Mac skips the new sync
  kinds.
- **Check after install** (§13.4).

### 18.10 Long-term

- **Debt**:
  - two twins of the pure logic, held together by fixtures;
  - `ambient_capture.rs` left in place, unused.
- **Path dependency**: `event_key` depends on EventKit external ids. A
  calendar without them doesn't match across devices (local calendars
  only).
- **In a year**: this file and the module docs explain each part.

### 18.11 Design and UX

**Flow**:

```
 Settings: Plan today ─▶ notice ─▶ calendar access ─▶ Today card (Record screen)
                                                        │ open: re-read, list
                                                        ├─ item: Record · Record on · Screens · Type · Notebook · rules
                                                        └─ at start: notification "Recording X — tell people" ─▶ capture bar
 Always on: card ─▶ notice ─▶ listening (meter, live lines, Type a note, Pause, Turn off)
                               └─ conversations in Recordings ▸ Always on day group ▸ Your day (Pro)
```

**States**:

| | Loading | Empty | Error | Success | Partial |
|---|---|---|---|---|---|
| Today | "Reading your calendar…" | "Nothing on your calendar today" | Calendar denied or failed (§11) | The list | Some items Missed, with reasons |
| Always on | "Starting…" | "Listening" | The paused or stopped reason | Live lines | — |
| Your day | "Making Your day…" | "No recordings this day" | §11 | The page | "Made from 12 of 15 recordings (the longest 40 are used)" only past the cap |

**Accessibility**:

- Every switch is a labeled toggle.
- The tray items can be checked.
- The Live Activity and the controls have VoiceOver labels.
- The watch rows use the Digital Crown.

**Next review**: run `/plan-design-review` on the Today card and the
Always on card in the film harness before building the UI.

### 18.12 Outside voice

Codex was tried twice and refused both models for this account
(`model_not_in_accessible_catalog`). This host has no subagent tool, so
no independent second model reviewed the spec. In its place, a
self-check of the spec's claims against the code found eight issues,
all fixed above:

1. Up next's `is_recording` would have hidden Up next during Always on.
2. `finish_meeting` must not end capture builders that Always on never
   starts.
3. The copy path: the Mac has no clipboard plugin; it uses
   `navigator.clipboard` and `NSPasteboard`.
4. The iOS notification budget: Today's cap went from 40 to 30.
5. The background refresh and Live Activity `Info.plist` keys were
   missing.
6. The intent process for the controls was not stated.
7. Watch sessions must run their clock on part time.
8. Watch `AVAudioEngine` input needs its own spike row (S0).

The cross-model check is still owed: run `/codex review` or
`/plan-eng-review` before building.

### 18.13 Implementation tasks

| Task | Priority | Effort (human / CC) | Work |
|---|---|---|---|
| T1 | P1 | 3 d / 1 h | Pure logic: `plan_due`, `make_plan`, `due_action`, `advance`, `ConversationClock`, `in_quiet_hours`, in Rust and Swift, with golden fixtures (§6.1, §13.0) |
| T2 | P1 | 1 d / 20 min | Mac schema: plan items, rules, day notes, the `meetings` columns, the EventKit `external_id` and `self_status` fields (§6.2) |
| T3 | P1 | 2 d / 45 min | `start_recording_core`, `finish_meeting`, `recording_state`, the meeting resolver (§6.5, §6.7) |
| T4 | P1 | 2 d / 45 min | The Today monitor in the Up next loop: CAS start, hard stop, forced automatic stop, Record by itself change (§6.4) |
| T5 | P1 | 2 d / 45 min | `meeting_apps.rs`, the installed list, Meeting window, the per-recording target override (§6.6) |
| T6 | P1 | 2 d / 45 min | Mac Always on: sleep, battery, disk, quiet hours, the tray icon (§6.7) |
| T7 | P1 | 2 d / 1 h | Mac UI: the Today card, tray, Settings, notices, Always on card, Your day, Open at login, Copy recording notice; the mock backend (§5, §6.8, §6.9) |
| T8 | P1 | 1 d / 30 min | Your day and its purge, live and in backups; PRO.md and the feature keys (§5.7, §10.1, §10.2) |
| T9 | P1 | 2 d / 45 min | Sync `plan` and `rule` items, the merge, and the fixtures (§9) |
| T10 | P1 | 4 d / 2 h | iPhone/iPad: Today, Always on with parts, retention, Live Activity, controls, the widget extension (§7) |
| T11 | P1 | 3 d / 1.5 h | Watch, after the S0–S5 spike: `AlwaysOnRecorder`, the contract, `AlwaysOnImporter`, the Today page, the complication (§8) |
| T12 | P1 | 0.5 d / 15 min | The policy guard checks (§10.4) and the docs in §14 |

### 18.14 Completion summary

| Area | Result |
|---|---|
| Mode | SCOPE EXPANSION |
| System audit | The branch was fast-forwarded to `64eec1d`; every coordination branch is merged; nothing in flight overlaps |
| Step 0 | Approach B; D3–D12 A; E1–E7 accepted |
| Architecture (§18.1) | 3 coupling points, each justified; 2 state machines |
| Errors (§11) | 30 failure rows; the 3 gaps found are closed |
| Security (§18.3) | 7 threats, 1 high impact (consent), mitigated |
| Edge cases (§18.4) | All mapped; none unhandled |
| Tests (§13) | Diagram produced; hardware checks listed |
| Performance (§18.7) | No issues |
| Observability (§18.8) | Every state has a reason; no silent failure |
| Deployment (§14) | Off by default; additive migration; one PR |
| Long-term (§18.10) | Reversibility 4/5; 2 debt items |
| Design (§18.11) | `/plan-design-review` recommended for the two cards |
| Not in scope | §15 (impossible) and §15.2 (Casey's decisions) |
| Outside voice | Unavailable (§18.12) |
| Unresolved decisions | 0 |

## GSTACK REVIEW REPORT

| Review | Trigger | Why | Runs | Status | Findings |
|--------|---------|-----|------|--------|----------|
| CEO Review | `/plan-ceo-review` | Scope & strategy | 1 | CLEAR | 7 proposals, 7 accepted, 0 deferred |
| Codex Review | `/codex review` | Independent 2nd opinion | 1 | UNAVAILABLE | Codex rejected the model for this account; self-check fixed 8 items |
| Eng Review | `/plan-eng-review` | Architecture & tests (required) | 0 | — | — |
| Design Review | `/plan-design-review` | UI/UX gaps | 0 | — | — |
| DX Review | `/plan-devex-review` | Developer experience gaps | 0 | — | — |

- **VERDICT:** The CEO review is cleared. An engineering review is
  required before building.

NO UNRESOLVED DECISIONS
