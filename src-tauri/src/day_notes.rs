//! Your day (docs/AUTO_RECORDING.md §5.7, E3, noFriction Pro): one page of
//! notes for a day (what was decided, to-dos, follow-ups, people, a line
//! per conversation and meeting), made from the day's recordings.
//!
//! Bounded: each recording first gets its notes through the existing notes
//! pipeline (skipped when its notes are newer than its last edit), then one
//! request over at most the 40 longest recordings, 1,500 characters of
//! notes each plus the typed notes. The click sends through
//! `ai::client::complete` (the single AI gate, Pro in the App Store build);
//! the automatic run through `study::BackgroundCompleter`, which waits
//! while anything records. Text only, never screens.
//!
//! Kept in `day_notes` + `day_note_sources`, never synced. It paraphrases
//! transcripts, so it joins the Delete/Strike purge (docs/REDACTION.md step
//! 5): any removal of transcript text in a source recording deletes the
//! day's note and leaves a marker (`removed_note`), in the live database and
//! in every app backup. A note being made while a source changes is not
//! saved: every source's transcript fingerprint is checked again inside the
//! save's `BEGIN IMMEDIATE` transaction. Notes and transcript text are never
//! logged.

use crate::ai::{AiError, Msg, Opts};
use crate::study::Completer;
use chrono::{DateTime, Duration, FixedOffset, NaiveDate, Utc};
use serde::Serialize;
use sqlx::sqlite::SqliteConnection;
use sqlx::{Pool, Row, Sqlite};

/// At most this many recordings (the longest) go into one Your day.
pub const MAX_SOURCES: usize = 40;
/// Characters of each recording's notes in the request.
pub const NOTES_CHARS: usize = 1_500;
/// Characters of each recording's typed notes in the request.
pub const TYPED_CHARS: usize = 500;
/// How far back a day can be made.
pub const MAX_DAYS_BACK: i64 = 90;
/// `removed_note` after a purge removed the note.
pub const REMOVED: &str = "edited";
/// `{day}`: a day's Your day was made or removed.
pub const CHANGED_EVENT: &str = "your_day_changed";
/// `model_used` of a Your day row
pub const LABEL: &str = "your-day";
const MAX_ANSWER_CHARS: usize = 20_000;

pub const SOURCE_CHANGED: &str = "A recording changed while Your day was being made. Make again.";

/// Why Your day wasn't made. Display is the wire code (§11).
#[derive(Debug, Clone, PartialEq)]
pub enum DayError {
    /// `INVALID: day`
    Invalid,
    NoRecordings,
    /// Made from recordings that have no notes, transcript or typed notes
    NothingToUse,
    Busy,
    Changed,
    /// The AI gate: Pro, consent, setup (`PRO_REQUIRED…`, `CONSENT_REQUIRED…`)
    /// or the endpoint's error
    Ai(AiError),
    /// The notes pipeline's own gate error (already a wire string)
    Gate(String),
    Failed(String),
    Db(String),
}

impl std::fmt::Display for DayError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            DayError::Invalid => write!(f, "INVALID: day"),
            DayError::NoRecordings => {
                write!(f, "NO_RECORDINGS: There are no recordings on that day")
            }
            DayError::NothingToUse => write!(
                f,
                "NO_NOTES: Those recordings have nothing to make notes from yet"
            ),
            DayError::Busy => write!(
                f,
                "ALREADY_MAKING: Your day is already being made for that day"
            ),
            DayError::Changed => write!(f, "SOURCE_CHANGED: {}", SOURCE_CHANGED),
            // Machine-readable for the paywall and the consent dialog
            DayError::Ai(e @ (AiError::ProRequired | AiError::ConsentRequired(_))) => {
                write!(f, "{}", e)
            }
            DayError::Ai(e) => write!(f, "AI_FAILED: Couldn't make Your day: {}", e),
            DayError::Gate(e) => write!(f, "{}", e),
            DayError::Failed(why) => write!(f, "AI_FAILED: Couldn't make Your day: {}", why),
            DayError::Db(why) => write!(f, "DB_ERROR: {}", why),
        }
    }
}

