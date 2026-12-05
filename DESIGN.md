# noFriction — Design System

**Version:** 1.5.0  
**Last Updated:** 2026-11-18

> v1.5.0 (owner, 2026-11-18: "The point is rewind, so show me the content,
> don't lock it in a giant ass screen"): the content keeps the page. A
> ten-person calendar event had filled a recording's page with its attendee
> card and left Rewind a strip. See "The content keeps the page" below.

> v1.4.0 (owner decisions, 2026-11-13): the typeface is the system face
> (Inter was named but never bundled), and the 44px target rule is for
> iPhone and iPad; the Mac keeps desktop control sizes.

> v1.3.0 (v2, after `docs/design/FADELL_V2.md`): typed notes, Up next and
> the notebook's page. No new top-level view and no new noun.

> v1.2.0 (the Ive pass, after `docs/design/FADELL_AUDIT.md`): one window
> with Record · Recordings · Chat, sentence case everywhere, one vocabulary.
> The hazard-yellow palette and Inter stay.

> v1.1.0 records the design system the app actually ships: the hazard-yellow
> "command center" brand implemented in `src/App.css`. The previous indigo
> palette documented here was never what the app rendered.

---

## Color System

### Semantic Tokens (use these, not raw hex)

```css
:root {
  /* ─── Brand: hazard yellow on matte black ─── */
  --hazard-yellow: #facc15;     /* Primary accent — actions, active nav, focus */
  --hazard-yellow-dim: rgba(250, 204, 21, 0.5);
  --accent-primary: var(--hazard-yellow);

  /* ─── Background ─── */
  --bg-main: #050505;           /* Main app background */
  --bg-card: #0d0d0d;           /* Cards, panels */
  --matte-black: #0a0a0a;
  --tactical-gray: #171717;     /* Hover states, wells */

  /* ─── Text ─── */
  --text-primary: #f5f5f5;      /* Headings, primary content */
  --text-secondary: #a3a3a3;    /* Body text, descriptions */

  /* ─── Status ─── */
  --accent-success: #34d399;    /* Success */
  --accent-warning: var(--hazard-yellow);
  --accent-danger: #ef4444;     /* Errors, destructive, recording pulse */

  /* ─── Border ─── */
  --border-color: #262626;
  --hud-border: 1px solid #262626;
  --hud-border-bright: 1px solid #404040;
}
```

### Usage Rules
- Never use raw hex values in components. Always reference `var(--token)`.
- One accent: hazard yellow. Red is reserved for recording/destructive; green for success. No purple/indigo anywhere (AI-slop signal; legacy `--accent-purple` is aliased to yellow for backward compatibility only).
- Background hierarchy: `--bg-main` (darkest) → `--bg-card` → `--tactical-gray` (lightest).

---

## Iconography

- **Never use emoji as UI icons.** Emoji render inconsistently across
  platforms and can't follow color tokens. Use the inline SVG stroke set in
  `src/components/icons.tsx` (24×24 viewBox, `currentColor`, round caps).
- Nav/control icons: 14–17px. Empty-state/hero icons: 40–48px at
  `strokeWidth={1.5}`.
- Add new icons to `icons.tsx`; don't inline one-off SVGs in components.

---

## Typography

```css
:root {
  /* ─── Font Family ─── */
  --font-primary: -apple-system, BlinkMacSystemFont, sans-serif;  /* the system face */
  --font-mono: ui-monospace, 'SF Mono', Menlo, monospace;  /* the system's mono face */

  /* ─── Font Sizes ─── */
  --text-xs: 0.6875rem;    /* 11px — timestamps, badges */
  --text-sm: 0.8125rem;    /* 13px — secondary text, captions */
  --text-base: 0.875rem;   /* 14px — body text (desktop-optimized) */
  --text-md: 1rem;         /* 16px — prominent body, labels */
  --text-lg: 1.125rem;     /* 18px — section headers */
  --text-xl: 1.5rem;       /* 24px — page titles */
  --text-2xl: 2rem;        /* 32px — hero text (rare) */

  /* ─── Font Weights ─── */
  --weight-regular: 400;
  --weight-medium: 500;
  --weight-semibold: 600;
  --weight-bold: 700;

  /* ─── Line Heights ─── */
  --leading-tight: 1.25;
  --leading-normal: 1.5;
  --leading-relaxed: 1.75;
}
```

### Rules
- **One typeface.** `body` uses `--ds-font-primary`, and `button`, `input`,
  `select` and `textarea` inherit it (`src/App.css`); a control never keeps
  the browser's control font. It is the system face (owner decision
  2026-11-13): the app bundles no font, so it looks the same on every Mac.
  Don't name a face the app doesn't ship. Times, code and exact wording use
  the system's mono face through `--ds-font-mono` (`ui-monospace`, SF Mono
  on a Mac); no rule names a mono font of its own. Until 2026-11-14 the
  rules named JetBrains Mono, which the app never bundled: it showed only
  on Macs that happened to have it.
