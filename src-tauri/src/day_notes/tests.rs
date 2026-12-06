//! Your day: what it's made from, the one request, the fingerprint check,
//! and the purge from every Delete and Strike, live and in backups. The AI
//! is always a mock here; no endpoint is called.
use super::*;
use crate::database::DatabaseManager;
use crate::redaction::time_range::{self, MsRange};
use crate::redaction::{self as rd, RedactionEnv, WordTarget};
use parking_lot::Mutex;
use sqlx::ConnectOptions;
use std::path::PathBuf;
use std::sync::Arc;

struct Fx {
    db: Arc<DatabaseManager>,
    dir: PathBuf,
    env: RedactionEnv,
    db_path: PathBuf,
}

impl Drop for Fx {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.dir);
    }
}

async fn fx() -> Fx {
    let dir = std::env::temp_dir().join(format!("nf-your-day-{}", uuid::Uuid::new_v4()));
    let data = dir.join("data");
    std::fs::create_dir_all(&data).unwrap();
    let db_path = data.join("nofriction_meetings.db");
    let db = DatabaseManager::new(&db_path).await.unwrap();
    db.run_migrations().await.unwrap();
    let env = RedactionEnv {
        app_data_dir: data,
        cache_dir: dir.join("cache"),
        video_enabled: false,
        recording_meetings: Vec::new(),
    };
    Fx {
        db: Arc::new(db),
        dir,
        env,
        db_path,
    }
}

fn t(s: &str) -> DateTime<Utc> {
    DateTime::parse_from_rfc3339(s).unwrap().with_timezone(&Utc)
}

/// A finished recording starting at `start`, `secs` long, with lines at
/// their offsets.
async fn rec(f: &Fx, id: &str, start: &str, secs: i64, by: Option<&str>, lines: &[(i64, &str)]) {
    let at = t(start);
    f.db.create_meeting(id, &format!("Recording {}", id))
        .await
        .unwrap();
    sqlx::query("UPDATE meetings SET started_at = ?, ended_at = ?, duration_seconds = ?, started_by = ? WHERE id = ?")
        .bind(at.to_rfc3339())
        .bind((at + Duration::seconds(secs)).to_rfc3339())
        .bind(secs)
        .bind(by)
        .bind(id)
        .execute(f.db.pool())
        .await
        .unwrap();
    for (s, text) in lines {
        f.db.add_transcript_at(id, text, None, true, 0.9, at + Duration::seconds(*s))
            .await
            .unwrap();
    }
}

fn ctx(prompt: &str) -> MakeContext<'_> {
    MakeContext {
        today: NaiveDate::from_ymd_opt(2026, 12, 3).unwrap(),
        day_start: DateTime::parse_from_rfc3339("2026-12-03T00:00:00-08:00").unwrap(),
        day_end: DateTime::parse_from_rfc3339("2026-12-04T00:00:00-08:00").unwrap(),
        meeting_prompt: prompt,
    }
}

const NOTES_JSON: &str = r#"{"summary": "They planned the launch.", "key_topics": ["Launch"], "decisions": [{"text": "Ship on Friday"}], "action_items": [{"task": "Email Dana", "assignee": null}], "participants": []}"#;
const DAY_MD: &str = "## Decided\n- Ship on Friday [R1]\n## Conversations and meetings\n- 9:00 AM: Launch planning [R1]\n- 2:00 PM: A quick chat [R2] [R9]";

struct Mock {
    calls: Mutex<Vec<String>>,
    answer: String,
    /// SQL run once during the Your day request (an edit made meanwhile)
    edit: Mutex<Option<(Arc<DatabaseManager>, String)>>,
}

impl Mock {
    fn new() -> Self {
        Self {
            calls: Mutex::new(Vec::new()),
            answer: DAY_MD.into(),
            edit: Mutex::new(None),
        }
    }
    fn day_requests(&self) -> Vec<String> {
        self.calls
            .lock()
            .iter()
            .filter(|c| c.starts_with("Write one page"))
            .cloned()
            .collect()
    }
    fn notes_requests(&self) -> usize {
        self.calls
            .lock()
            .iter()
            .filter(|c| c.contains("JSON RESPONSE:"))
            .count()
    }
}