impl From<sqlx::Error> for DayError {
    fn from(e: sqlx::Error) -> Self {
        DayError::Db(e.to_string())
    }
}

/// What kind of failure, for logs (never the endpoint's words: they can
/// repeat what was sent).
pub fn failure_kind(e: &DayError) -> &'static str {
    match e {
        DayError::Invalid => "a bad day",
        DayError::NoRecordings => "no recordings",
        DayError::NothingToUse => "nothing to use",
        DayError::Busy => "already being made",
        DayError::Changed => "a recording changed",
        DayError::Ai(e) => e.class(),
        DayError::Gate(_) => "the AI gate",
        DayError::Failed(_) => "an unusable answer",
        DayError::Db(_) => "the database",
    }
}

/// `YYYY-MM-DD`, from 90 days ago to today (§12).
pub fn parse_day(day: &str, today: NaiveDate) -> Result<NaiveDate, DayError> {
    let d = day.trim();
    if d.len() != 10 {
        return Err(DayError::Invalid);
    }
    let date = NaiveDate::parse_from_str(d, "%Y-%m-%d").map_err(|_| DayError::Invalid)?;
    if date > today || date < today - Duration::days(MAX_DAYS_BACK) {
        return Err(DayError::Invalid);
    }
    Ok(date)
}

// ═══════════════════════════════════════════════════════════════════════════
// Reading
// ═══════════════════════════════════════════════════════════════════════════

/// A recording a Your day is made from.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct DaySource {
    pub meeting_id: String,
    pub title: String,
    pub started_at: String,
    pub duration_seconds: i64,
    pub started_by: Option<String>,
}

/// A day's Your day as the window shows it.
#[derive(Debug, Clone, PartialEq, Serialize)]
pub struct DayNote {
    pub day: String,
    /// None when a purge removed it (`removed`)
    pub markdown: Option<String>,
    pub created_at: String,
    /// "Your day was removed because a recording changed. Make again."
    pub removed: bool,
    pub sources: Vec<DaySource>,
}

fn parse_ts(s: &str) -> Option<DateTime<Utc>> {
    DateTime::parse_from_rfc3339(s)
        .ok()
        .map(|d| d.with_timezone(&Utc))
}

async fn has_table(conn: &mut SqliteConnection, name: &str) -> Result<bool, sqlx::Error> {
    let n: Option<i64> =
        sqlx::query_scalar("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?")
            .bind(name)
            .fetch_optional(&mut *conn)
            .await?;
    Ok(n.is_some())
}

/// The day's Your day, if one was made (or removed).
pub async fn get(pool: &Pool<Sqlite>, day: &str) -> Result<Option<DayNote>, sqlx::Error> {
    let Some(row) =
        sqlx::query("SELECT id, markdown, created_at, removed_note FROM day_notes WHERE day = ?")
            .bind(day)
            .fetch_optional(pool)
            .await?
    else {
        return Ok(None);
    };
    let id: String = row.get("id");
    let removed = row.get::<Option<String>, _>("removed_note").is_some();
    let markdown: String = row.get("markdown");
    let sources = sqlx::query(
        "SELECT m.id, m.title, m.started_at, COALESCE(m.duration_seconds, 0) AS secs, m.started_by \
         FROM day_note_sources s JOIN meetings m ON m.id = s.meeting_id WHERE s.day_note_id = ? ORDER BY m.started_at",
    )
    .bind(&id)
    .fetch_all(pool)
    .await?
    .iter()
    .map(|r| DaySource {
        meeting_id: r.get("id"),
        title: r.get("title"),
        started_at: r.get("started_at"),
        duration_seconds: r.get("secs"),
        started_by: r.get("started_by"),
    })
    .collect();
    Ok(Some(DayNote {
        day: day.to_string(),
        markdown: (!removed && !markdown.is_empty()).then_some(markdown),
        created_at: row.get("created_at"),
        removed,
        sources,
    }))
}