- **Sentence case everywhere.** No `text-transform: uppercase`, no tracked
  all-caps labels. Caps read as a dashboard; this is a notebook.
- Body text is 14px (`--text-base`), not 16px. This is a desktop app, not a website.
- Never go below 11px (`--text-xs`).
- Headings: `--weight-semibold`. Body: `--weight-regular`. Labels: `--weight-medium`.

---

## Spacing Scale

```css
:root {
  --space-1: 0.25rem;   /* 4px */
  --space-2: 0.5rem;    /* 8px */
  --space-3: 0.75rem;   /* 12px */
  --space-4: 1rem;      /* 16px */
  --space-5: 1.25rem;   /* 20px */
  --space-6: 1.5rem;    /* 24px */
  --space-8: 2rem;      /* 32px */
  --space-10: 2.5rem;   /* 40px */
  --space-12: 3rem;     /* 48px */
}
```

---

## Border Radius

```css
:root {
  --radius-sm: 4px;      /* Buttons, inputs */
  --radius-md: 8px;      /* Cards, panels */
  --radius-lg: 12px;     /* Modals, large containers */
  --radius-xl: 16px;     /* Feature cards */
  --radius-full: 9999px; /* Badges, avatars */
}
```

---

## Shadows

```css
:root {
  --shadow-sm: 0 1px 2px rgba(0, 0, 0, 0.3);
  --shadow-md: 0 4px 12px rgba(0, 0, 0, 0.4);
  --shadow-lg: 0 8px 24px rgba(0, 0, 0, 0.5);
  --shadow-glow: 0 0 20px rgba(99, 102, 241, 0.15); /* Accent glow */
}
```

---

## Animation

```css
:root {
  --transition-fast: 120ms ease;
  --transition-base: 200ms ease;
  --transition-slow: 350ms ease;
  --transition-spring: 500ms cubic-bezier(0.34, 1.56, 0.64, 1);
}
```

### Rules
- Hover states: `--transition-fast`.
- Panel transitions: `--transition-base`.
- Modal open/close: `--transition-slow`.
- Micro-interactions (recording pulse): `--transition-spring`.
- Never use `transition: all`. Always specify the property.

---

## Component Patterns

### Buttons
- **Primary:** `--accent-primary` background, `--text-primary` text
- **Secondary:** `--bg-tertiary` background, `--text-secondary` text
- **Danger:** `--accent-danger` background
- **Ghost:** transparent background, `--text-secondary` text, visible on hover
- All buttons: `--radius-sm`, `--space-2` vertical padding, `--space-4` horizontal

### Cards
- Background: `--bg-secondary`
- Border: `--border-subtle`
- Border radius: `--radius-md`
- Padding: `--space-4`
- Hover: `--border-default` + `--shadow-sm`

### Empty States
Every feature MUST have an empty state that includes:
1. An icon or illustration (not an emoji)
2. A descriptive headline ("No meetings recorded yet")
3. A supporting sentence ("Record your first meeting to see transcripts, insights, and summaries here.")
4. A primary action button ("Start Recording")

### Error States
Every async operation MUST have an error state that includes:
1. Error icon
2. What went wrong (plain language, not error codes)
3. A recovery action ("Retry" / "Check Settings" / "Contact Support")
4. The raw error in a collapsible detail section (for debugging)

---

## Navigation Model