#[async_trait::async_trait]
impl Completer for Mock {
    async fn complete(&self, msgs: Vec<Msg>, _opts: Opts) -> Result<String, AiError> {
        let text = msgs.iter().map(|m| m.text()).collect::<Vec<_>>().join("\n");
        self.calls.lock().push(text.clone());
        if text.contains("JSON RESPONSE:") {
            return Ok(NOTES_JSON.into());
        }
        let edit = self.edit.lock().take();
        if let Some((db, sql)) = edit {
            sqlx::query(&sql).execute(db.pool()).await.unwrap();
        }
        Ok(self.answer.clone())
    }
    fn context_tokens(&self) -> usize {
        32_768
    }
}

async fn day_row(pool: &Pool<Sqlite>) -> Option<(String, Option<String>)> {
    sqlx::query_as("SELECT markdown, removed_note FROM day_notes WHERE day = '2026-12-03'")
        .fetch_optional(pool)
        .await
        .unwrap()
}

#[test]
fn days_are_checked() {
    let today = NaiveDate::from_ymd_opt(2026, 12, 3).unwrap();
    assert_eq!(parse_day("2026-12-03", today), Ok(today));
    assert!(parse_day(" 2026-09-04 ", today).is_ok(), "90 days back");
    for bad in [
        "2026-09-03",
        "2026-12-04",
        "2026-12-3",
        "12/03/2026",
        "",
        "2026-13-01",
        "today",
    ] {
        assert_eq!(parse_day(bad, today), Err(DayError::Invalid), "{:?}", bad);
    }
    assert_eq!(DayError::Invalid.to_string(), "INVALID: day");
    assert!(DayError::Changed
        .to_string()
        .starts_with("SOURCE_CHANGED: A recording changed"));
    assert!(DayError::Ai(AiError::ProRequired)
        .to_string()
        .starts_with("PRO_REQUIRED"));
    assert!(DayError::Ai(AiError::ConsentRequired("custom".into()))
        .to_string()
        .starts_with("CONSENT_REQUIRED"));
    assert!(DayError::Ai(AiError::Unreachable("x".into()))
        .to_string()
        .starts_with("AI_FAILED: Couldn't make Your day"));
}

#[test]
fn the_answer_is_linked_and_checked() {
    let ids = vec!["id-a".to_string(), "id-b".to_string()];
    let out = parse_answer(
        &format!("<think>plan [R1]</think>```markdown\n{}\n```", DAY_MD),
        &ids,
    )
    .unwrap();
    assert!(out.starts_with("## Decided"), "{}", out);
    assert!(out.contains("Ship on Friday [1](recording:id-a)"));
    assert!(out.contains("[2](recording:id-b)"));
    assert!(
        !out.contains("[R9]") && !out.contains("R9"),
        "an unknown reference is dropped: {}",
        out
    );
    assert!(parse_answer("", &ids).is_err());
    assert!(parse_answer("```\n```", &ids).is_err());
    assert!(parse_answer("<think>only thinking</think>", &ids).is_err());

    let items = vec![SourceText {
        meeting_id: "id-a".into(),
        title: "Launch".into(),
        started_local: DateTime::parse_from_rfc3339("2026-12-03T09:14:00-08:00").unwrap(),
        minutes: 30,
        always_on: true,
        notes: "n".repeat(5_000),
        typed: vec!["t".repeat(2_000)],
    }];
    let p = build_prompt(NaiveDate::from_ymd_opt(2026, 12, 3).unwrap(), &items, 1_500);
    assert!(p.contains("Thursday, December 3"));
    assert!(p.contains("[R1] 9:14 AM, 30 min, Always on conversation: \"Launch\""));
    assert!(!p.contains("id-a"), "ids never go to the AI");
    let notes_line = p.lines().find(|l| l.starts_with("NOTES: ")).unwrap();
    assert_eq!(notes_line.chars().count(), "NOTES: ".len() + 1_500);
    let typed_line = p.lines().find(|l| l.starts_with("TYPED NOTES: ")).unwrap();
    assert_eq!(
        typed_line.chars().count(),
        "TYPED NOTES: ".len() + TYPED_CHARS
    );
    assert_eq!(notes_budget(200_000, 40), NOTES_CHARS);
    assert_eq!(
        notes_budget(4_096, 40),
        200,
        "a small model gets less of each"
    );
}