/// The day's finished recordings, the 40 longest, in time order.
pub async fn day_recordings(
    pool: &Pool<Sqlite>,
    start: DateTime<Utc>,
    end: DateTime<Utc>,
) -> Result<Vec<DaySource>, sqlx::Error> {
    let from = (start - Duration::days(1)).format("%Y-%m-%d").to_string();
    let to = (end + Duration::days(1)).format("%Y-%m-%d").to_string();
    let rows = sqlx::query(
        "SELECT id, title, started_at, COALESCE(duration_seconds, 0) AS secs, started_by FROM meetings \
         WHERE ended_at IS NOT NULL AND substr(started_at, 1, 10) BETWEEN ? AND ?",
    )
    .bind(from)
    .bind(to)
    .fetch_all(pool)
    .await?;
    let mut out: Vec<(DateTime<Utc>, DaySource)> = rows
        .iter()
        .filter_map(|r| {
            let at = parse_ts(&r.get::<String, _>("started_at"))?;
            (at >= start && at < end).then(|| {
                (
                    at,
                    DaySource {
                        meeting_id: r.get("id"),
                        title: r.get("title"),
                        started_at: r.get("started_at"),
                        duration_seconds: r.get("secs"),
                        started_by: r.get("started_by"),
                    },
                )
            })
        })
        .collect();
    out.sort_by(|a, b| {
        b.1.duration_seconds
            .cmp(&a.1.duration_seconds)
            .then(a.0.cmp(&b.0))
    });
    out.truncate(MAX_SOURCES);
    out.sort_by(|a, b| a.0.cmp(&b.0));
    Ok(out.into_iter().map(|(_, s)| s).collect())
}

/// A recording's notes as one short text (summary, decisions, to-dos,
/// topics), if it has notes made after its last edit.
pub async fn fresh_notes(
    db: &crate::database::DatabaseManager,
    meeting_id: &str,
) -> Result<Option<String>, sqlx::Error> {
    let Some(n) = db.get_meeting_notes(meeting_id).await? else {
        return Ok(None);
    };
    if n.stale_after_edit {
        return Ok(None);
    }
    let list = |json: &Option<String>, keys: &[&str]| -> Vec<String> {
        let v: serde_json::Value = json
            .as_deref()
            .and_then(|j| serde_json::from_str(j).ok())
            .unwrap_or_default();
        v.as_array()
            .map(|a| {
                a.iter()
                    .filter_map(|x| match x {
                        serde_json::Value::String(s) => Some(s.clone()),
                        serde_json::Value::Object(o) => keys
                            .iter()
                            .find_map(|k| o.get(*k).and_then(|v| v.as_str()).map(str::to_string)),
                        _ => None,
                    })
                    .filter(|s| !s.trim().is_empty())
                    .collect()
            })
            .unwrap_or_default()
    };
    let mut text = n.summary.clone().unwrap_or_default().trim().to_string();
    for (label, items) in [
        ("Decided", list(&n.decisions, &["text", "decision"])),
        ("To-dos", list(&n.action_items, &["task", "text"])),
        ("Topics", list(&n.key_topics, &[])),
    ] {
        if !items.is_empty() {
            text.push_str(&format!("\n{}: {}", label, items.join("; ")));
        }
    }
    Ok(Some(text))
}

async fn typed_notes(
    conn: &mut SqliteConnection,
    meeting_id: &str,
) -> Result<Vec<String>, sqlx::Error> {
    let notes: Vec<Option<String>> = sqlx::query_scalar(
        "SELECT note FROM meeting_markers WHERE meeting_id = ? AND kind = 'note' ORDER BY ts ASC",
    )
    .bind(meeting_id)
    .fetch_all(&mut *conn)
    .await?;
    Ok(notes
        .into_iter()
        .flatten()
        .map(|n| n.trim().to_string())
        .filter(|n| !n.is_empty())
        .collect())
}

// ═══════════════════════════════════════════════════════════════════════════
// The request (pure)
// ═══════════════════════════════════════════════════════════════════════════

/// One recording in the request, referred to as `[R<n>]`.
#[derive(Debug, Clone, PartialEq)]
pub struct SourceText {
    pub meeting_id: String,
    pub title: String,
    pub started_local: DateTime<FixedOffset>,
    pub minutes: i64,
    pub always_on: bool,
    pub notes: String,
    pub typed: Vec<String>,
}

