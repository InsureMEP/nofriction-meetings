# Today and Always on: product design audit (Fadell lens)

Date: 2026-12-04. Scope: the Today and Always on feature as merged on
`main` at `e7cc9c8` (docs/AUTO_RECORDING.md): Today (scheduled automatic
recording, per-meeting Record on and Screens), Always on, standing rules,
Mac ↔ iPhone plan sync, Your day, the iPhone Live Activity and Control
Center controls, the watch complication, quiet hours and Copy recording
notice, on the Mac (both flavors share this UI), iPhone/iPad and Apple
Watch. Read-only: nothing in product code changed.

How it was looked at:

- **Mac**: the real React UI in the film harness (`marketing/film/mac-harness`,
  mocked backend, demo data) at 1440×900, with `?today=4`, `?today=0`,
  `?alwayson=1` and `?setup=1`: the idle Record screen, a Today item opened,
  Always on listening, both notices, Settings → Recording and General,
  Recordings with an Always on day group, and the first-run screen. The
  tray, notifications and the capture bar during a Today recording come from
  source, since the harness mocks the backend.
- **iPhone**: the build from the baseline run, installed in an iPhone 17 Pro
  simulator (iOS 26.3) with `-NFResetDemo -NFSeedDemo -NFSkipOnboarding`:
  the Record tab with the Always on card. Tap automation didn't reach the
  simulator, so the notices, Today sheets, Settings, Live Activity and
  controls were judged from source (`ios/NoFriction/Today/*`,
  `ios/NoFrictionWidgets/NoFrictionWidgets.swift`).
- **Watch**: the watch build in an Apple Watch Series 11 simulator (watchOS
  26.2), idle screen. There is no paired iPhone advertising `alwaysOn1`, so
  the Always on row, the Today page and the complication were judged from
  source (`WatchRootView.swift`, `NoFrictionWatchWidgets.swift`).
- Baseline tests pass on `e7cc9c8` (`.agents/tasks/fadell-audit-auto-recording/baseline.md`).

Screenshots are in `.agents/tasks/fadell-audit-auto-recording/shots/` (main
checkout, not committed: the brief commits this document only) and are
referenced by file name.

The lens, from Tony Fadell's *Build* and his design talks:

| # | Principle | What it asks of this feature |
|---|---|---|
| P1 | Make the invisible visible | A microphone that runs by itself must always say so, in the place the user looks |
| P2 | The product is the whole journey | Discovery, first run, the notification, the Lock Screen and the watch face are the product, not just the screens |
| P3 | Every interruption is a cost | Count the notifications and sheets in a real day; each one must pay for itself |
| P4 | Defaults are decisions | Most people never change a setting; the default is what the product believes |
| P5 | Tell the story honestly | Say why before what, and never promise what a platform can't do |
| P6 | One way to do one thing | Two switches for one idea, or two buttons for one act, are a decision the product skipped |
| P7 | Sweat the details | Words, colors and icons are the same on every device, and nothing reads like a typo |
| P8 | Painkiller before vitamin | Lead with the pain the feature removes; extras appear once they have something to work on |

---

## 1. Verdict

Today is the right product: once a day the app reads the calendar, ticks
the meetings you would have ticked, records them by themselves with audio
always and screens when there is a call, and stops when they're over. The
item's "why" line ("Recorded before", "Has a call link", "Your rule"), the
Missed reasons ("Acme standup was recording"), the Meeting window fallback
line and the one-time notices with **Continue / Not now** are careful,
honest work. Always on is a strong idea held back by its presentation: on
the Mac the screen says "Ready when you are" in large type while the
microphone is on and the card says "Listening" in green, the color the
design system reserves for success. The feature is also lopsided in how it
is found. Today, the painkiller, is hidden behind a switch in Settings →
Recording → Starting and its card doesn't exist until that switch is on.
Always on, the riskier vitamin, has a permanent card on the idle Record
screen of both the Mac and the iPhone. Your day, a Pro extra, is offered on
every date heading in Recordings. Fix the state the screen tells, put Today
where people look, give the extras their moment instead of a permanent
slot, and cut the duplicate words between platforms. Then the feature
explains itself.

---

## 2. The 90-second test