#[tokio::test]
async fn notes_first_then_one_request_linking_each_recording() {
    let f = fx().await;
    rec(
        &f,
        "a",
        "2026-12-03T17:00:00Z",
        1_800,
        None,
        &[
            (10, "we ship the launch on friday"),
            (60, "dana sends the email"),
        ],
    )
    .await;
    rec(
        &f,
        "b",
        "2026-12-03T22:00:00Z",
        600,
        Some("always_on"),
        &[(5, "quick chat about lunch")],
    )
    .await;
    crate::markers::add(
        f.db.pool(),
        "b",
        t("2026-12-03T22:01:00Z"),
        Some("note"),
        Some("call the caterer"),
        false,
    )
    .await
    .unwrap();
    rec(
        &f,
        "yesterday",
        "2026-12-02T17:00:00Z",
        900,
        None,
        &[(5, "old news")],
    )
    .await;
    // Still recording: not part of the day yet
    f.db.create_meeting("open", "Open").await.unwrap();
    sqlx::query("UPDATE meetings SET started_at = '2026-12-03T23:00:00+00:00' WHERE id = 'open'")
        .execute(f.db.pool())
        .await
        .unwrap();

    let m = Mock::new();
    let note = make(&m, &f.db, "2026-12-03", &ctx("MEETING PROMPT"))
        .await
        .unwrap();
    assert_eq!(m.notes_requests(), 2, "each recording's notes first");
    let reqs = m.day_requests();
    assert_eq!(reqs.len(), 1, "one Your day request");
    let r = &reqs[0];
    assert!(
        r.contains("[R1] 9:00 AM, 30 min, recording: \"Recording a\""),
        "{}",
        r
    );
    assert!(
        r.contains("[R2] 2:00 PM, 10 min, Always on conversation"),
        "{}",
        r
    );
    assert!(
        r.contains("NOTES: They planned the launch.\nDecided: Ship on Friday"),
        "{}",
        r
    );
    assert!(r.contains("To-dos: Email Dana"));
    assert!(r.contains("TYPED NOTES: call the caterer"));
    assert!(!r.contains("old news") && !r.contains("Recording yesterday") && !r.contains("Open\""));
    for id in ["\"a\"", "\"b\""] {
        assert!(!r.contains(&format!("recording:{}", id)));
    }
    let md = note.markdown.unwrap();
    assert!(
        md.contains("[1](recording:a)") && md.contains("[2](recording:b)"),
        "{}",
        md
    );
    assert_eq!(
        note.sources
            .iter()
            .map(|s| s.meeting_id.as_str())
            .collect::<Vec<_>>(),
        vec!["a", "b"]
    );
    assert!(!note.removed);
    // Used in Your day counts as opened for Always on ("90 days if unused", synced)
    let opened = |id: &'static str| {
        let pool = f.db.pool().clone();
        async move {
            sqlx::query_scalar::<_, Option<String>>("SELECT opened_at FROM meetings WHERE id = ?")
                .bind(id)
                .fetch_one(&pool)
                .await
                .unwrap()
        }
    };
    assert!(opened("b").await.is_some(), "the Always on conversation");
    assert!(opened("a").await.is_none(), "only Always on");

    // Make again: the notes are fresh, so only the Your day request
    let m2 = Mock::new();
    make(&m2, &f.db, "2026-12-03", &ctx("MEETING PROMPT"))
        .await
        .unwrap();
    assert_eq!((m2.notes_requests(), m2.day_requests().len()), (0, 1));
    let rows: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM day_notes")
        .fetch_one(f.db.pool())
        .await
        .unwrap();
    assert_eq!(rows, 1, "one Your day per day");

    // A day without recordings
    assert_eq!(
        make(
            &Mock::new(),
            &f.db,
            "2026-12-01",
            &MakeContext {
                day_start: DateTime::parse_from_rfc3339("2026-12-01T00:00:00-08:00").unwrap(),
                day_end: DateTime::parse_from_rfc3339("2026-12-02T00:00:00-08:00").unwrap(),
                ..ctx("P")
            }
        )
        .await
        .err(),
        Some(DayError::NoRecordings)
    );
}

