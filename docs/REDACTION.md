# Editing and "Strike from the record": shared spec (Mac + iOS)

Users can remove words and screens from a meeting. There are two actions:

| | **Delete** | **Strike from the record** |
|---|---|---|
| Use for | Fixing mistakes, junk, false starts | Content that must not exist anywhere: confidential, legal, personal |
| Content | Removed everywhere (below) | Removed everywhere (below) |
| Trace left | None; the transcript closes up | A visible marker: **"Stricken from the record"**, with the meeting time it covered and when it was stricken |
| Undo | 5-second "Undo" toast, then permanent | **No undo.** A confirmation names exactly what will be destroyed |
| Optional note | — | A short reason (e.g. "privileged"). The marker shows it. It must not contain the removed content |

The marker records **that** something was removed, **where** (meeting time /
position), **when**, and an optional reason. It never records **what**. There
is no hidden copy, no "reveal", and no admin override.

## What the user can select

- **Words**: any run of words inside one transcript line, or one or more whole
  lines. Word selection uses tappable/clickable word tokens, which is reliable
  on both platforms and maps cleanly to character offsets. A drag-select of
  the text is a bonus on the Mac. On the Mac the word picker opens by
  double-clicking a line (or **Edit words**); Esc or **Done** closes it.
- **Transcript lines** (Mac): the same selection as screens. A click selects
  a line (and shows that moment), Shift-click selects every line from the
  last clicked one, ⌘-click adds or removes one, ⌘A selects all while the
  transcript has focus, plus **Select all**, **From here to the end** and
  **Last N minutes**. Delete/Backspace deletes the selection (with the undo
  toast), Esc clears it. A line holding only strike markers can't be
  selected (nothing in it is left to remove).
- **Screens**: one screenshot/photo/frame, or several selected in the
  timeline/gallery. On the Mac: click views a screen, ⌘-click toggles one,
  Shift-click selects every screen from the last clicked (or the one being
  viewed) to this one, ⌘A selects all while the screen strip has focus,
  plus **Select all**, **From here to the end** and **Last N minutes**. The
  selection bar shows the exact count and span ("5 screens · 10:41–10:53"),
  and that count is computed from the same list of ids that is sent.
  Delete/Backspace in the strip deletes the selection (with the undo toast).