**Mac** (`mac-01-idle-default.png`, `mac-02-today4.png`,
`mac-05-alwayson.png`). With Today off, a new user sees the Record button,
the privacy line and an **Always on** card ("Keeps the microphone on and
writes down every conversation on this Mac, in the background. Turn on
Always on"). Nothing on the screen says the app can record their meetings
by itself. The first-run screen's Calendar row says "Names recordings after
your events and lists who was there. Optional." (`mac-11-firstrun.png`), so
the feature isn't mentioned at the moment calendar access is given. Once
Today is on, the card is clear in seconds: four meetings, times, a switch
each, and a why line. With Always on listening, the headline still says
"Ready when you are" above a green "Listening" (`mac-05-alwayson.png`).

**iPhone** (`ios-01-record-idle.png`). The Record tab shows Up next, then
an Always on card with "Your day" in the corner and "Turn on Always on"
with the ear icon twice, then the red button. The user understands Always
on; they don't learn that Today exists (it is in Settings) or what Your day
is (a Pro page, offered before there is a day to summarize).

**Watch** (`w-01-idle.png`). The idle screen is still the best in the
product: one red button and one status line. Always on appears in the
Record flow only when the iPhone advertises it; the Today page lists the
iPhone's meetings with one switch, "On Apple Watch".

---

## 3. Findings, ranked by impact

Severity, as in docs/design/FADELL_AUDIT.md: **blocks** (a user can't get to
value, or gets the wrong idea), **hurts** (slows or confuses a real task),
**nags** (noise, a word, a pixel). Each finding names its principle, its
evidence, the concrete fix and, where the fix would change something Casey
decided, the D or E item.

### Top 10

**A-1 · Mac (and iPhone, to check) · blocks · The Record screen says it is
idle while Always on records.** Principle: P1. With Always on listening, the
Mac's headline is "Ready when you are" with a grey microphone and the
yellow Record button, and the only sign of the microphone is a small green
"Listening" inside the card further down. On the iPhone the title is
`session.meeting?.title ?? "Ready"` (`LiveView.swift:325`), and an Always
on conversation isn't the session's meeting, so the title most likely reads
"Ready" too. *Why it matters:* the one sentence a person nearby or the
owner reads says nothing is being recorded. D3 asks for a visible
indicator for the whole recording on every device. *Evidence:*
`mac-05-alwayson.png`. *Fix:* while Always on listens, the headline becomes
"Always on is listening" with the red recording dot; while it is paused,
"Always on is paused: <reason>". The Record button stays. Same on iPhone.
*Decision:* none changed; this fulfils D3.

**A-2 · Mac + iPhone · blocks · Today can't be found from the screen where
people record; Always on can.** Principles: P2, P8. `TodayCard` returns
nothing while Plan today from my calendar is off (`TodayCard.tsx`, `if
(!view.enabled) return null`), the iPhone card is the same
(`TodayViews.swift`, `if today.isEnabled`), and the only switch is
Settings → Recording → Starting. The first-run Calendar row doesn't mention
it. Meanwhile the off Always on card sits on the idle Record screen of both
platforms permanently. *Why it matters:* the feature the owner asked for
first ("check my calendar 1 time per day and see if there are meetings to
autorecord") is invisible to anyone who doesn't read Settings. *Evidence:*
`mac-01-idle-default.png`, `mac-11-firstrun.png`, `ios-01-record-idle.png`.
*Fix:* (1) the first-run Calendar row says "Names recordings after your
events and can record the meetings you pick by themselves." (2) While
Today is off and calendar access is granted, the idle Record screen shows
one quiet line in the Today card's place: "Record your meetings by
themselves? **Plan today**", which opens the Today notice; **Not now**
hides it for good. (3) The off Always on card shrinks to the same kind of
one line ("Always on: write down every conversation. **Turn on**"), also
dismissible; once dismissed it lives in Settings, the tray and Control
Center. *Decision:* none. Today stays off until turned on (§5.1) and the
notices stay (D3).

**A-3 · Mac · hurts · Always on's "Listening" is green.** Principles: P1,
P7. The card's status, its level meter and the Always on tag in Recordings
use `--accent-success` (`TodayCard.css`: `.aocard.is-listening
.tday__summary`, `.aocard__meter-fill`, `.kind-tag.is-always-on`), and the
fallback hex `#22c55e` isn't even the token (`#34d399`). DESIGN.md: "Red is
reserved for recording/destructive; green for success." The tray icon (red
dot) and the iPhone card (red dot) already treat it as recording. The Today
row switch is also green while every Settings toggle is yellow
(`mac-02-today4.png` vs `mac-07-settings-recording.png`). *Why it matters:*
green tells the owner "all good" about a microphone recording bystanders.
*Fix:* red dot and the word "Listening" in secondary text; meter neutral
white; the Always on tag neutral like the type tag; the Today switch uses
the Settings toggle style. *Decision:* none.

**A-4 · iPhone · hurts · The Today notice promises what iOS won't do.**
Principle: P5. The notice's first sentence on iPhone is the Mac's: "noFriction
will start recording the meetings you pick, by itself, when they start."
On iPhone that is true only with the app in front or under Always on
(§15.1); otherwise a notification asks for a tap, and an item not tapped
becomes "Missed · Not started: the app wasn't open". The correction is in
the smaller detail line under the text. *Why it matters:* the first Missed
meeting will feel like a bug, because the headline said otherwise.
*Evidence:* `TodayViews.swift` `TodayNoticeSheet`. *Fix:* on iPhone and
iPad the first sentence becomes "noFriction records the meetings you pick
by itself while the app is open or Always on is listening, and otherwise
asks for one tap when they start." The California sentence and "Tell
people you're recording" stay. *Decision:* D3 kept (the notice and its
reminder); the copy is §16 item 10, a spec choice.