### Four views (top bar)
| View | Purpose |
|------|---------|
| **Record** (⌘1) | Idle: a title, the privacy promise, one Record button; when something is starting, one **Up next** card whose button has the answer on it (**Record BIO 101**) and the plain button becomes **Record something else**. Recording: the capture bar (time left, Mark, Capture screen), the live transcript with the notes you type into it (one field under it: **Type a note**), the screens. No AI runs here. |
| **Recordings** (⌘2) | One search field (⌘K), Notebook chips, the list by day; the open recording's title block and **Rewind · Notes · Links · Review guide**. Picking a Notebook chip opens the notebook's page beside the list: **Due / Action items / To-dos**, the ✎ marks and questions, **Review everything**, **Record** and **Ask**. After Stop the recording opens on **Notes**, which starts with **What you wrote**. |
| **Lessons** (⌘3) | The local library of lesson sets (non-empty on first run: the built-in Stoichiometry course), **Import a lesson…**, and **Make lesson** (a Class recording → a lesson, with your AI; also on a Class recording in Recordings). A course opens to its lessons, mastery dashboard, final exam and certificate. Taking a lesson is fully offline and free. |
| **Chat** (⌘4) | Ask your recordings, scoped to all, a notebook, a topic or one recording, with citations. |

Right side of the bar: **Stop** while recording, and the Settings gear.
Settings has six sections: Recording, Transcription, AI, Sync, Subscription
(`mas` only), About. Help is one document, `docs/USER_GUIDE.md`.