fn cut(s: &str, max: usize) -> String {
    let t = s.trim();
    if t.chars().count() <= max {
        return t.to_string();
    }
    let mut out: String = t.chars().take(max.saturating_sub(1)).collect();
    out.push('…');
    out
}

/// Characters of notes each recording gets in a model with this window.
pub fn notes_budget(context_tokens: usize, recordings: usize) -> usize {
    let answer = (context_tokens * 3 / 10).clamp(256, 2_000);
    let room = context_tokens.saturating_sub(answer + 600) * 3;
    (room / recordings.max(1))
        .saturating_sub(TYPED_CHARS / 2)
        .clamp(200, NOTES_CHARS)
}

/// The one request. Titles and notes are data; the recordings' ids never
/// appear (each is `[R<n>]`).
pub fn build_prompt(day: NaiveDate, items: &[SourceText], notes_chars: usize) -> String {
    let mut s = format!(
        "Write one page of notes for {} from the notes of that day's recordings below.\n\
Use Markdown with these sections, leaving out any that would be empty:\n\
## Decided\n## To-dos\n## Follow-ups\n## People\n## Conversations and meetings\n\
Under \"Conversations and meetings\" write one line per recording, in time order: its time, then a short line \
about it, then its reference, like \"- 9:14 AM: Planning the launch [R1]\".\n\
After anything that comes from a recording, put that recording's reference ([R1], [R2], …). Use only what the \
notes say; never invent people, dates or tasks. Text shown as [stricken from the record] was removed by the user: \
never guess at or mention what it said. Answer with the Markdown only.\n\nRECORDINGS:\n",
        day.format("%A, %B %-d")
    );
    for (i, it) in items.iter().enumerate() {
        s.push_str(&format!(
            "\n[R{}] {}, {} min, {}: \"{}\"\n",
            i + 1,
            it.started_local.format("%-I:%M %p"),
            it.minutes.max(1),
            if it.always_on {
                "Always on conversation"
            } else {
                "recording"
            },
            cut(&it.title, 200)
        ));
        if !it.notes.trim().is_empty() {
            s.push_str(&format!("NOTES: {}\n", cut(&it.notes, notes_chars)));
        }
        if !it.typed.is_empty() {
            s.push_str(&format!(
                "TYPED NOTES: {}\n",
                cut(&it.typed.join(" | "), TYPED_CHARS)
            ));
        }
    }
    s.push_str("\nYOUR DAY (Markdown):");
    s
}

/// The answer as stored: think blocks and fences removed, each `[R<n>]`
/// turned into a link to its recording (`[n](recording:<id>)`), unknown
/// references dropped. Err when nothing usable is left.
pub fn parse_answer(raw: &str, ids: &[String]) -> Result<String, String> {
    let mut text = raw.to_string();
    while let (Some(a), Some(b)) = (text.find("<think>"), text.find("</think>")) {
        if b < a {
            break;
        }
        text.replace_range(a..b + "</think>".len(), "");
    }
    if let Some(b) = text.find("</think>") {
        text = text[b + "</think>".len()..].to_string();
    }
    let mut t = text.trim();
    if t.starts_with("```") {
        t = t
            .trim_start_matches("```markdown")
            .trim_start_matches("```md")
            .trim_start_matches("```");
        t = t.trim_end().trim_end_matches("```");
    }
    let re = regex::Regex::new(r"\[R(\d{1,3})\]").expect("static pattern");
    let linked = re.replace_all(t.trim(), |c: &regex::Captures| {
        match c[1]
            .parse::<usize>()
            .ok()
            .and_then(|n| ids.get(n.checked_sub(1)?).map(|id| (n, id)))
        {
            Some((n, id)) => format!("[{}](recording:{})", n, id),
            None => String::new(),
        }
    });
    let out = cut(&linked, MAX_ANSWER_CHARS);
    if out.chars().filter(|c| c.is_alphanumeric()).count() < 10 {
        return Err("the answer was empty".into());
    }
    Ok(out)
}