#[tokio::test]
async fn the_40_longest_recordings_in_time_order() {
    let f = fx().await;
    for i in 0..45i64 {
        let start = t("2026-12-03T09:00:00Z") + Duration::minutes(i * 10);
        rec(
            &f,
            &format!("r{:02}", i),
            &start.to_rfc3339(),
            60 + i,
            None,
            &[],
        )
        .await;
    }
    let got = day_recordings(
        f.db.pool(),
        t("2026-12-03T08:00:00Z"),
        t("2026-12-04T08:00:00Z"),
    )
    .await
    .unwrap();
    assert_eq!(got.len(), MAX_SOURCES);
    assert_eq!(
        got.first().unwrap().meeting_id,
        "r05",
        "the five shortest are left out"
    );
    assert_eq!(got.last().unwrap().meeting_id, "r44");
    assert!(got.windows(2).all(|w| w[0].started_at < w[1].started_at));
}

#[tokio::test]
async fn a_source_changing_while_it_is_made_refuses_the_save() {
    // Another day than the other tests (one run per day, process-wide)
    let f = fx().await;
    rec(
        &f,
        "a",
        "2026-12-02T17:00:00Z",
        1_800,
        None,
        &[(10, "the secret plan")],
    )
    .await;
    let dec2 = MakeContext {
        day_start: DateTime::parse_from_rfc3339("2026-12-02T00:00:00-08:00").unwrap(),
        day_end: DateTime::parse_from_rfc3339("2026-12-03T00:00:00-08:00").unwrap(),
        ..ctx("P")
    };
    let row = || async {
        sqlx::query_scalar::<_, String>("SELECT markdown FROM day_notes WHERE day = '2026-12-02'")
            .fetch_optional(f.db.pool())
            .await
            .unwrap()
    };
    let m = Mock::new();
    *m.edit.lock() = Some((
        f.db.clone(),
        "UPDATE transcripts SET text = 'the [stricken] plan' WHERE meeting_id = 'a'".into(),
    ));
    assert_eq!(
        make(&m, &f.db, "2026-12-02", &dec2).await.err(),
        Some(DayError::Changed)
    );
    assert_eq!(row().await, None, "nothing saved");
    // One run per day at a time
    RUNNING.lock().insert("2026-12-02".into());
    assert_eq!(
        make(&Mock::new(), &f.db, "2026-12-02", &dec2).await.err(),
        Some(DayError::Busy)
    );
    RUNNING.lock().remove("2026-12-02");
    make(&Mock::new(), &f.db, "2026-12-02", &dec2)
        .await
        .unwrap();
    assert!(row().await.unwrap().contains("Ship on Friday"));
}

// ─── The purge ──────────────────────────────────────────────────────────────

/// m1 (made from) and m2 (made from) and m3 (not), each with one line.
async fn day_from(f: &Fx) -> (i64, i64) {
    rec(f, "m1", "2026-12-03T17:00:00Z", 600, None, &[]).await;
    rec(
        f,
        "m2",
        "2026-12-03T18:00:00Z",
        600,
        Some("always_on"),
        &[(5, "lunch at noon")],
    )
    .await;
    rec(
        f,
        "m3",
        "2026-12-03T19:00:00Z",
        600,
        None,
        &[(5, "unrelated words here")],
    )
    .await;
    let id1 =
        f.db.add_transcript_at(
            "m1",
            "the osmosis secret moves water",
            None,
            true,
            0.9,
            t("2026-12-03T17:01:00Z"),
        )
        .await
        .unwrap();
    let id3: i64 = sqlx::query_scalar("SELECT id FROM transcripts WHERE meeting_id = 'm3'")
        .fetch_one(f.db.pool())
        .await
        .unwrap();
    make_note(f).await;
    (id1, id3)
}

async fn make_note(f: &Fx) {
    let mut conn = f.db.pool().acquire().await.unwrap();
    let mut prints = Vec::new();
    for id in ["m1", "m2"] {
        prints.push((
            id.to_string(),
            crate::study::load_input_conn(&mut conn, id)
                .await
                .unwrap()
                .fingerprint(),
        ));
    }
    drop(conn);
    save_checked(
        f.db.pool(),
        "2026-12-03",
        "## Decided\n- osmosis [1](recording:m1)",
        &prints,
    )
    .await
    .unwrap();
}

async fn removed(f: &Fx) -> bool {
    match day_row(f.db.pool()).await {
        Some((md, removed)) => {
            assert_eq!(
                md.is_empty(),
                removed.is_some(),
                "the text goes when the marker is set"
            );
            removed.as_deref() == Some(REMOVED)
        }
        None => panic!("the day keeps its marker row"),
    }
}

fn span(hay: &str, needle: &str) -> (usize, usize) {
    let b = hay.find(needle).unwrap();
    let s = hay[..b].encode_utf16().count();
    (s, s + needle.encode_utf16().count())
}