### Rules
- Four primary views (expanded from three for Lessons — owner-decision D1,
  `.agents/tasks/lessons-stoichiometry/owner-decisions.md`: *"gets it own
  tab."*). Interactive education is a distinct noun with its own lifecycle
  (browse → take → master → review → exam → certificate), so it earns a
  first-class slot exactly as Chat did rather than hiding under Recordings.
  Nothing else goes under a MORE menu; if it can't earn a place in the four
  views or Settings, it is cut.
- One control per act: one Record, one Stop, one search, one Delete with
  Undo, one Strike from the record.
- One suggestion at a time: Up next shows a single card (calendar, then
  the user's routine, then a call), never a list, and nothing is offered
  that needs setting up first.
- A note is a mark the user typed: stored beside the marks, shown where it
  was written, never in the Marks list and never a fourth mark kind.
- Banners live in the one slot under the top bar, never over it.
- **The content keeps the page.** On an open recording, everything above
  the tabs is one title block of fixed height: the title, when, and one row
  of chips (type, notebook, who was in it). Anything whose size depends on
  the data (people on the invite, links, tags, notes from the calendar) is
  a chip that opens over the page, never a block in the page's flow. A
  recording with ten attendees and one with none have the same room for
  Rewind. Check a change to this screen with a big invite and many
  notebooks (`?people=10` in the mock harness), not with the demo's three.
- In a small window the content shrinks last: the list narrows (340 to
  240 px), the transcript takes a third of the pane, the strip of screens
  gets shorter, and only then does the screen.
- The screen in Rewind sits on the page's surface, not on black: bars
  above and below a wide screen must not read as a box.
- The transcript starts with what was said: no instruction sentence and no
  boxed control above the first line, and no placeholder ("Speaker") where
  a name isn't known. Gestures are learned by trying; the list's label
  carries them for screen readers.
- A list of people is names. A row's actions (Find, Paste link) show on
  the row you are on, by pointer or keyboard.
- Yellow is for the one next step. Once the thing exists (notes made), its
  "again" button is an ordinary button. Labels (topics, where a link came
  from) are neutral, never a colour of their own.
- Text that is read (notes) is a column of about 780 px, not the window's
  width.
- A row of chips never shrinks its chips to fit: a name is read whole or
  not at all. The row scrolls sideways and fades where it continues.
- Scrollbars are dark and thin (`src/App.css`, "SCROLLBARS"); never the
  system's light thumb on the matte page.
- The menu bar, tray and window use the same words.

## Vocabulary

| Concept | Say | Never |
|---------|-----|-------|
| The thing you made | recording | meeting (in UI), capture, session, file |
| Start / stop | Record / Stop | Start capture, Stop now |
| The list | Recordings | Rewind (as a tab), Knowledge Base |
| The timeline inside a recording | Rewind | |
| AI notes | Notes; verbs **Make notes** / **Make again** | Summarize, Generate, Regenerate, AI notes |
| Marks | **Mark** (verb), **Marks** (list) | Markers, marked moments |
| Grouping | Notebook | class, course, tag |
| Type | Meeting · Class · Personal | |
| Review material | Review guide (Study guide for a Class) | Study (for every type) |
| Screens (Mac) / Photos (iOS) | Capture screen | Snap |
| AI | AI (section), endpoint (the URL), connection (saved) | AI Engine, provider (in UI) |
| What the user types while recording | a note; the field says **Type a note** | jot, comment, annotation |
| Their lines in the Notes view | **What you wrote** | My notes, user notes |
| The suggestion to record | **Up next**; button **Record \<name\>**; the other button **Record something else** | Smart start, Auto-detect, Suggested |
| Declining it | **Not now** | Dismiss, Snooze |
| A notebook's page | the notebook's name; sections **Due** (class) / **Action items** (meeting) / **To-dos** (personal), **On the test and questions** / **Follow ups and questions** / **To remember and questions**, **Review everything** | Dashboard, Course home, Hub |
| The settings | **Remind me when something starts**, **Record usual notebooks and calls by itself** (called Record by itself in prose; calendar meetings are recorded by **Today**), **Make notes automatically** | Auto-detect, Ambient, Smart |
| A unit of study | lesson | module, chapter |
| A course | lesson set / course | class (that is a recording type) |
| Make one from a recording | **Make lesson** (verb and button, Lessons and a Class recording in Recordings; owner decision 2026-10-10); **Make again** to replace it | Generate |
| Add someone else's lesson | **Import a lesson…** | Download, Install |
| Settings / Help | Settings, Help | System, Overlay, Admin Console, Docs |
| The day's list (docs/AUTO_RECORDING.md §4) | **Today** | Schedule, Agenda, Autopilot |
| Turning it on | Settings → Recording → Starting → **Plan today from my calendar** | Auto-record, Smart record |
| A meeting's switch | **Record** | Auto, Arm |
| Which device | **Record on**: **This Mac** · **iPhone** · **Apple Watch** | Device target |
| Screens choice | **Screens**: **None** · **Whole screen** · **Meeting window** | Capture mode, Screen recording |
| Why it is ticked | "Recorded before", "Has a call link", "Your rule", "You picked it" (and "You declined") | |
| Always-on audio | **Always on** (setting, card, notebook name) | Ambient, Passive, Listening mode |
| A rule | **Always record** / **Never record** + "this series", "meetings with \<name\>", "meetings with a call link" | Policy, Filter |
| End-of-day notes | **Your day**; buttons **Make Your day** / **Make again** | Daily digest, Recap |
| Quiet hours | **Quiet hours** | Do not disturb |
| The notice | **Copy recording notice**; the first-time notices' buttons **Continue** / **Not now** | Allow |
| Logging in | Settings → General → **Open at login** | Launch at startup |

Note: the 3.8.0 preview button said *Generate* (owner-decision D2, verbatim
*"generate button"*). Since the feature shipped (owner decision 2026-10-10) the
button says **Make lesson**, matching *Make notes* and *Make review guide*;
"Generate" is no longer a label anywhere.

---

## Accessibility Requirements

- **Keyboard navigation:** Every interactive element is focusable and operable via keyboard.
- **Focus indicators:** Visible focus ring (2px `--accent-primary`, 2px offset).
- **Color contrast:** Minimum 4.5:1 for body text, 3:1 for large text.
- **Targets:** iPhone and iPad: at least 44pt. Mac: desktop control sizes
  (top-bar tabs 30px, buttons 32–40px, switches 42×24); the 44px rule is
  not for the pointer (owner decision 2026-11-13). A small mark still pads
  its hit area: the tick beside an item is a 20px box with a 44px target
  (`src/components/ItemCheck.css`).
- **Screen readers:** Semantic HTML + ARIA landmarks for all major regions.
- **Motion:** Respect `prefers-reduced-motion`. Disable animations when set.