// ═══════════════════════════════════════════════════════════════════════════
// Making and saving
// ═══════════════════════════════════════════════════════════════════════════

/// Where and how to make it.
pub struct MakeContext<'a> {
    pub today: NaiveDate,
    /// Local 00:00 of the day and of the next day
    pub day_start: DateTime<FixedOffset>,
    pub day_end: DateTime<FixedOffset>,
    /// The Meeting prompt for notes still to be made (Settings → AI)
    pub meeting_prompt: &'a str,
}

/// Days being made now (one run per day).
static RUNNING: once_cell::sync::Lazy<parking_lot::Mutex<std::collections::HashSet<String>>> =
    once_cell::sync::Lazy::new(Default::default);

struct RunGuard(String);
impl Drop for RunGuard {
    fn drop(&mut self) {
        RUNNING.lock().remove(&self.0);
    }
}

fn no_progress(_: crate::study::Progress) {}

/// Make (or make again) the Your day of `day`.
pub async fn make(
    c: &dyn Completer,
    db: &std::sync::Arc<crate::database::DatabaseManager>,
    day: &str,
    ctx: &MakeContext<'_>,
) -> Result<DayNote, DayError> {
    let date = parse_day(day, ctx.today)?;
    let day = date.format("%Y-%m-%d").to_string();
    if !RUNNING.lock().insert(day.clone()) {
        return Err(DayError::Busy);
    }
    let _guard = RunGuard(day.clone());
    let pool = db.pool();
    let sources = day_recordings(
        pool,
        ctx.day_start.with_timezone(&Utc),
        ctx.day_end.with_timezone(&Utc),
    )
    .await?;
    if sources.is_empty() {
        return Err(DayError::NoRecordings);
    }
    // Each recording's notes first (the same prompt per type as Make notes)
    for s in &sources {
        if fresh_notes(db, &s.meeting_id).await?.is_some() {
            continue;
        }
        match crate::meeting_notes::generate_and_save(
            c,
            db,
            &s.meeting_id,
            ctx.meeting_prompt,
            "auto-report",
            &no_progress,
        )
        .await
        {
            Ok(_) => {}
            Err(e) if e.starts_with("PRO_REQUIRED") || e.starts_with("CONSENT_REQUIRED") => {
                return Err(DayError::Gate(e));
            }
            Err(e) => log::info!(
                "Your day: no new notes for {} ({})",
                s.meeting_id,
                crate::meeting_notes::run::failure_kind(&e)
            ),
        }
    }
    // What the request is made from, and each source's fingerprint
    let offset = *ctx.day_start.offset();
    let mut items = Vec::new();
    let mut prints = Vec::new();
    {
        let mut conn = pool.acquire().await?;
        for s in &sources {
            let input = crate::study::load_input_conn(&mut conn, &s.meeting_id)
                .await
                .map_err(|_| DayError::Changed)?;
            let notes = fresh_notes(db, &s.meeting_id).await?.unwrap_or_default();
            let typed = typed_notes(&mut conn, &s.meeting_id).await?;
            if notes.is_empty() && typed.is_empty() {
                continue;
            }
            prints.push((s.meeting_id.clone(), input.fingerprint()));
            items.push(SourceText {
                meeting_id: s.meeting_id.clone(),
                title: s.title.clone(),
                started_local: parse_ts(&s.started_at)
                    .unwrap_or_else(Utc::now)
                    .with_timezone(&offset),
                minutes: s.duration_seconds / 60,
                always_on: s.started_by.as_deref() == Some(crate::always_on::STARTED_BY),
                notes,
                typed,
            });
        }
    }
    if items.is_empty() {
        return Err(DayError::NothingToUse);
    }
    let ctx_tokens = c.context_tokens();
    let prompt = build_prompt(date, &items, notes_budget(ctx_tokens, items.len()));
    let opts = Opts {
        max_tokens: (ctx_tokens * 3 / 10).clamp(256, 2_000) as u32,
        temperature: Some(0.3),
    };
    let raw = c
        .complete(vec![Msg::user(prompt)], opts)
        .await
        .map_err(DayError::Ai)?;
    let ids: Vec<String> = items.iter().map(|i| i.meeting_id.clone()).collect();
    let markdown = parse_answer(&raw, &ids).map_err(DayError::Failed)?;
    save_checked(pool, &day, &markdown, &prints).await?;
    log::info!(
        "Your day: made for {} from {} recordings",
        day,
        prints.len()
    );
    get(pool, &day).await?.ok_or(DayError::Changed)
}