- **A block of time** (Mac): "delete everything from 10:41 to 10:53", from a
  screen selection or typed start/end times. See [Time ranges](#time-ranges).
- Actions appear in a context menu / toolbar: **Delete** · **Strike from the record…**

### Linked selection (Mac)

Screens and transcript lines are selected together by time: deleting
screens must not leave behind what was said while they were shown. It is on
by default; the **Linked** switch in the selection bar turns it off, and the
choice is remembered (per user, in the app's local storage).

- A linked selection is a set of time spans: each run of adjacent picks
  (screens or lines) is one span, gaps inside it included. A screen's span
  runs until just before the next screen (or until its recorded end, when
  the next screen comes more than 5 s later). **Last N minutes**, **From
  here to the end** and **Select all** pick that exact span. ⌘-click on a
  highlighted item takes its time out of the selection.
- Both panes then highlight what those spans remove, by the
  [time range](#time-ranges) rules: the screens captured inside, and the
  lines inside (a line only partly inside, by its word timings, is marked as
  split). The bar says so: "17 screens · 42 lines (3 split) · 10:41–10:53 ·
  2 groups". The scrubber shows the spans.
- **Delete** is a time-range delete of every span at once, with one undo.
  It first previews the spans; if the preview would remove anything other
  than what is highlighted, the preview is shown instead of deleting.
  **Strike** shows that preview as its confirmation and leaves markers for
  each span.
- Not linked, Delete and Strike act only on the pane the user selected in,
  and the bar says "screens only" or "transcript only". Several transcript
  lines are deleted as one action (one undo toast).

## "Removed everywhere": the purge checklist

Every action, Delete or Strike, must remove the content from all of these that
exist on the platform:

1. **Transcript text.** Update the segment (or remove the line if it becomes
   empty). For Strike, splice in a marker token at that position (see Rendering).
2. **Search index.** The SQLite FTS rows must reflect the new text. The Mac
   `transcripts_fts` is an external-content FTS5 table with insert/delete
   triggers but **no update trigger**: add `transcripts_au` (delete the old row +
   insert the new one) in the migration that owns `transcripts`, and make sure
   no code path updates `transcripts.text` without it.
3. **Audio.** If the meeting has a saved recording, overwrite that time range
   with **digital silence** in place (re-encode/rewrite the file; don't just
   hide it).
   - With stored **word timings**, silence exactly those words plus 150 ms of
     padding on each side.
   - Without them, silence the **whole line's time span**. This guarantees
     removal, at the cost of extra silence around it.
   - From now on, store word timings at transcription time on both platforms:
     - iOS: `SFTranscriptionSegment` timestamps on 18–25; `SpeechTranscriber`
       audio time ranges on 26+.
     - Mac: whisper token or segment timestamps.
   - This applies to Delete and Strike alike.
4. **Screens.** Delete the image file(s) and every derived file: thumbnails,
   OCR text, extracted frames, cached previews. Delete the DB rows: frames,
   screen states, text snapshots, activity entries that quote that screen's
   text, and VLM/AI analysis of that frame.
   - Text snapshots include browser addresses captured while recording
     (`source = 'browser_url'`, DMG only; [docs/LINKS.md](LINKS.md)). They are
     loose screen text: a screen purge removes those captured while that
     screen was shown, a time range those inside it. No purge may filter
     `text_snapshots` by `source`.
   - Mac DMG flavor: if a **screen video chunk** covers that moment, blank that
     time range in the video with black frames. The order is:
     1. The database purge commits first, so the screens disappear at once
        and for good, and in the same transaction a durable job is queued
        for each covered time range (`video_blank_jobs`: times only).
     2. A background worker blanks the video afterwards, **outside** the
        app-wide redaction lock (no other edit waits on ffmpeg), with
        progress in the meeting view ("Removing from screen video… 40%").
     3. Until a job finishes, that span is **still in the screen video**.
        The meeting view says so, and a Strike marker shows "screen video
        still being blanked". If ffmpeg is missing or blanking fails, the job
        is kept, shown as a persistent warning with Retry, retried with
        backoff (30 s doubling to 1 h, then at each launch), and resumed
        after a quit or crash. Never claim the video is clean before it is.
   - Blanking re-encodes only the keyframe-bounded pieces around the range
     and stream-copies the rest (cost scales with the removed span, not the
     meeting); a chunk whose codec configuration can't be matched is
     re-encoded whole instead. The result is verified (same frame count and
     length, black inside the range) before it replaces the chunk.
   - Blanked ranges are recorded per chunk (`blanked.json`, times only) and
     never re-encoded again; a range with no record that is already black
     (blanked by an older build) is detected and recorded, not redone.
5. **AI outputs derived from it.** Saved notes, summaries, reports, action
   items, insights, catch-ups, assistant chat history and briefings for that
   meeting:
   - redact every occurrence of the removed text (exact and case-insensitive
     match) with the marker, **only when the removed text is distinctive**:
     two or more words, or a single word of 6+ characters that isn't a common
     word (shared stopword list, `LONG_STOPWORDS` on the Mac,
     `RedactionText.longStopwords` on iOS). Removing "plan" or "the" from one
     line must not rewrite every "plan" in the meeting's notes; for those the
     output is only flagged.
   - set a "made before an edit, regenerate?" flag on that output (always,
     distinctive or not)
   - user-authored comments are never rewritten (they're the user's own words
     and the user can edit them)
   - the AI "regenerate" uses the edited transcript, where stricken spans
     appear as `[stricken from the record]`
   - what the notes wrote under each typed note (Mac
     `meeting_notes.note_details`; on the iPhone the "What you wrote"
     section of the notes) is part of the notes: rewritten and flagged with
     them. The typed lines themselves are the user's words and are left
     alone, like a mark's note
   - notes are never saved from a transcript that changed while they were
     being made (Mac: inside one `BEGIN IMMEDIATE` transaction, a Delete in
     its undo window refuses the save, every line the notes read must still
     be in the transcript, and only then is the row inserted, so no Delete
     or Strike can land between the check and the save)
   - **review guides (study guides, for a class) are deleted, not rewritten**
     (Mac `study_materials`, iOS `StudyMaterial`): summary, key terms,
     flashcards, quiz and questions paraphrase the recording, so matching the
     removed words can't clean them. Any Delete or Strike of transcript text
     (words, lines, time ranges) deletes every part of the recording's guide,
     in the live store and in app backups; the preview/confirmation says so
     (Mac: "The guide in REVIEW (summary, key terms, flashcards, quiz,
     questions): deleted; make it again after the edit"). Screen-only edits
     keep it (it is made from the transcript only). A guide still being
     generated is not saved if the transcript changed meanwhile (the
     transcript fingerprint is re-checked when saving). See
     [STUDY_TOOLS.md](STUDY_TOOLS.md#purge).
   - **AI topics are deleted, not rewritten** (iOS `MeetingTopic` with
     `source = ai`; Mac `meeting_topics` rows with `source = 'ai'`,
     `topics::purge_ai_for_meeting` in `redact_ai_outputs`, live database
     and app backups; [TOPICS_AND_CHAT.md](TOPICS_AND_CHAT.md)): a topic is
     a paraphrase of the transcript. Any Delete or Strike of transcript text
     deletes the recording's AI topics; the user's own topics (added or
     renamed by hand) stay, like comments. Screen-only edits keep them. The
     Mac preview says "n AI topics on this recording: deleted". Topics
     still being found are not saved if the transcript changed meanwhile
     (the transcript fingerprint is re-checked when saving, as for the
     guide).
   - **Chat answers that cite the recording are deleted** (iOS
     `ChatThreadMessage` with a `ChatCitation` for that meeting; Mac
     `chat_messages` with a `chat_message_sources` row for the meeting,
     which lists every recording whose passages went into the prompt,
     cited or not, `chat::purge_for_meeting` in `redact_ai_outputs`, live
     database and app backups): an answer quotes the transcript and notes
     it cited, and its stored citations hold an excerpt. The thread is
     flagged ("was edited; answers that cited it were removed") so the user
     knows to ask again; the user's questions are the user's own words and
     stay. The Mac preview says "n CHAT answers that drew on this recording:
     deleted (the chat is marked)".
   - **Generated lessons are deleted, not rewritten** (Mac `lesson_sets` rows
     with `provenance = 'generated'` and their learner records —
     `lesson_progress`, `mastery_records`, `exam_attempts`, `certificates` —
     plus the on-disk `<app data>/lessons/<id>/` bundle;
     `lessons::purge_for_meeting` in `redact_ai_outputs`, live database and app
     backups; [LESSONS.md](LESSONS.md#11-pro-gating-offline-and-purge)). A
     generated lesson paraphrases the recording exactly like a study guide, so
     any Delete or Strike of transcript text deletes it. The purge resolves the
     `dir_path`s first, deletes the DB rows next, then removes the on-disk dirs
     (tolerating an already-absent dir), keyed by `source_recording_id` and the
     `WHERE provenance = 'generated'` guard, so it is idempotent under the
     non-transactional `delete_meeting` sequencing. **`seed` and `imported`
     lesson sets are never recording-derived and are exempt** — a recording edit
     can only ever remove a `generated` set. A save still in flight is not
     written if the transcript fingerprint changed meanwhile (the same
     `BEGIN IMMEDIATE` recheck the study guide uses). The backup purge runs
     job-kind-independently in `purge_one_backup` (after the `for job in jobs`
     match, before commit), so a Words / Screens / time-range / whole-recording
     Delete all reach a generated set in every backup. Generated sets are
     written by **Make lesson** (`lessons::generate::save_generated`, Mac;
     [LESSONS.md §13](LESSONS.md#13-ai-generation-pipeline-make-lesson--implemented-2026-10-23)),
     which also refuses to start while a Delete of the recording is in its
     undo window. The Mac preview says "The lesson made from this recording in
     LESSONS, with its progress and certificate: deleted; make it again after
     the edit". Inside the action's transaction (and each backup's) only the
     rows are deleted; the set's folder is removed after the live commit
     (`post_commit_purge` → `lessons::purge::remove_unreferenced_dirs_for_meeting`),
     so a rollback never leaves a row without its files, and a crash's
     leftovers are removed at the next launch (`lessons::purge::sweep_orphans`).
   - **Your day is deleted, not rewritten** (docs/AUTO_RECORDING.md §10.1).
     Any Delete or Strike of transcript text, a time range, or a whole
     recording, in any recording listed in `day_note_sources` (Mac) or
     `DayNote.sourceMeetingIDs` (iOS), deletes that day's note, because it
     paraphrases the transcripts the way a study guide does. The day keeps a
     marker (`day_notes.removed_note`), and the window says "Your day was
     removed because a recording changed. Make again." Mac: `day_notes::purge_for_meeting` in
     `redact_ai_outputs`, in the live database and in every app backup
     (`purge_one_backup`, whatever the job kind, like lessons), and in
     `DatabaseManager::delete_meeting`. iOS: `DayNoteStore.purge` where
     `ChatStore.purge` runs. A Your day being made while a source changes is
     not saved: the Mac re-checks every source's transcript fingerprint in
     the same `BEGIN IMMEDIATE` save transaction study guides use. A
     screen-only edit keeps it (it is made from text only). The Mac preview
     says "Your day for Dec 3, made from this recording: deleted; make it
     again after the edit".
6. **Exports.** Share/export/Markdown/Obsidian output and Export… packages
   (docs/EXPORT.md) from now on render the marker. Files already exported
   outside the app can't be recalled; the Strike confirmation says so in one
   line. The iPhone's package working copy (`tmp/Export`) is emptied by every
   Delete or Strike.
7. **Database backups made by the app.** On the Mac there's a `backups/`
   folder in app data. Purge the same content from every backup, or delete any
   backup that contains it, and say so in the confirmation.
8. **Freed disk space.**
   - Mac: enable `PRAGMA secure_delete = ON` for the app's SQLite connections,
     so deleted content is overwritten rather than left in free pages. After a
     Strike, run `PRAGMA wal_checkpoint(TRUNCATE)` so no copy survives in the
     WAL.
   - iOS: SwiftData/Core Data's SQLite store. Use whatever the platform
     allows (e.g. NSPersistentStore pragmas `secure_delete`, or a store
     checkpoint/vacuum after Strike). If something can't be guaranteed, say so
     in the confirmation instead of overclaiming.

9. **Links** ([docs/LINKS.md](LINKS.md)).
   - "Said" and "On screen" links are derived from the transcript and screen
     text whenever the list is shown, never stored, so steps 1 and 4 remove
     them. A strike marker is a boundary: no link is built across one.
   - Hidden links are stored only as a salted hash per meeting
     (`meeting_link_hidden`). After every Delete, Strike or time range, hashes
     whose link no longer appears in the meeting are deleted
     (`meeting_links::prune_hidden`, in the Mac's post-commit purge).
   - Added references (`meeting_references` on the Mac, `MeetingReference` on
     iOS) are the user's own words, like comments: a Delete or Strike of
     transcript words never rewrites them.

10. **The other device** (Sync with your iPhone, [docs/SYNC.md](SYNC.md)).
   A Delete or Strike becomes a tombstone that syncs both ways, and the
   receiving device runs **its own** purge for it (this checklist, steps
   1–9), never a shortcut. See [Tombstones](#tombstones-sync).

**Deleting a whole meeting** removes, besides its transcript, screens and AI
outputs: its browser-address rows (`text_snapshots.meeting_id` cascade), its
added references and its hidden-link hashes (Mac: deleted explicitly in
`DatabaseManager::delete_meeting` and by `ON DELETE CASCADE`; iOS: cascade
from `Meeting`). On iOS it also removes its topics (cascade) and, before the
row goes, every chat answer that cited it (`ChatStore.purge`, the thread
flagged "was deleted"); a chat scoped to that recording is flagged too. On
the Mac, `delete_meeting` explicitly deletes every topic of the recording
(the AI's and the user's) and its removed-topic memory
(`topics::purge_for_meeting`), and every chat answer that drew on it
(`chat::purge_for_meeting`, threads flagged, a thread scoped to it flagged
too), before the row goes; the cascade covers whatever is left.

Device backups (Time Machine, iCloud backup) are outside the app's control.
The Strike confirmation mentions it in one line.

**Recording metadata that isn't transcript or screen text.** A recording's
type (Meeting · Class · Personal; Mac `meetings.recording_kind`), notebook
(Mac `meetings.class_name`, iOS `Meeting.courseName`) and planned length
(`planned_minutes` / `plannedMinutes`) are user-entered fields on the
recording's row, like its title. Delete and Strike of words or screens don't
touch them. **Delete** of the whole recording removes them with the row on
both platforms. The recent-notebook chips are read from the remaining
recordings, never stored separately, so a deleted recording's notebook
disappears with it. Notes of every type (meeting, lecture, personal) are
ordinary AI notes (step 5). See
[TIMED_RECORDING_AND_NOTEBOOKS.md](TIMED_RECORDING_AND_NOTEBOOKS.md#purge).
Who started a recording (`meetings.started_by`: `today`, `up_next`,
`always_on`) and its Today item (`meetings.plan_item_id`) go with the row the
same way. **Today's plan items and rules** (`autorecord_plan_items`,
`autorecord_rules`) hold event titles, times and links: calendar data, like a
recording's title, not transcript or screen text. A Strike never touches
them. Deleting a recording sets its item's `meeting_id` to NULL (`ON DELETE
SET NULL`) and keeps the item ("Recorded", nothing to open), so the meeting
isn't recorded again that day. Always on conversations and Today recordings
are ordinary recordings: every step above applies to them unchanged, and
**Keep Always on for** deletes through the same whole-recording Delete
(docs/AUTO_RECORDING.md §10.1).

## Tombstones (sync)

When two devices are paired ([SYNC.md](SYNC.md)), what one removes is
removed on the other at the next sync, through the receiver's own purge:

- **Words and lines.** A line edited by Delete or Strike travels as an
  `edit`: the line as it now is, with each remaining word replaced by a
  keyed hash (`HMAC-SHA256`, first 8 bytes) and each strike marker by its
  id. The removed words are never sent, in any message. The receiver hashes
  its own copy, finds the words missing from the sender's list, and removes
  each run of them as a local Delete (words close up) or, where the sender's
  list has a new marker, a local Strike with that marker id. Both devices end
  with the union of their removals. A line removed whole travels as
  `gone {line}` and goes the same way (markers in it stay).
- **Strike records** travel as `strike` (id, recording, the times covered,
  when, reason, the line holding the marker or the number of screens; never
  content) and are immutable on both sides.
- **Photos and screens** travel as `gone {screen}` (plus the strike record
  for a strike). The receiver runs its own screen purge: Mac
  `redaction::delete_screens_synced` (rows, derived rows, files, and the
  screen video blanking job on the DMG build), iPhone
  `RedactionEngine.applySyncedScreenDelete` (file, row, store scrub).
- **Whole recordings** travel as `gone {recording}`; the receiver runs its
  Delete recording path (Mac: `DatabaseManager::delete_meeting` and the
  recording's folders; iPhone: `RecordingDeletion.delete`: audio, photos,
  watch inbox copy, screen-capture files, chat answers, the row).
- **Removals first.** In a session the iPhone sends its removals, then the
  Mac sends its removals and changes, then the iPhone sends its changes. So
  content one device removed is never sent back to it.
- **Never re-imported.** A tombstone is kept as an id for good (Mac
  `sync_meta.deleted`, iPhone sync ledger). A late copy of a deleted record
  is dropped. Lines never change except by removal, so an older copy of a
  line can't bring words back.
- **Delete's undo window.** The iPhone commits any pending Delete before a
  session; on the Mac, applying an incoming edit to a line first commits the
  line's pending deletes (as any edit does).
- **AI outputs.** Each device rewrites its own notes (distinctive words
  only) and flags them, and deletes its own review guide, AI topics and chat
  answers that cited the recording, exactly as for a local edit.
- **Search, backups, logs, freed space** (Mac) and the store scrub (iPhone)
  run as for a local edit.

Tests: Mac `src-tauri/src/sync/tests.rs` (a strike from the iPhone purges
search, notes, the review guide and AI topics; a deleted line and recording
never come back), iOS `SyncTests.swift` (a Mac strike through
`RedactionEngine`), and `SyncEndToEndTests.swift` (both directions over the
network against `examples/sync_test_server`).

## Rendering the marker

- **In the transcript:** a dark bar with the text **"Stricken from the record"**
  and a small caption: `10:42–10:43 · stricken Oct 1, 2026 · "privileged"`. It
  is not editable, not selectable as text, and has no content behind it.
- **Screens:** the thumbnail becomes a hatched placeholder card with the same
  label and the capture time.
- **Exports and AI prompts:** `[stricken from the record]` for text,
  `[screen stricken from the record]` for screens.

## Data model

A `redactions` record per action, stored with the meeting (SQLite table on the
Mac, a SwiftData model on iOS):
`id, meeting_id, kind (words|line|screen), action (delete|strike), media_start,
media_end, created_at, reason?`.

- Strike records are shown as markers.
- Delete records are kept only for the 5-second undo, then removed entirely
  (Delete leaves no trace).
- Strike records are never editable. Deleting the whole meeting removes them
  with it.

## Undo for Delete

Hold the change in memory for 5 seconds with an Undo toast, then commit and
purge. If the app quits in that window, the delete is committed; it is never
silently dropped. Strike has no undo.

If the commit fails for a transient reason (database busy, the meeting is
recording), the pending delete is kept, marked failed with a reason, retried
at the next launch and on the next commit, and shown in the meeting view ("1
deletion couldn't be completed — Retry"). It is only dropped when it can never
apply (the target line changed or the screens are already gone), and the user
is told. Screen video blanking is not part of the commit (it's the background
job above), so a video problem never keeps a delete pending.

## Time ranges

"Delete everything from 10:41 to 10:53" (Mac). Within `[start, end]` it removes,
with every step of the purge checklist:

- **Screens** captured in the span (and everything derived from them), plus
  screen text (OCR/accessibility snapshots), AI screen-activity summaries and
  timeline entries captured in the span that no removed screen owns.
- **Transcript lines.** With stored word timings a line is split exactly: a
  word goes when the middle of its time is inside the range. A line without
  word timings goes whole only if at least half of it falls inside (its length
  is estimated from its word count, 0.4 s a word, 1–30 s, bounded by the next
  line), and the preview says how many lines that rule included or kept.
- **Screen video** for the whole span (DMG), via the background job.
- **Moment markers** (★ / ? / ✎, `meeting_markers`) placed in the span, with
  their notes. The preview counts them ("2 moment markers you placed in that
  span"), and a linked Delete that would remove markers shows that preview
  instead of deleting straight away. Like loose screen text they are found
  and removed when the Delete commits, so its 5-second undo keeps them; app
  backups lose them too. Word and line edits leave markers alone (a marker's
  note is the user's own words, like a comment).

The preview shows exact counts first, and the action is refused if the range
now resolves to different counts. The plan (ids, offsets, line hashes; never
content) is stored with a pending Delete, so the undo window and the commit
remove exactly what was previewed; a line edited in between drops the delete.
Delete keeps the 5-second undo. **Strike time range** leaves one marker for the
span in the transcript (in its first line; the rest closes up) and one in the
screen strip, both with the span's times and the reason.

**Several ranges** (a linked selection) are one action. Overlapping or
touching ranges merge, and the preview gives exact totals for all of them
together. A Delete is one pending row with one undo. A Strike leaves, for
each range, a transcript marker (in the first line that range touches) if it
removed words, and a screen-strip marker if it removed screens or no words.
A line cut by two ranges keeps the words between them, and a line without
word timings counts the overlap of every range toward its 50%. Range times
from the UI are whole milliseconds, as the timeline shows them, and an end
covers its whole millisecond, so the UI and the backend agree on every item
at an edge.

## Tests (both platforms)

- Word-range delete and strike update the text exactly and keep word boundaries clean.
- The FTS search no longer finds removed words. The Mac also needs a test for
  the new update trigger.
- Audio: the silenced range is all zeros (decode and check the samples) and the duration is unchanged.
- Screen delete removes the file, derived files and rows. A strike leaves a marker and nothing else.
- Mac: a database created by an older build migrates to every current column
  and screen/transcript deletes work on it.
- Mac: time ranges (word-timing split, the 50% rule, preview counts = what is
  removed, undo, strike markers); screen video jobs (retry with backoff,
  parking, resume at launch, never holding the redaction lock); partial
  blanking (same length and frame count, black only in the range, everything
  else stream-copied), no second re-encode of a blanked range, per-chunk
  offsets, and chunk rotation without gaps. Several ranges in one action:
  exact totals, one undo, a line cut twice, the 50% rule across ranges,
  markers and video jobs per range, and pending deletes from older builds.
  The screen, line and linked selection logic has its own tests (`npm test`:
  Shift ranges, linking both ways, Last N minutes, From here to the end,
  span merging, and counts that equal what is sent).
- AI outputs: occurrences are redacted and the flag is set.
- Markers render in exports, and prompts use the placeholder.
- A Strike can't be undone or edited, and no API returns the removed content.

## Mac implementation notes

Code: `src-tauri/src/redaction.rs` (tests in `src-tauri/src/redaction/tests.rs`),
UI in `src/components/redaction/Redaction.tsx`.

- **Distinctive removals only propagate.** `is_distinctive()` gates the
  rewrite of AI outputs (`meeting_notes`, assistant chats that used the
  meeting, timeline entries, topic clusters), the app log
  rewrite, and the meeting-wide "other copies" check on app backups. A common
  word only sets `stale_after_edit`. The edited line itself is always purged
  from backups; a backup holding a different version of that line that still
  has the words is deleted.
- **Comments.** `meeting_comments` are never rewritten, for Delete or Strike.
- **Read the screens.** What the AI read from a screen is a `text_snapshots`
  row on that screen's state id (`source = 'screen_reading'`,
  `screen_reading.rs`), like a browser address captured on screen. Step 4
  of the checklist already removes a screen's text snapshots whatever their
  source, by screen and by time, in the live database and in backups, so a
  screen's Delete or Strike removes its reading with no code of its own
  (`redaction::tests::what_the_ai_read_from_a_screen_goes_with_the_screen`).
  A reading is saved only if its screen still exists, with the same
  picture, and no Delete of that recording is in its undo window, when the
  AI's answer arrives (one statement checks and writes). While a Delete
  waits, nothing is offered or sent either: the plan is blocked and the run
  checks before every picture.
  - **A reading is made from its picture alone.** The prompt sent with a
    picture is fixed text: no transcript, title, app or window name. So a
    reading can't repeat words that are later deleted or struck from the
    transcript, and the screen's own purge is the whole of its purge. Keep
    it so: putting anything from the recording into that prompt would make
    readings a place transcript text can survive.
  - **The row holds the AI's text only** (no app or window name), and the
    other readers of `text_snapshots` leave `screen_reading` rows out:
    Links (`meeting_links.rs`), chat search (`search_activity_text`), and
    `get_text_snapshots_by_meeting` (the timeline, the accessibility view,
    the Obsidian export). Those are reads, not purges; the rule that no
    purge filters by `source` stands.
  - The Delete preview counts a reading apart ("What your AI read from
    it").
  - **What was in front of a whole-display capture** (`screen_states.front_app`
    and `front_title`, an app name and a window title) is on the screen's
    own row, so it goes with the row in every screen purge, in the live
    database and in backups. It is never sent anywhere and never synced.
  - **Remove** in Notes (`screen_reading::forget`, and `forget_skipped`
    for empty ones) deletes reading rows from the live database and nothing
    else; the screen is then unread. It is not a purge: a backup made
    earlier keeps that reading until the screen itself is deleted or
    struck, which removes it everywhere. The user guide says so.
  - Readings are deliberately not given to Make notes or Fill in the
    blanks: notes would then quote a screen, and a screen's purge doesn't
    clean notes. Don't feed them to any AI prompt without first making the
    screen purge clean what was made from them.
- **Fill in the blanks.** What it wrote (`meeting_notes.filled` on the Mac;
  the `## What you missed` and `## More detail` sections of `aiNotes` on
  iPhone) paraphrases the recording, so word matching can't clean it: any
  Delete or Strike of that recording's transcript text removes it outright
  (Mac: `meeting_notes::fill::clear_for_meeting`, called from
  `redact_ai_outputs`; iPhone: `FillInTheBlanks.removed(from:)`, called
  from `redactAIOutputs`, from the Delete finished at the next launch, and
  from `TypedNoteStore`). It also goes when a typed note it was made beside
  is changed or deleted (`typed_notes_changed`, also when the change arrives
  by sync), and notes made again start without it. Notes that came from the
  iPhone carry the two sections in their own Markdown: the same removals
  strip them from that text (`fill::strip_sections`). Neither Make notes nor
  Fill in the blanks sends anything while a Delete is in its undo window.
  Deleting the recording takes the notes row with it.
- **Typed notes and the notebook page.** A typed note is a `meeting_markers`
  row (kind `note`): a time-range Delete or Strike removes the ones in its
  span, word and line edits leave them alone, and deleting the recording
  takes them. `meeting_notes.note_details` is in `AI_TABLES`' column list
  for `meeting_notes`. What the notes wrote under a typed note never
  outlives the note: deleting it (in Notes or Rewind, by a time-range
  Delete or Strike, or because the other device deleted it) drops its entry
  from `note_details` in the same step
  (`meeting_notes::typed_notes_changed`), and notes are saved with details
  only for typed notes that still exist. The notebook page (`notebook_page.rs`) stores no
  content: it reads the notes, marks and guides, so it changes when they do,
  and its ticks (`notebook_item_done`) are a hash of the item's text per
  recording, deleted with the recording. Up next (`up_next.rs`) stores only
  the keys the user said "Not now" to today (a notebook name or a calendar
  event id). The quick-note panel (`quick_note.rs`) stores nothing of its
  own: a line it keeps is a typed note like any other, and a line not yet
  kept is only in the panel's field, in memory, until Return, another
  recording or quit. The panel asks macOS to leave it out of screen
  captures and shared screens (`NSWindowSharingNone`), and the window
  server lists it as not shared. Whether a capture honors that is macOS's
  decision and was not verified: if the app's own capture didn't, a line
  being typed would be in that screenshot like anything else on the
  screen, and is purged with the recording's screens. The same panel
  shows an answer to a question asked with ⌃⌥⌘A (Ask from any app): the
  question and the answer are a chat message of the recording's thread,
  purged like any other (`chat::purge_for_meeting`); the card holds a
  plain copy in memory only while it is on screen and is emptied when it
  closes. An answer that is still being written is shown as it arrives
  (Chat, the Ask panel, this card): that text is in memory only. When
  text is removed from any recording of the library meanwhile, it comes
  off the screen (`chat::stream_sink`) and the finished answer is neither
  stored nor returned (`chat::ask_as`: a `PurgeWatch` started before
  anything is read, after waiting out a write being committed, checked
  when the model is done and again inside the saving transaction); the
  user is told to ask again. This also closed a gap that was there before
  streaming: an answer made from text removed while the model was writing
  used to be saved after the purge had run. iPhone and iPad Chat follows
  the same rule (`ChatStore.purges`, `ChatStream`, `ChatView.ask`). A note put aside while a question is typed
  (`Session.note_draft`) is in memory until the note key, another
  recording or quit.
  **iPhone:** a typed note is a `MomentMarker` of kind `note`, deleted with
  its recording. There is no time-range edit, so a Delete or Strike of
  words, lines or screens leaves typed lines alone; what the notes wrote
  under them is part of `aiNotes` (`## What you wrote`) and is rewritten and
  flagged with the rest (`redactAIOutputs`). Deleting a typed note (in
  Notes, or because the Mac deleted it) removes its bullet in the same step
  (`TypedNoteStore`), and notes are saved with details only for the notes
  they were written for (`WhatYouWrote.finalize(_:asked:now:)`). Ticks are
  `NotebookItemDone` rows: a hash of the item's text, cascade-deleted with
  the recording and pruned when the notes change (`NotebookItems.pruneDone`,
  called from the redaction's derived purge and from sync). Up next keeps
  only a hash of what **Not now** hid and the day; reminders carry the
  notebook's name in a local notification and are cancelled and planned
  again when the app becomes active, a recording stops, or one is removed
  while the Recordings tab is loaded (`RoutineReminders`); a recording
  removed by sync before that tab was opened is caught the next time the
  app becomes active.
- **Review / study guides.** `redact_ai_outputs` calls `study::purge_for_meeting`
  for every line edit (any removal, distinctive or not), in the action's
  transaction and in each backup's purge. `study::save_materials` re-checks
  the transcript fingerprint and pending deletes inside `BEGIN IMMEDIATE`, so
  a guide made from text that was removed during generation is never saved.
- **Moment markers.** `RangeExtras.marker_ids` (`find_range_extras` /
  `purge_range_extras`); `TimeRangePreview.moment_markers`. A meeting delete
  removes them by `ON DELETE CASCADE`.
- **Pending deletes.** A transient commit failure keeps the `redactions` row
  (`pending_payload` set) and records `failed_at` / `failure`. It is retried by
  `commit_all_pending` at launch, after any later commit in the same meeting,
  and by the Retry button (`retry_failed_redactions`). `list_failed_redactions`
  feeds the meeting-view banner; `redaction_failed` carries `retryable`. A
  changed line (text hash mismatch) or missing screens drop it permanently.
- **Whole-line actions** resolve the line's range inside the redaction lock,
  after overlapping pending deletes are flushed (`WordTarget.whole_line`).
- **Recording meetings.** Screens of the meeting being recorded can't be
  deleted or stricken in any flavor ("Stop the recording to edit its
  screens.").
- **Screen purge** also deletes the data editor's history (`data_versions`
  rows for the removed text snapshots and episodes).
- **Storage (docs/STORAGE.md).** Making pictures smaller writes a new
  encoding of a screen beside it (`.shrink-<uuid>.part`) and swaps it in
  under `LOCK`, only if the screen is still there: a screen a Delete or
  Strike removed is never written back, and the part is deleted. Parts
  left by a quit are removed at launch. "Remove screens" and "Keep screens
  for" are a Delete of screens through `prune_screens` (the same purge);
  removing the old screen video deletes the chunks, their sidecar files,
  the cached pictures cut from them and the blanking jobs for them.
- **Storage on iPhone and iPad (docs/STORAGE.md).** Make photos smaller
  writes `.shrinking-<uuid>.jpg` beside a photo and exchanges the two files
  in one step that fails if the photo is gone, so a deleted or stricken
  photo is never written back; leftovers are removed at launch. Remove
  audio deletes the audio file and keeps the transcript; Delete recording
  also removes any audio file under the recording's own names, in case a
  Strike re-created one while the audio was being removed.
- **Lock scope.** `LOCK` covers database work only. Screen video blanking is
  `redaction/video_jobs.rs` (durable queue, single worker, backoff, resume at
  launch, `video_blank_progress` events, `list_video_blank_jobs` /
  `retry_video_blank_jobs`) and `redaction/video_blank.rs` (ffmpeg). The
  worker skips meetings being recorded and stops ffmpeg on quit.
- **Screen video chunks** rotate every 5 minutes (`video_recorder.rs`): the
  next chunk starts and records its first frame before the previous one
  stops, so chunks overlap slightly instead of leaving a gap. Each chunk's
  first-frame time is saved in `chunk_times.json`, and blanking uses each
  chunk's own start.
- **Time ranges** are `redaction/time_range.rs`: `preview_time_range`,
  `delete_time_range`, `strike_time_range` (offsets in ms from the meeting
  start), and `preview_time_ranges`, `delete_time_ranges` and
  `strike_time_ranges` for several at once (a list of `{start_ms, end_ms}`).
  The timeline gives each transcript line its span as these read it
  (`end_ms`, and `word_mids_ms` when word timings are stored; times only),
  so the linked selection (`src/lib/timelineSelection.ts`) highlights
  exactly what they remove.
- **Links in app backups.** A backup's browser-address rows are screen text,
  so the screen and time-range backup jobs purge them like OCR text. Added
  references and hidden-link hashes aren't transcript or screen content, so
  no word or screen job touches them. Deleting a whole meeting doesn't purge
  app backups (as before this feature). Today the app itself writes only the
  archived pre-3.6 ingest queue there (`paths::archive_removed_ingest_queue`),
  which has none of these tables.
- **Schema drift.** Columns added to a table after it first shipped go through
  `database::ensure_columns` (checks `pragma_table_info`), never only into a
  `CREATE TABLE IF NOT EXISTS`, which doesn't alter a table an older build
  created. Databases from before `text_snapshots.meeting_id` existed failed
  every screen delete ("no such column: meeting_id"); the migration adds and
  backfills it. `database/schema_drift_tests.rs` migrates a real old schema
  and checks every current column exists.

## iOS implementation notes

Code: `ios/NoFriction/Redaction/` (`RedactionText` pure text ops, `RedactionEngine`
purge pipeline, `RedactionCenter` undo window + purge queue, `AudioSilencer`,
`StoreHygiene`), UI in `ios/NoFriction/Views/TranscriptEditing.swift` and
`MeetingDetailView.swift`. Tests: `ios/NoFrictionTests/RedactionTests.swift`,
`ios/NoFrictionUITests/ScreensTests.swift` (`StrikeFlowTests`).

- **Marker token.** A strike splices `⟦stricken:<redaction uuid>⟧` into
  `Segment.text`. It holds only the id of the `Redaction` row (time covered,
  date, reason). A word range can never include a marker, so a strike can't be
  edited or undone through a later edit. A struck run of whole lines leaves the
  same token in each line; the view and exports collapse them into one marker.
- **Word timings.** `Segment.audioOffset` (seconds into the AAC file) and
  `Segment.wordTimingsJSON` (`[{location,length,start,end}]`, UTF-16 offsets,
  file seconds) are recorded from iOS 18 `SFTranscriptionSegment` (task audio
  start comes from counting the frames fed to the recognizer) and from the iOS 26
  `SpeechTranscriber` `.audioTimeRange` runs. Lines recorded before this have no
  offset. Their audio range comes from wall-clock time, widened by 1 s each side.
  If the meeting was paused, that estimate can be off, and the confirmation says
  the recording predates word timings.
- **Delete undo.** The row change is saved immediately, and a `Redaction(action:
  delete)` row stores the pending audio ranges and photo file names (no content).
  The removed words are held in memory only for the AI-notes redaction. The delete
  commits after 5 s, when another edit starts, on resign-active/background/terminate,
  or at the next launch (`recover`) if the process was killed. Once it commits,
  the row is deleted. A recovered delete can no longer redact words from the AI
  notes, so it only flags them as made before an edit.
- **AI notes.** Strike replaces each match with `[stricken from the record]`.
  Delete removes the match and closes up the spacing, so no trace is left.
  Matching ignores case, needs word boundaries and allows any whitespace between
  words. Only distinctive phrases are rewritten (`RedactionText.isDistinctive`,
  same rule as the Mac); a common word leaves the notes as they are. Either
  action sets `Meeting.aiNotesStale`.
- **Study guides.** A Strike that removes text, a Delete when it commits (and
  a recovered Delete) delete the meeting's `StudyMaterial` rows
  (`StudyStore.purge`). During a Delete's undo window the guide is kept, like
  the AI notes. `StudyStore.save` refuses a guide whose transcript
  fingerprint no longer matches. The Strike confirmation lists the guide.
- **Moment markers** (`MomentMarker`) cascade with their meeting. iOS has no
  time-range action, so markers are otherwise left alone, like the Mac's
  word and line edits. Markers made on Apple Watch are ordinary
  `MomentMarker` rows on the imported recording (times and a kind, no note),
  so Delete Recording removes them the same way; a late re-delivery of the
  recording never brings them back (the import log and marker ids).
- **SQLite.** SwiftData doesn't expose store options, so the app can't set
  `secure_delete` on SwiftData's own connections. The system SQLite on iOS defaults
  `secure_delete` to FAST (2), which zeroes freed cells on pages it already
  rewrites but not whole freed pages. After every committed Delete or Strike the
  app deletes SwiftData history, then opens a second connection that runs
  `secure_delete=ON`, `wal_checkpoint(TRUNCATE)`, `VACUUM` and
  `wal_checkpoint(TRUNCATE)`. A test checks that the raw bytes of `.store`, `-wal`
  and `-shm` don't contain the stricken text afterwards. The app can't overwrite
  the flash blocks the file system frees; the confirmation says so.
- **Audio.** `AVAudioFile` decodes the AAC to PCM in chunks. The app zeroes the
  ranges, re-encodes to AAC with the same rate, channels and bitrate, checks the
  length to within one packet, and calls `FileManager.replaceItemAt`. The test
  decodes the file and checks for exact zeros inside the range, away from the
  1024-sample AAC overlap at its edges.
- **Apple Watch recordings** (`docs/WATCH_APP.md`). The imported file is the
  meeting's audio file (`Documents/Audio/watch-<id>.m4a`), and its segments
  carry `audioOffset` and word timings from the file transcription, so Delete
  and Strike silence it exactly like a phone recording. The silencer
  re-encodes with a bit rate the AAC encoder accepts at the file's rate
  (16 kHz for watch audio). No other copy outlives the import: the watch
  deletes each file once the iPhone confirms it stored it, the inbox files
  are moved into `Audio/` (or, for a paused recording, joined into one file
  there and then deleted), and transcription chunk files in `tmp/` are
  deleted after each chunk (leftovers from a killed run, and half-joined or
  half-silenced files, are removed at launch). Delete Meeting also removes
  any inbox copy of that recording, and a list of imported recording ids
  (ids only) keeps a late re-delivery from bringing a deleted meeting back.
  A recording not yet delivered isn't a meeting; it can be deleted from the
  watch's list. The watch's copy of a recording's notebook name and marker
  times lives in its list (`index.json`) only until the iPhone confirms
  every part; then they are dropped with the audio. The recent notebook
  names the iPhone sends the watch (WatchConnectivity application context,
  names only, latest list wins) are derived from the iPhone's recordings,
  so deleting the last recording in a notebook sends a list without it.
  No transcript or screen text is stored on the watch.
- **Screen capture** ([SCREEN_CAPTURE_IOS.md](SCREEN_CAPTURE_IOS.md)).
  Screens kept by the broadcast extension are `Snapshot` rows with
  `source = "screen"` and files in `Documents/Snapshots`, so Delete / Strike
  of a screen and Delete Recording remove them exactly like photos (a struck
  screen leaves the usual marker). Lines from "Transcribe what's playing" are
  `Segment` rows with `source = "screen"` ("On screen"): Delete / Strike
  splice their text like any line; they have no audio in the recording's
  file (the app audio is deleted once transcribed), so nothing is silenced
  for them and the microphone audio is never touched. App audio still
  waiting to be transcribed (`Documents/Audio/screen-*.m4a`, listed in
  `Meeting.screenAudioJSON`) and any broadcast folder linked to the recording
  in the App Group container are deleted by Delete Recording
  (`ScreenCaptureImporter.purge`); at launch, app audio no recording waits
  for and folders of deleted recordings are removed (`removeLeftovers`).
  Broadcast files are moved out of the App Group container on import, and
  screens captured more than 10 s after the recording stopped are deleted,
  not imported. Tests: `ios/NoFrictionTests/ScreenCaptureTests.swift`.
- **Links.** "Said" links are derived from `Segment.text` each time the
  meeting is shown (`MeetingLinks.items`), so Delete and Strike remove them
  with the words. `MeetingReference` rows cascade with their `Meeting`.
- **Topics and chat** ([TOPICS_AND_CHAT.md](TOPICS_AND_CHAT.md)).
  `RedactionEngine.purgeDerived` runs wherever the study guide is purged (a
  Strike that removes text, a Delete when it commits, a recovered Delete):
  it deletes the meeting's AI topics (`TopicStore.purgeAI`; user topics
  stay) and every chat answer citing the meeting (`ChatStore.purge`), and
  flags those threads. During a Delete's undo window both are kept, like the
  notes. `MeetingTopic` and `ChatThread → ChatThreadMessage` cascade; a
  citation holds the meeting id, the time and a ≤ 140-character excerpt, so
  the purge finds every answer by id and never by text. Delete Recording
  calls `ChatStore.purge` before `context.delete(meeting)`. Chat retrieval
  reads `Segment.text` through `RedactionText.plain` each time a question is
  asked and keeps no index, so an edit is reflected in the next answer.
- **Today and Always on** ([AUTO_RECORDING.md](AUTO_RECORDING.md) §10.1).
  Their recordings are ordinary recordings: every step above applies.
  - **Your day** (`DayNote`, E3) is text made from transcripts.
    `DayNoteStore.purge` runs beside `ChatStore.purge`, in
    `RedactionEngine.purgeDerived` (a Strike that removes text, a Delete when
    it commits, a recovered Delete) and in `RecordingDeletion`: every
    `DayNote` whose `sourceMeetingIDs` holds the recording loses its text,
    and the day keeps the marker "Your day was removed because a recording
    changed. Make again." (`removedNote = "edited"`). A Your day being made
    while a source changes is not saved (`DayNoteMaker` compares every
    source's transcript fingerprint before the save, like the guide).
  - **A conversation still in 5-minute parts** (`Meeting.audioPartsJSON`,
    no `audioFileName` yet): step 3 silences the part files the ranges
    cover (`AudioSilencer.silence(parts:ranges:)`, offsets from the part
    list; lines' `audioOffset`s are conversation seconds). If the parts are
    joined while that runs, the joined file is silenced too, and a join
    that read the parts before they were silenced is made again
    (`AlwaysOnPartsLedger`). Delete recording removes the part files.
  - **Plan items and rules** (`PlanItem`, `TodayRule`) hold calendar data
    (titles, times, links), like a recording's title. A Strike never
    touches them; deleting a recording leaves its item "Recorded".
- **Not applicable on iOS:** FTS (in-app search scans `transcriptText`, which
  renders markers as placeholders), app DB backups, screen video chunks, and
  OCR/VLM rows. Photos imported from the Photos library stay there; the
  confirmation says so.