**A-5 · iPhone (and Mac) · hurts · A day of notifications.** Principle: P3.
A normal iPhone day with Today, Always on and quiet hours on, four meetings,
the app in the background and Always on stopped overnight: "Quiet hours are
over / Tap to turn Always on back on." (7:00), "Today: 4 meetings, 3 will
record / Tap to change." (first foreground), then for each ticked meeting
"<title> is starting / Tap to record it." and, after the tap, "Recording
<title> / Tell people you're recording…". That is up to 8 notifications
before lunch, plus "Always on stopped for a call" when a call comes in.
*Why it matters:* a product that interrupts ten times a day gets its
notifications turned off, and then Today can't ask for its tap at all.
*Fix:* (1) merge the morning pair into one: "Today: 4 meetings, 3 will
record. Tap to turn Always on back on." (2) when the start came from the
owner's tap, don't post a second notification; put "Tell people you're
recording" in the tap notification's body ("Tap to record it. Tell people
you're recording.") and on the Record screen's banner. The Mac keeps one
notification per automatic start. *Decision:* D3 kept (every automatic
start still says "Tell people you're recording"; a tap start says it before
the tap); E6 kept (quiet hours still end with a prompt, merged).

**A-6 · Mac + iPhone · hurts · Two "record by itself" switches.**
Principle: P6. Settings → Recording → Starting lists **Plan today from my
calendar** and, two rows below, **Record by itself** ("Records instead of
asking, and tells you it did. Tell people you're recording.")
(`mac-07-settings-recording.png`). Since D12, Record by itself no longer
starts calendar events; it covers the routine and call apps only, and its
text doesn't say so. *Why it matters:* a user who turns on Record by itself
expecting meetings to record gets nothing for calendar meetings, and one who
has both on can't say which one started a recording. *Fix (keeps D12):*
retitle the row "Record usual notebooks and calls by itself" with the line
"Calendar meetings are recorded by Today." *Alternative (changes D12):* fold
Record by itself into Today as two more pre-tick reasons ("Your usual
notebook", "A call started") and remove the switch. *Decision:* the
alternative removes a switch D12 kept: **D12**.

**A-7 · All · hurts · Everything Always on hears is kept forever by
default.** Principle: P4. **Keep Always on for** defaults to **Forever**
(D10). On iPhone the audio goes after 7 days, but the transcript of every
conversation near the owner, including people who never knew, stays until
deleted; on the Mac the audio follows the normal Storage settings. *Why it
matters:* most owners never open this setting, so the default decides how
much of other people's speech the device holds a year from now. *Fix:*
default **90 days** for Always on conversations the owner never opened,
marked, typed a note into or used in Your day; anything touched is kept
like any recording. The setting keeps every choice, Forever included.
*Decision:* changes the default Casey chose: **D10**.

**A-8 · Mac + iPhone · hurts · Your day is sold on every day.** Principles:
P8, P3. The Mac shows **Make Your day** in yellow on every date heading in
Recordings, including days with a single class recording
(`mac-09-recordings-alwayson.png`: Today, Yesterday, Dec 1, Nov 30, Nov 29).
The iPhone shows **Your day** on the Always on card on the Record screen
even when Always on is off and the user isn't Pro (`ios-01-record-idle.png`).
*Why it matters:* a Pro button repeated down a list reads as an ad, and a
one-recording day has nothing for Your day to add to that recording's
notes. *Fix:* show Make Your day only on days with two or more recordings or
any Always on conversation; on the iPhone card, show Your day only once
today has a conversation. The Always on notebook page keeps its list.
*Decision:* moves where E3 appears (§5.7 says "on each day's group in
Recordings"): **E3**.

**A-9 · Watch · hurts · The Today page's one switch hides two answers.**
Principles: P1, P6. Each meeting has a single toggle, **On Apple Watch**.
Off looks the same whether the iPhone will record it or nothing will
(record off), and a missed meeting says only "Missed" (`TodayPageView`).
*Why it matters:* on the wrist the user can't tell whether the 10:00 is
covered. *Fix:* under each title, the plan's line: "Records on iPhone",
"Not recording" or "Missed: <reason>" (add `reason` to the `todayPlan`
context rows, which already carry `state`); keep the switch for items that
record. *Decision:* none (D6 and §8.5 unchanged).

**A-10 · Mac · hurts · A Today item opens into a form with six links.**
Principles: P6, P7. The title opens the item with no chevron or other sign
that it opens, and the panel stacks Screens (segmented), Type (select),
Notebook (text field) and up to six yellow links: Always record this
series, Never record this series, Always record meetings with Maya Chen,
with Jordan Lee, with Dana Okafor, and with a call link
(`mac-03-today4-open.png`). On a 900-pt window the panel opens below the
fold. *Why it matters:* the common acts (switch it off, change Screens) are
lost among rule-making the user does once a month. *Fix:* a chevron on the
row; Screens and Type in the open panel; the rules as one **Always record…**
menu (this series, each person, meetings with a call link) and **Never
record this series** as its last item; scroll the opened item into view.
*Decision:* E1 kept (every rule is still one click away).

### 11–23

**A-11 · Mac · hurts · Pause and Turn off do nearly the same thing.**
Principle: P6. The listening card has **Pause** and **Turn off** side by side
(`mac-05-alwayson.png`). Pause has no end: it waits for Resume, unlike the
automatic pauses (sleep, battery, quiet hours, disk), which resume by
themselves. A paused Always on looks "on" in Settings and the tray. *Fix:*
**Pause for 1 hour** (resumes by itself, with the time shown: "Paused until
11:20"), or cut Pause and keep Turn off. *Decision:* none (D8 defines the
automatic pauses only).

**A-12 · Mac · hurts · Open at login, the hinge of D4, is alone on its own
page.** Principles: P2, P4. "Turning on the Mac turns on the app" depends on
**Open at login**, which is off (D4) and sits by itself in Settings →
General under a duplicated "General / General" heading
(`mac-10-settings-general.png`). Neither the Today notice nor the Always on
notice mentions it. *Fix:* after **Continue** on either notice, one
checkbox: "Also open noFriction when I log in" (unchecked, so the D4
default stands); move the row to Recording → Starting and remove the
General page. *Decision:* D4 kept; turning it on by default would change
**D4**.

**A-13 · Mac · hurts · Copy recording notice isn't there at the moment it
is needed.** Principles: P2, P3. The automatic start notification says
"Tell people you're recording." and offers only "Click to open noFriction."
The copy button is in the capture bar and the tray (§5.6), which the user
has to go and find while the call starts. *Fix:* a **Copy recording notice**
action on the Mac start notification; on iPhone, a foreground action on the
start and tap notifications that opens the app and copies. *Decision:* E7
kept and extended.

**A-14 · iPhone · hurts · With "Listen on Apple Watch", the iPhone can't
say whether the watch is listening.** Principle: P1. The card shows the same
instruction in every case: "Turn it on on your Apple Watch: open noFriction
and tap Always on. This iPhone writes down what it hears, a few minutes
behind." (`AlwaysOnViews.swift`). *Fix:* show the watch's state from the
last part received or the watch's context ("Apple Watch: listening since
9:14", "Apple Watch: off since 10:02 (a call)"), and the instruction only
when it is off. *Decision:* none (D9, §15 unchanged).

**A-15 · Mac · nags · Card order differs by platform.** Principle: P7. The
Mac's idle screen puts Always on above Today (`RecordView.tsx` 121–122); the
iPhone puts Today above Always on (`LiveView.swift` 92–93). *Fix:* Today
first on both: it is today's work, Always on is a mode.

**A-16 · Mac + iPhone · nags · The Always on card says its name twice.**
Principle: P7. Header "Always on", button "Turn on Always on"; on iPhone
each has its own ear icon (`ios-01-record-idle.png`). Control Center and
Settings already treat Always on as a switch. *Fix:* one row, "Always on",
with a switch and the one-line description (or the A-2 line).

**A-17 · iPhone · nags · The Always on Live Activity counts the hours and
can't mark.** Principles: P1, P7. It shows "Always on · listening" with a
timer from when it was turned on (by evening, "9:42:10"), and its only
button, **Turn off**, uses `ear.trianglebadge.exclamationmark`, a warning
icon for a routine act. The watch's Always on screen has **Mark**; the
iPhone's Live Activity doesn't. *Fix:* show "Listening" and the current
conversation's minutes (or nothing between conversations); add **Mark**
(`MarkMomentIntent`, as for recordings); use `ear.slash` for Turn off.
*Decision:* E4 kept.

**A-18 · Watch · nags · The complication reads like a typo, and its tap is
unverified.** Principle: P7. Inline: "Always on off"; corner: "● On" with a
text bullet. *Fix:* "Always on: Off" / "Always on: On" and an SF Symbol for
the dot. Separately, the watch app declares no `CFBundleURLTypes`, and
`simctl openurl nofriction-watch://always-on` failed with -10814 (no app
for the scheme). A complication's `widgetURL` may still reach the app's
`onOpenURL` on watchOS, so add "tap the complication with Always on off: the
start confirmation opens" to the LAUNCH_CHECKLIST device rows. *Decision:*
E5 kept.

**A-19 · Mac + iPhone · nags · The same states have different words on each
platform.** Principle: P7. "You picked it" (Mac) / "You picked" (iPhone);
"Missed: <reason>" / "Missed · <reason>"; "Nothing on your calendar today" /
"No meetings on your calendar today."; yielded: "A recording has the
microphone. Always on listens again when it stops." (Mac) / "Paused while
this recording runs. It carries on after." (iPhone); Control Center
"Listening / Off" / card "Turn on Always on". *Fix:* one set (§5).

**A-20 · Mac · nags · "4 meetings, 2 will record" counts the one already
recording.** Principle: P7. `todaySummary` counts `recording` as "will
record" (`mac-02-today4.png`: one recording now, one planned). *Fix:* "4
meetings · 1 recording now · 1 to go".

**A-21 · Mac · nags · Settings → Recording shows rows for features that are
off, and one line can end in "..".** Principle: P7. Rules, Quiet hours and
Keep Always on for show while Today or Always on is off
(`mac-08-today-notice.png`, Today off with Rules below); the iPhone already
hides Rules. With no meeting apps, `meetingAppsLine` returns "No meeting
apps found on this Mac." and the row appends ". Meeting window screens follow
these apps." (`TodaySettings.tsx`, `todayLogic.ts`). *Fix:* show each
section's details only while its switch is on; drop the trailing period in
`meetingAppsLine`.

**A-22 · Mac · nags · A rule made from a meeting has no undo.** Principle:
P7. "Always recorded from now on. Rules are in Settings → Recording." The
only way back is the Settings list. The app already has a 5-second undo
for deleted words. *Fix:* **Undo** on that line for 5 seconds.

**A-23 · iPhone · nags · "All" on the Today card.** Principle: P7. The card
shows the next three meetings and a bare **All** link. *Fix:* "All 6" (the
count), or "See all" when the list is longer than three.

---

## 4. Cut list

| Cut | Platform | User-facing reason |
|---|---|---|
| The permanent off Always on card on the idle Record screen (keep a one-line, dismissible offer) | Mac, iPhone | "I said no once. Don't ask me every time I record." |
| **Make Your day** on single-recording days | Mac | "It's one class. Its notes are the day." |
| **Your day** on the Always on card before there is a conversation | iPhone | "There's nothing to summarize yet." |
| **Pause** without an end (or keep it as Pause for 1 hour) | Mac | "Pause or off? I can't tell the difference." |
| The separate "Recording <title>" notification after a tap start | iPhone | "I just tapped it. I know." |
| The separate "Quiet hours are over" notification (merge into the day's plan) | iPhone, Watch | "Two notifications at 7 AM from the same app." |
| Settings → General as a page for one row | Mac | "A whole page for one switch." |
| Six stacked rule links in a Today item (one menu instead) | Mac | "I opened it to turn screens off." |
| Green for listening and for the Record switch | Mac | "Green means it's fine. It's recording." |

---

## 5. Vocabulary table

The feature's own words (DESIGN.md vocabulary, AUTO_RECORDING.md §4) hold
up: Today, Record, Record on, Screens, Always on, Your day, Quiet hours,
Copy recording notice are used consistently, and none of Schedule, Agenda,
Ambient or Listening mode appears. The drift is in the state lines.

| Concept | Mac | iPhone | Watch | Live Activity / Control Center | Keep |
|---|---|---|---|---|---|
| Why it is on | You picked it | You picked | — | — | **You picked it** |
| Missed | Missed: <reason> | Missed · <reason> | Missed | — | **Missed: <reason>** |
| Empty day | Nothing on your calendar today | No meetings on your calendar today. | Today's meetings from noFriction on your iPhone show here. | — | **Nothing on your calendar today** |
| Always on yielded | A recording has the microphone. Always on listens again when it stops. | Paused while this recording runs. It carries on after. | — | — | **Paused while <title> records. Listens again after.** |
| Always on running | Listening (green) | Listening · a conversation is being written down | Always on · listening | Always on · listening / Listening | **Listening** (red dot) |
| Turning it on | Turn on Always on | Turn on Always on | Turn on Always on | Always on (toggle) | **Always on** (a switch) |
| The other device | Records on iPhone / your Mac | Records on your Mac; Usually recorded on your Mac | Recording on iPhone | — | **Records on <device>** |
| Recorded by Today | Recorded by itself (Today) | Recorded · open it in Recordings | Recorded | — | **Recorded by itself (Today)** in the detail; **Recorded** in the list |
| Today summary | 4 meetings, 2 will record | (none) | — | — | **4 meetings · 1 recording now · 1 to go** |

---

## 6. Flow maps

### A. Turning Today on (Mac)

**Today:** gear (1) → Recording (2) → Plan today from my calendar (3) →
Continue (4) → calendar system prompt if never asked (5) → close Settings
(6) → the Today card. Open at login: gear → General → switch (3 more).
*Found only by someone who reads Settings.*

**Proposed:** the Today line on the idle Record screen (1) → Continue, with
"Also open noFriction when I log in" (2) → calendar prompt if never asked
(3) → the card fills in place. *3 clicks, from the screen where people
record.*

### B. A meeting Today records (iPhone, app in the background, Always on off)

**Today:** "<title> is starting / Tap to record it." (1 tap) → app opens and
records → "Recording <title> / Tell people you're recording." → Live
Activity. *1 tap, 2 notifications.*

**Proposed:** "<title> is starting / Tap to record it. Tell people you're
recording." (1 tap) → records → Live Activity. *1 tap, 1 notification.*

### C. Turning Always on back on after quiet hours (iPhone)

**Today:** "Quiet hours are over / Tap to turn Always on back on." (1) and,
later, "Today: 4 meetings, 3 will record / Tap to change." *2
notifications.*

**Proposed:** "Today: 4 meetings, 3 will record. Tap to turn Always on back
on." (1). *1 notification.*

---

## 7. Counts (before)

| Measure | Mac | iPhone | Watch |
|---|---|---|---|
| Clicks from the Record screen to turning on Today | 6 (via Settings) | 5 (Settings tab → Recording section → switch → Continue → system prompts) | n/a (follows the iPhone) |
| Cards on the idle Record screen (Today on, Always on off) | 3 (privacy line, Always on, Today) + Up next | 3 (Up next, Today, Always on) + privacy line | — |
| Places that offer Your day | every date heading in Recordings + Always on notebook page | Always on card + day groups + Always on notebook page | — |
| Notifications on a 4-meeting day (app in background, Always on stopped overnight) | 1 plan + 4 starts = 5 | 1 quiet hours + 1 plan + 4 × 2 = 10 | up to 4 (one per watch meeting) + 1 quiet hours |
| Links in an opened Today item | up to 6 rule links + 4 fields | 4 rule buttons + 1 per attendee | 1 switch |
| Switches that start recordings by themselves | 2 (Plan today, Record by itself) | 2 | — |
| Colors for "Always on is listening" | green (card), red (tray) | red | system |

---

## 8. What not to touch

- **The why line on every Today item** ("Recorded before", "Has a call
  link", "Your rule", "You declined"). It answers the one question an
  automatic tick raises, in three words.
- **Missed with its reason** ("Missed: Acme standup was recording", "The
  Mac was asleep", "Download the speech model" with the download link).
  Failure states that say what happened and what to do.
- **The notices.** Continue / Not now, never Allow; the California sentence;
  the backend refusing to turn either feature on until its notice was
  accepted on that device, so no tray item, control, intent or sync path
  skips it (D3, §12).
- **"Tell people you're recording" on every automatic start**, and Copy
  recording notice with editable text (D3, E7). Keep both; A-13 only moves
  the copy button to where the reminder is.
- **No titles on the Lock Screen, the Dynamic Island, the watch face or the
  complication** (§16 item 4). Right for a device others can see.
- **The Always on day group in Recordings**: "Always on · 4 conversations ·
  1 h 3 min", collapsed, under the day's meetings
  (`mac-09-recordings-alwayson.png`). A day of conversations doesn't push
  the meetings off the screen.
- **Nothing stored while nobody speaks**, conversations split on 10 minutes
  of quiet, and Delete and Strike unchanged for every Always on
  conversation and Your day.
- **Screens defaults (D7)**: Meeting window when there is a call link, None
  otherwise; "Screens are off: Screen Recording isn't allowed" with no
  system prompt; the Meeting window fallback line.
- **A switch you set by hand always wins** over rules and merges. The rules
  section says it in one sentence.
- **The watch.** One red button, Discreet for Always on (tap anywhere to
  mark, hold for the controls), and a two-step Turn off.

---

## 9. Findings that touch Casey's decisions

| Finding | Decision | What the fix changes | The option that keeps the decision |
|---|---|---|---|
| A-6 Two "record by itself" switches | **D12** | The alternative fix removes Record by itself and folds the routine and call apps into Today's pre-ticks | The primary fix: rename the row and say "Calendar meetings are recorded by Today" |
| A-7 Forever by default | **D10** | Default 90 days for Always on conversations never opened, marked, noted or used in Your day | Keep Forever; show "Kept forever. Change in Settings" once in the Always on notice |
| A-8 Your day on every day | **E3** | Make Your day only on days with 2+ recordings or any Always on conversation; the iPhone card shows it only once today has a conversation | Keep every day, but as a quiet grey link instead of yellow |
| A-5 A day of notifications | D3, E6 (kept) | Merges notifications; every automatic start still says "Tell people you're recording" | — |
| A-12 Open at login | D4 (kept) | Offered after Continue, unchecked; only defaulting it on would change D4 | — |
| A-4 iPhone notice copy | D3 (kept), §16 item 10 | Wording only | — |
| A-10, A-13, A-17, A-18 | E1, E7, E4, E5 (kept) | Presentation and small additions; nothing removed | — |

---

## 10. Not checked here

- iPhone screens beyond the Record tab, the Live Activity, the Control
  Center controls and every notification were read from source: tap
  automation didn't reach the simulator.
- The watch's Always on screens, Today page and complication need a paired
  iPhone that advertises `alwaysOn1`; read from source. The complication tap
  (A-18) belongs on the device checklist.
- The Mac tray, notifications and the capture bar during a Today recording
  were read from source; the harness mocks the backend and doesn't put the
  app into a Today recording.
- The hardware rows in docs/LAUNCH_CHECKLIST.md ("Today and Always on:
  pre-release checks on real devices") are all still open; nothing here
  replaces them.