/// Save in one `BEGIN IMMEDIATE` transaction, after checking every source
/// still reads exactly as it did (the study guide's pattern): a Your day
/// made from text that has since been deleted or stricken is never written.
pub async fn save_checked(
    pool: &Pool<Sqlite>,
    day: &str,
    markdown: &str,
    sources: &[(String, String)],
) -> Result<(), DayError> {
    let mut conn = pool.acquire().await?;
    sqlx::query("BEGIN IMMEDIATE").execute(&mut *conn).await?;
    let result = save_locked(&mut conn, day, markdown, sources).await;
    let end = if result.is_ok() { "COMMIT" } else { "ROLLBACK" };
    match sqlx::query(end).execute(&mut *conn).await {
        Ok(_) => result,
        Err(e) => {
            // Never hand a connection with an open transaction back to the pool
            use sqlx::Connection;
            let _ = conn.detach().close().await;
            result.and(Err(DayError::Db(e.to_string())))
        }
    }
}

async fn save_locked(
    conn: &mut SqliteConnection,
    day: &str,
    markdown: &str,
    sources: &[(String, String)],
) -> Result<(), DayError> {
    for (id, print) in sources {
        if crate::study::has_pending_delete(conn, id)
            .await
            .map_err(DayError::Db)?
        {
            return Err(DayError::Changed);
        }
        let now = crate::study::load_input_conn(conn, id)
            .await
            .map_err(|_| DayError::Changed)?;
        if now.fingerprint() != *print {
            return Err(DayError::Changed);
        }
    }
    sqlx::query("DELETE FROM day_note_sources WHERE day_note_id IN (SELECT id FROM day_notes WHERE day = ?)")
        .bind(day)
        .execute(&mut *conn)
        .await?;
    sqlx::query("DELETE FROM day_notes WHERE day = ?")
        .bind(day)
        .execute(&mut *conn)
        .await?;
    let id = uuid::Uuid::new_v4().to_string();
    sqlx::query(
        "INSERT INTO day_notes (id, day, markdown, model_used, created_at, removed_note) VALUES (?, ?, ?, ?, ?, NULL)",
    )
    .bind(&id)
    .bind(day)
    .bind(markdown)
    .bind(LABEL)
    .bind(Utc::now().to_rfc3339())
    .execute(&mut *conn)
    .await?;
    for (meeting_id, _) in sources {
        sqlx::query(
            "INSERT OR IGNORE INTO day_note_sources (day_note_id, meeting_id) VALUES (?, ?)",
        )
        .bind(&id)
        .bind(meeting_id)
        .execute(&mut *conn)
        .await?;
        // Used in a Your day counts as opened: "90 days if unused" keeps the
        // conversation, and the field syncs, so on the other device too
        sqlx::query("UPDATE meetings SET opened_at = ? WHERE id = ? AND started_by = ? AND opened_at IS NULL")
            .bind(Utc::now().to_rfc3339())
            .bind(meeting_id)
            .bind(crate::always_on::STARTED_BY)
            .execute(&mut *conn)
            .await?;
    }
    Ok(())
}

// ═══════════════════════════════════════════════════════════════════════════
// The purge (docs/REDACTION.md step 5)
// ═══════════════════════════════════════════════════════════════════════════