fn words(meeting: &str, id: i64, start: usize, end: usize, whole: bool) -> WordTarget {
    WordTarget {
        meeting_id: meeting.into(),
        transcript_id: id,
        start,
        end,
        expected_text: None,
        whole_line: whole,
    }
}

#[tokio::test]
async fn strike_and_delete_of_words_and_lines_remove_it() {
    // Strike words
    let f = fx().await;
    let (id1, id3) = day_from(&f).await;
    // A recording it wasn't made from: kept
    let (s, e) = span("unrelated words here", "words");
    rd::strike_words(f.db.pool(), &f.env, &words("m3", id3, s, e, false), None)
        .await
        .unwrap();
    assert!(!removed(&f).await);
    let (s, e) = span("the osmosis secret moves water", "secret");
    rd::strike_words(f.db.pool(), &f.env, &words("m1", id1, s, e, false), None)
        .await
        .unwrap();
    assert!(removed(&f).await, "strike");
    let note = get(f.db.pool(), "2026-12-03").await.unwrap().unwrap();
    assert!(note.removed && note.markdown.is_none() && note.sources.is_empty());

    // Delete words: the undo window keeps it, the commit removes it
    let f = fx().await;
    let (id1, _) = day_from(&f).await;
    let (s, e) = span("the osmosis secret moves water", "water");
    let p = rd::request_delete_words(f.db.pool(), &f.env, &words("m1", id1, s, e, false))
        .await
        .unwrap();
    assert!(!removed(&f).await, "the undo window keeps it");
    rd::commit_pending(f.db.pool(), &f.env, &p.id)
        .await
        .unwrap();
    assert!(removed(&f).await, "delete words");

    // Delete a whole line
    let f = fx().await;
    let (id1, _) = day_from(&f).await;
    let p = rd::request_delete_words(f.db.pool(), &f.env, &words("m1", id1, 0, 0, true))
        .await
        .unwrap();
    rd::commit_pending(f.db.pool(), &f.env, &p.id)
        .await
        .unwrap();
    assert!(removed(&f).await, "delete line");

    // Made again after the edit: a fresh note, no marker
    make_note(&f).await;
    assert!(!removed(&f).await);
}

#[tokio::test]
async fn time_ranges_and_whole_recordings_remove_it_and_screen_edits_keep_it() {
    // Time range delete (the preview says so)
    let f = fx().await;
    day_from(&f).await;
    let range = [MsRange {
        start_ms: 55_000,
        end_ms: 70_000,
    }];
    let preview = time_range::preview_time_ranges(f.db.pool(), &f.env, "m1", &range)
        .await
        .unwrap();
    assert!(
        preview.items.iter().any(|i| i == "Your day for Dec 3, made from this recording: deleted; make it again after the edit"),
        "{:?}",
        preview.items
    );
    let p = time_range::request_delete_time_ranges(
        f.db.pool(),
        &f.env,
        "m1",
        &range,
        Some(preview.counts),
    )
    .await
    .unwrap();
    rd::commit_pending(f.db.pool(), &f.env, &p.id)
        .await
        .unwrap();
    assert!(removed(&f).await, "time range delete");

    // Time range strike
    let f = fx().await;
    day_from(&f).await;
    time_range::strike_time_ranges(
        f.db.pool(),
        &f.env,
        "m2",
        &[MsRange {
            start_ms: 0,
            end_ms: 10_000,
        }],
        None,
        None,
    )
    .await
    .unwrap();
    assert!(removed(&f).await, "time range strike");

    // Delete the whole recording
    let f = fx().await;
    day_from(&f).await;
    f.db.delete_meeting("m2").await.unwrap();
    assert!(removed(&f).await, "whole recording");

    // Screens only: it is made from text, so it stays
    let f = fx().await;
    day_from(&f).await;
    sqlx::query("INSERT INTO frames (meeting_id, timestamp, frame_number, file_path) VALUES ('m1', ?, 1, '')")
        .bind(t("2026-12-03T17:05:00Z").to_rfc3339())
        .execute(f.db.pool())
        .await
        .unwrap();
    let range = [MsRange {
        start_ms: 295_000,
        end_ms: 305_000,
    }];
    let preview = time_range::preview_time_ranges(f.db.pool(), &f.env, "m1", &range)
        .await
        .unwrap();
    assert_eq!(preview.counts.screens, 1);
    let p = time_range::request_delete_time_ranges(
        f.db.pool(),
        &f.env,
        "m1",
        &range,
        Some(preview.counts),
    )
    .await
    .unwrap();
    rd::commit_pending(f.db.pool(), &f.env, &p.id)
        .await
        .unwrap();
    assert!(!removed(&f).await, "screen-only edits keep it");
}