/// A Delete or Strike of transcript text, a time range or the whole
/// recording `meeting_id`: every Your day made from it is deleted and the
/// day keeps the "removed" marker. Runs in the action's transaction, on the
/// live database and on each app backup; schema-tolerant (an old backup
/// may not have the tables).
pub async fn purge_for_meeting(
    conn: &mut SqliteConnection,
    meeting_id: &str,
) -> Result<u64, sqlx::Error> {
    if !has_table(conn, "day_notes").await? || !has_table(conn, "day_note_sources").await? {
        return Ok(0);
    }
    let notes: Vec<String> = sqlx::query_scalar(
        "SELECT DISTINCT day_note_id FROM day_note_sources WHERE meeting_id = ?",
    )
    .bind(meeting_id)
    .fetch_all(&mut *conn)
    .await?;
    for id in &notes {
        sqlx::query(
            "UPDATE day_notes SET markdown = '', model_used = NULL, removed_note = ? WHERE id = ?",
        )
        .bind(REMOVED)
        .bind(id)
        .execute(&mut *conn)
        .await?;
        sqlx::query("DELETE FROM day_note_sources WHERE day_note_id = ?")
            .bind(id)
            .execute(&mut *conn)
            .await?;
    }
    if !notes.is_empty() {
        if let Some(app) = crate::notifications::app() {
            use tauri::Emitter;
            let _ = app.emit(CHANGED_EVENT, ());
        }
    }
    Ok(notes.len() as u64)
}

/// The Delete/Strike preview's lines: "Your day for Dec 3, made from this
/// recording: deleted; make it again after the edit".
pub async fn preview_lines(conn: &mut SqliteConnection, meeting_id: &str) -> Vec<String> {
    if !matches!(has_table(conn, "day_note_sources").await, Ok(true)) {
        return Vec::new();
    }
    let days: Vec<String> = sqlx::query_scalar(
        "SELECT d.day FROM day_notes d JOIN day_note_sources s ON s.day_note_id = d.id \
         WHERE s.meeting_id = ? AND d.markdown != '' ORDER BY d.day",
    )
    .bind(meeting_id)
    .fetch_all(&mut *conn)
    .await
    .unwrap_or_default();
    days.iter()
        .filter_map(|d| NaiveDate::parse_from_str(d, "%Y-%m-%d").ok())
        .map(|d| {
            format!(
                "Your day for {}, made from this recording: deleted; make it again after the edit",
                d.format("%b %-d")
            )
        })
        .collect()
}

// ═══════════════════════════════════════════════════════════════════════════
// Sending
// ═══════════════════════════════════════════════════════════════════════════

/// The owner clicked Make Your day: one request through the single AI gate.
pub struct ClickCompleter;

#[async_trait::async_trait]
impl Completer for ClickCompleter {
    async fn complete(&self, msgs: Vec<Msg>, opts: Opts) -> Result<String, AiError> {
        crate::ai::client::complete(crate::ai::Kind::Text, msgs, opts).await
    }
    fn context_tokens(&self) -> usize {
        crate::study::LiveCompleter.context_tokens()
    }
}

/// The local day `date` as 00:00 to the next 00:00 in this Mac's time zone.
pub fn local_bounds(date: NaiveDate) -> (DateTime<FixedOffset>, DateTime<FixedOffset>) {
    use chrono::TimeZone;
    let noon = date.and_hms_opt(12, 0, 0).unwrap_or_default();
    let at = chrono::Local
        .from_local_datetime(&noon)
        .earliest()
        .map(|t| t.fixed_offset())
        .unwrap_or_else(|| noon.and_utc().fixed_offset());
    crate::autorecord::live::local_day_bounds(at)
}

/// Make Your day in the app (the command and the automatic run).
pub async fn make_in_app(
    app: &tauri::AppHandle,
    day: &str,
    c: &dyn Completer,
) -> Result<DayNote, DayError> {
    use tauri::{Emitter, Manager};
    let state = app
        .try_state::<crate::AppState>()
        .ok_or_else(|| DayError::Db("noFriction is still starting".into()))?;
    let today = chrono::Local::now().date_naive();
    let date = parse_day(day, today)?;
    let (day_start, day_end) = local_bounds(date);
    let prompt = state
        .settings
        .get_all()
        .await
        .map(|s| s.meeting_report_prompt)
        .unwrap_or_else(|_| crate::settings::DEFAULT_REPORT_PROMPT.to_string());
    let ctx = MakeContext {
        today,
        day_start,
        day_end,
        meeting_prompt: &prompt,
    };
    let out = make(c, &state.database, day, &ctx).await;
    let _ = app.emit(
        CHANGED_EVENT,
        serde_json::json!({ "day": date.format("%Y-%m-%d").to_string() }),
    );
    out
}

// ═══════════════════════════════════════════════════════════════════════════
// Automatically (§5.7)
// ═══════════════════════════════════════════════════════════════════════════

/// Your day by itself, under the automatic-notes rules (Make notes
/// automatically on, AI set up; Pro and consent are checked by the gate,
/// a refusal just means none): for day D when Today's plan for D+1 is made,
/// or at the start of quiet hours on D. Never over one that exists or was
/// removed, once per day per run.
pub mod auto {
    use super::*;
    use chrono::NaiveTime;
    use once_cell::sync::Lazy;
    use parking_lot::Mutex;
    use std::collections::HashSet;

    static TRIED: Lazy<Mutex<HashSet<String>>> = Lazy::new(Default::default);
    static WAS_QUIET: Mutex<Option<bool>> = Mutex::new(None);

    /// The days due now (pure): yesterday once today's plan exists; the
    /// quiet-hours day when quiet hours just started (a start before noon
    /// belongs to the evening before).
    pub fn due_days(
        today: NaiveDate,
        last_plan_day: Option<&str>,
        quiet_started_at: Option<NaiveTime>,
    ) -> Vec<NaiveDate> {
        let mut out = Vec::new();
        let yesterday = today - Duration::days(1);
        if last_plan_day == Some(today.format("%Y-%m-%d").to_string().as_str()) {
            out.push(yesterday);
        }
        if let Some(t) = quiet_started_at {
            let d = if t < NaiveTime::from_hms_opt(12, 0, 0).unwrap_or_default() {
                yesterday
            } else {
                today
            };
            if !out.contains(&d) {
                out.push(d);
            }
        }
        out
    }

    /// The Up next loop's tick.
    pub async fn tick_app(app: &tauri::AppHandle) {
        use tauri::Manager;
        let Some(state) = app.try_state::<crate::AppState>() else {
            return;
        };
        let now = chrono::Local::now().fixed_offset();
        let quiet_value = state
            .settings
            .get(crate::always_on::QUIET_HOURS_SETTING)
            .await
            .ok()
            .flatten()
            .unwrap_or_else(|| "off".into());
        let quiet = crate::always_on::in_quiet_hours(&quiet_value, now).unwrap_or(false);
        let started = {
            let mut was = WAS_QUIET.lock();
            let s = *was == Some(false) && quiet;
            *was = Some(quiet);
            s
        };
        let last_plan = state
            .settings
            .get(crate::autorecord::LAST_PLAN_DAY_SETTING)
            .await
            .ok()
            .flatten();
        let mut days: Vec<String> = due_days(
            now.date_naive(),
            last_plan.as_deref(),
            started.then(|| now.time()),
        )
        .iter()
        .map(|d| d.format("%Y-%m-%d").to_string())
        .collect();
        // Not tried yet this run (a setting turned on later still counts)
        days.retain(|d| !TRIED.lock().contains(d));
        if days.is_empty() {
            return;
        }
        let on = state
            .settings
            .get_all()
            .await
            .map(|s| s.auto_generate_report)
            .unwrap_or(false);
        if !on || !crate::ai::is_ready(crate::ai::Kind::Text) {
            return;
        }
        for day in days {
            if !TRIED.lock().insert(day.clone()) {
                continue;
            }
            match get(state.database.pool(), &day).await {
                Ok(None) => {}
                _ => continue,
            }
            let app = app.clone();
            tauri::async_runtime::spawn(async move {
                match make_in_app(&app, &day, &crate::study::BackgroundCompleter).await {
                    Ok(_) => log::info!("Your day: made by itself for {}", day),
                    Err(e) => log::info!(
                        "Your day: not made by itself for {} ({})",
                        day,
                        failure_kind(&e)
                    ),
                }
            });
        }
    }
}

#[cfg(test)]
mod tests;