async fn backup_row(copy: &std::path::Path) -> (String, Option<String>) {
    let mut c = sqlx::sqlite::SqliteConnectOptions::new()
        .filename(copy)
        .connect()
        .await
        .unwrap();
    let row =
        sqlx::query_as("SELECT markdown, removed_note FROM day_notes WHERE day = '2026-12-03'")
            .fetch_one(&mut c)
            .await
            .unwrap();
    use sqlx::Connection;
    c.close().await.unwrap();
    row
}

async fn backup(f: &Fx) -> PathBuf {
    rd::wal_checkpoint_truncate(f.db.pool()).await.unwrap();
    let bdir = f.env.app_data_dir.join("backups");
    std::fs::create_dir_all(&bdir).unwrap();
    let copy = bdir.join("copy.db");
    std::fs::copy(&f.db_path, &copy).unwrap();
    copy
}

#[tokio::test]
async fn backups_lose_it_too() {
    // Strike words
    let f = fx().await;
    let (id1, _) = day_from(&f).await;
    let copy = backup(&f).await;
    assert!(backup_row(&copy).await.0.contains("osmosis"));
    let (s, e) = span("the osmosis secret moves water", "secret");
    let out = rd::strike_words(f.db.pool(), &f.env, &words("m1", id1, s, e, false), None)
        .await
        .unwrap();
    assert_eq!(
        (out.backups_purged, out.backups_deleted),
        (1, 0),
        "{:?}",
        out.warnings
    );
    assert_eq!(
        backup_row(&copy).await,
        (String::new(), Some(REMOVED.to_string()))
    );

    // A time range
    let f = fx().await;
    day_from(&f).await;
    let copy = backup(&f).await;
    let range = [MsRange {
        start_ms: 0,
        end_ms: 10_000,
    }];
    let p = time_range::preview_time_ranges(f.db.pool(), &f.env, "m2", &range)
        .await
        .unwrap();
    let pending =
        time_range::request_delete_time_ranges(f.db.pool(), &f.env, "m2", &range, Some(p.counts))
            .await
            .unwrap();
    let out = rd::commit_pending(f.db.pool(), &f.env, &pending.id)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(out.backups_purged, 1, "{:?}", out.warnings);
    assert_eq!(
        backup_row(&copy).await,
        (String::new(), Some(REMOVED.to_string()))
    );
}

#[tokio::test]
async fn an_old_backup_without_the_tables_is_left_alone() {
    let f = fx().await;
    let mut conn = f.db.pool().acquire().await.unwrap();
    sqlx::query("DROP TABLE day_note_sources")
        .execute(&mut *conn)
        .await
        .unwrap();
    assert_eq!(purge_for_meeting(&mut conn, "m1").await.unwrap(), 0);
    assert!(preview_lines(&mut conn, "m1").await.is_empty());
}

#[test]
fn automatic_days() {
    use chrono::NaiveTime;
    let today = NaiveDate::from_ymd_opt(2026, 12, 4).unwrap();
    let yesterday = NaiveDate::from_ymd_opt(2026, 12, 3).unwrap();
    assert_eq!(
        auto::due_days(today, Some("2026-12-04"), None),
        vec![yesterday],
        "today's plan is made"
    );
    assert!(
        auto::due_days(today, Some("2026-12-03"), None).is_empty(),
        "not yet"
    );
    assert!(auto::due_days(today, None, None).is_empty());
    assert_eq!(
        auto::due_days(today, None, NaiveTime::from_hms_opt(21, 0, 0)),
        vec![today],
        "quiet hours start tonight"
    );
    assert_eq!(
        auto::due_days(today, None, NaiveTime::from_hms_opt(0, 30, 0)),
        vec![yesterday],
        "a start after midnight belongs to the evening before"
    );
    assert_eq!(
        auto::due_days(today, Some("2026-12-04"), NaiveTime::from_hms_opt(1, 0, 0)),
        vec![yesterday]
    );
}
