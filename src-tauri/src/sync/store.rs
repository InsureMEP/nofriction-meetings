//! The Mac side of sync's data (docs/SYNC.md): change tracking, building
//! outgoing items, applying incoming ones.
//!
//! Change tracking is done by SQLite triggers on every synced table, so no
//! write path can forget it. Each change bumps a counter and stamps
//! `sync_meta (entity, record_id)` with that number (`seq`), the time, and
//! the device it came from (set in `sync_apply` only inside a transaction
//! that applies a peer's items). Deletions stay in `sync_meta` forever as
//! ids, so a deleted record is never re-imported. No content is stored here.

use super::merge;
use super::protocol::{self as p, Item};
use crate::autorecord::{self, ItemState, MissReason, PlanItem, RecordOn, Rule, RuleAction, RuleKind, Screens, Why};
use crate::redaction::{self, RedactionEnv};
use sqlx::{Pool, Row, Sqlite, SqliteConnection};
use std::collections::HashSet;

fn err<E: std::fmt::Display>(ctx: &'static str) -> impl Fn(E) -> String {
    move |e| format!("{}: {}", ctx, e)
}

pub const NOW_MS_SQL: &str = "CAST(ROUND((julianday('now') - 2440587.5) * 86400000) AS INTEGER)";

/// Synced tables and the entity each change is logged as.
struct Tracked {
    table: &'static str,
    entity: &'static str,
    /// Expressions over NEW/OLD (`{row}` is replaced)
    record_id: &'static str,
    rec: &'static str,
    /// AFTER UPDATE OF these columns (None = any column)
    update_of: Option<&'static str>,
    /// A delete of this table's row deletes the record (else it only
    /// touches it, e.g. a meeting's attendee)
    delete_is_gone: bool,
    insert_when: Option<&'static str>,
    delete_when: Option<&'static str>,
}

const TRACKED: &[Tracked] = &[
    Tracked { table: "meetings", entity: "recording", record_id: "{row}.id", rec: "{row}.id", update_of: None, delete_is_gone: true, insert_when: None, delete_when: None },
    Tracked { table: "meeting_details", entity: "recording", record_id: "{row}.meeting_id", rec: "{row}.meeting_id", update_of: None, delete_is_gone: false, insert_when: None, delete_when: None },
    Tracked { table: "meeting_attendees", entity: "recording", record_id: "{row}.meeting_id", rec: "{row}.meeting_id", update_of: None, delete_is_gone: false, insert_when: None, delete_when: None },
    Tracked { table: "transcripts", entity: "line", record_id: "(SELECT sync_id FROM transcripts WHERE id = {row}.id)", rec: "{row}.meeting_id", update_of: Some("text"), delete_is_gone: true, insert_when: None, delete_when: None },
    Tracked { table: "redactions", entity: "strike", record_id: "{row}.id", rec: "{row}.meeting_id", update_of: Some("action"), delete_is_gone: false, insert_when: Some("NEW.action = 'strike'"), delete_when: Some("0") },
    Tracked { table: "meeting_notes", entity: "notes", record_id: "{row}.meeting_id", rec: "{row}.meeting_id", update_of: None, delete_is_gone: true, insert_when: None, delete_when: Some("NOT EXISTS (SELECT 1 FROM meeting_notes n WHERE n.meeting_id = OLD.meeting_id)") },
    Tracked { table: "meeting_markers", entity: "mark", record_id: "{row}.id", rec: "{row}.meeting_id", update_of: None, delete_is_gone: true, insert_when: None, delete_when: None },
    Tracked { table: "meeting_references", entity: "ref", record_id: "{row}.id", rec: "{row}.meeting_id", update_of: None, delete_is_gone: true, insert_when: None, delete_when: None },
    Tracked { table: "meeting_topics", entity: "topic", record_id: "{row}.id", rec: "{row}.meeting_id", update_of: None, delete_is_gone: true, insert_when: None, delete_when: None },
    // Photos and screens: screen states with a picture, and legacy frames
    Tracked { table: "screen_states", entity: "screen", record_id: "{row}.state_id", rec: "{row}.meeting_id", update_of: Some("keyframe_path"), delete_is_gone: true, insert_when: Some("NEW.keyframe_path IS NOT NULL"), delete_when: None },
    Tracked { table: "frames", entity: "screen", record_id: "(SELECT sync_id FROM frames WHERE id = {row}.id)", rec: "{row}.meeting_id", update_of: Some("file_path"), delete_is_gone: true, insert_when: None, delete_when: None },
    // Today (docs/AUTO_RECORDING.md §9): plan items and rules, by sync id
    Tracked { table: "autorecord_plan_items", entity: "plan", record_id: "{row}.sync_id", rec: "NULL", update_of: None, delete_is_gone: true, insert_when: None, delete_when: None },
    Tracked { table: "autorecord_rules", entity: "rule", record_id: "{row}.sync_id", rec: "NULL", update_of: None, delete_is_gone: true, insert_when: None, delete_when: None },
];

/// Tables whose rows get a random `sync_id` (they have integer ids)
const SYNC_ID_TABLES: &[&str] = &["transcripts", "frames"];

/// The statements a trigger runs for one change.
fn touch_sql(entity: &str, record_id: &str, rec: &str, deleted: bool) -> String {
    // Notes come back after a delete (made again); every other id stays gone
    let deleted_merge = if entity == "notes" { "excluded.deleted" } else { "MAX(sync_meta.deleted, excluded.deleted)" };
    format!(
        "UPDATE sync_counter SET n = n + 1 WHERE id = 1; \
         INSERT INTO sync_meta (entity, record_id, rec, origin, created_seq, seq, modified_at, last_src, deleted) \
         SELECT '{entity}', {record_id}, {rec}, (SELECT value FROM sync_apply WHERE key = 'src'), c.n, c.n, \
                COALESCE((SELECT CAST(value AS INTEGER) FROM sync_apply WHERE key = 'at'), {now}), \
                (SELECT value FROM sync_apply WHERE key = 'src'), {deleted} \
         FROM sync_counter c WHERE c.id = 1 AND {record_id} IS NOT NULL \
         ON CONFLICT(entity, record_id) DO UPDATE SET seq = excluded.seq, modified_at = excluded.modified_at, \
            last_src = excluded.last_src, deleted = {deleted_merge}, rec = COALESCE(excluded.rec, sync_meta.rec);",
        entity = entity,
        record_id = record_id,
        rec = rec,
        now = NOW_MS_SQL,
        deleted = deleted as i32,
        deleted_merge = deleted_merge,
    )
}

/// Tables, triggers and the one-time backfill. Runs inside
/// `DatabaseManager::run_migrations` on its one connection, after every
/// synced table exists.
pub async fn ensure_schema(conn: &mut SqliteConnection) -> Result<(), sqlx::Error> {
    for sql in [
        r#"CREATE TABLE IF NOT EXISTS sync_meta (
            entity TEXT NOT NULL,
            record_id TEXT NOT NULL,
            rec TEXT,
            origin TEXT,
            created_seq INTEGER NOT NULL,
            seq INTEGER NOT NULL,
            modified_at INTEGER NOT NULL,
            last_src TEXT,
            deleted INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (entity, record_id)
        )"#,
        "CREATE INDEX IF NOT EXISTS idx_sync_meta_seq ON sync_meta(seq)",
        "CREATE TABLE IF NOT EXISTS sync_counter (id INTEGER PRIMARY KEY CHECK (id = 1), n INTEGER NOT NULL)",
        "INSERT OR IGNORE INTO sync_counter (id, n) VALUES (1, 0)",
        // Set only inside a transaction that applies a peer's items
        "CREATE TABLE IF NOT EXISTS sync_apply (key TEXT PRIMARY KEY, value TEXT)",
        "CREATE TABLE IF NOT EXISTS sync_kv (key TEXT PRIMARY KEY, value TEXT NOT NULL)",
        r#"CREATE TABLE IF NOT EXISTS sync_devices (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            paired_at TEXT NOT NULL,
            last_sync_at TEXT,
            last_error TEXT
        )"#,
    ] {
        sqlx::query(sql).execute(&mut *conn).await?;
    }
    // Stable cross-device id for transcript lines
    crate::database::ensure_columns(conn, "transcripts", &[("sync_id", "TEXT")]).await?;
    // Where a synced line was heard ("screen" = what was playing during
    // iPhone screen capture); NULL = the microphone. Kept so the line
    // reaches other devices as it was. The Mac also writes 'mic' and
    // 'system' on its own lines (audio_source.rs); sync sends and applies
    // only "screen".
    crate::database::ensure_columns(conn, "transcripts", &[("source", "TEXT")]).await?;
    sqlx::query("CREATE UNIQUE INDEX IF NOT EXISTS idx_transcripts_sync_id ON transcripts(sync_id)")
        .execute(&mut *conn)
        .await?;
    // Stable cross-device id for legacy screen frames
    crate::database::ensure_columns(conn, "frames", &[("sync_id", "TEXT")]).await?;
    sqlx::query("CREATE UNIQUE INDEX IF NOT EXISTS idx_frames_sync_id ON frames(sync_id)")
        .execute(&mut *conn)
        .await?;

    // A crash mid-apply can't leave the flag behind (it is only ever
    // written inside a transaction), but clear it anyway
    sqlx::query("DELETE FROM sync_apply").execute(&mut *conn).await?;

    for t in TRACKED {
        let ins = touch_sql(t.entity, &t.record_id.replace("{row}", "NEW"), &t.rec.replace("{row}", "NEW"), false);
        let upd = ins.clone();
        let del = touch_sql(t.entity, &t.record_id.replace("{row}", "OLD"), &t.rec.replace("{row}", "OLD"), t.delete_is_gone);
        let line_id = if SYNC_ID_TABLES.contains(&t.table) {
            format!("UPDATE {tb} SET sync_id = lower(hex(randomblob(16))) WHERE id = NEW.id AND sync_id IS NULL; ", tb = t.table)
        } else {
            String::new()
        };
        let when = |w: Option<&str>| w.map(|w| format!(" WHEN {}", w)).unwrap_or_default();
        // Deleting a line: the trigger reads OLD.sync_id directly (the row is gone)
        let del = if SYNC_ID_TABLES.contains(&t.table) { touch_sql(t.entity, "OLD.sync_id", "OLD.meeting_id", true) } else { del };
        let stmts = [
            format!(
                "CREATE TRIGGER IF NOT EXISTS sync_{tb}_ai AFTER INSERT ON {tb}{w} BEGIN {line_id}{body} END",
                tb = t.table,
                w = when(t.insert_when),
                line_id = line_id,
                body = ins
            ),
            format!(
                "CREATE TRIGGER IF NOT EXISTS sync_{tb}_au AFTER UPDATE{of} ON {tb} BEGIN {body} END",
                tb = t.table,
                of = t.update_of.map(|c| format!(" OF {}", c)).unwrap_or_default(),
                body = upd
            ),
            format!(
                "CREATE TRIGGER IF NOT EXISTS sync_{tb}_ad AFTER DELETE ON {tb}{w} BEGIN {body} END",
                tb = t.table,
                w = when(t.delete_when),
                body = del
            ),
        ];
        for s in stmts {
            sqlx::query(&s).execute(&mut *conn).await?;
        }
    }

    // One-time backfill: everything recorded before sync existed is a
    // change (seq 1) the first time a device pulls
    let done: Option<String> = sqlx::query_scalar("SELECT value FROM sync_kv WHERE key = 'backfilled'")
        .fetch_optional(&mut *conn)
        .await?;
    if done.is_none() {
        sqlx::query("UPDATE transcripts SET sync_id = lower(hex(randomblob(16))) WHERE sync_id IS NULL")
            .execute(&mut *conn)
            .await?;
        sqlx::query("UPDATE sync_counter SET n = MAX(n, 1) WHERE id = 1").execute(&mut *conn).await?;
        let started_ms = "COALESCE(CAST(ROUND((julianday(started_at) - 2440587.5) * 86400000) AS INTEGER), 0)";
        for (entity, sql) in [
            ("recording", format!("SELECT id AS r, id AS m, {} AS t FROM meetings", started_ms)),
            ("line", "SELECT sync_id AS r, meeting_id AS m, 0 AS t FROM transcripts WHERE sync_id IS NOT NULL".to_string()),
            ("strike", "SELECT id AS r, meeting_id AS m, 0 AS t FROM redactions WHERE action = 'strike'".to_string()),
            ("notes", "SELECT DISTINCT meeting_id AS r, meeting_id AS m, 0 AS t FROM meeting_notes".to_string()),
            ("mark", "SELECT id AS r, meeting_id AS m, 0 AS t FROM meeting_markers".to_string()),
            ("ref", "SELECT id AS r, meeting_id AS m, 0 AS t FROM meeting_references".to_string()),
            ("topic", "SELECT id AS r, meeting_id AS m, 0 AS t FROM meeting_topics".to_string()),
        ] {
            sqlx::query(&format!(
                "INSERT OR IGNORE INTO sync_meta (entity, record_id, rec, origin, created_seq, seq, modified_at, last_src, deleted) \
                 SELECT ?, s.r, s.m, NULL, 1, 1, s.t, NULL, 0 FROM ({}) s",
                sql
            ))
            .bind(entity)
            .execute(&mut *conn)
            .await?;
        }
        sqlx::query("INSERT OR REPLACE INTO sync_kv (key, value) VALUES ('backfilled', '1')")
            .execute(&mut *conn)
            .await?;
    }
    // Photos and screens joined later: their own one-time backfill
    let done: Option<String> = sqlx::query_scalar("SELECT value FROM sync_kv WHERE key = 'backfilled_screens'")
        .fetch_optional(&mut *conn)
        .await?;
    if done.is_none() {
        sqlx::query("UPDATE frames SET sync_id = lower(hex(randomblob(16))) WHERE sync_id IS NULL")
            .execute(&mut *conn)
            .await?;
        sqlx::query("UPDATE sync_counter SET n = n + 1 WHERE id = 1").execute(&mut *conn).await?;
        for sql in [
            "SELECT state_id AS r, meeting_id AS m FROM screen_states WHERE keyframe_path IS NOT NULL",
            "SELECT sync_id AS r, meeting_id AS m FROM frames WHERE sync_id IS NOT NULL",
        ] {
            sqlx::query(&format!(
                "INSERT OR IGNORE INTO sync_meta (entity, record_id, rec, origin, created_seq, seq, modified_at, last_src, deleted) \
                 SELECT 'screen', s.r, s.m, NULL, c.n, c.n, 0, NULL, 0 FROM ({}) s, sync_counter c WHERE c.id = 1",
                sql
            ))
            .execute(&mut *conn)
            .await?;
        }
        sqlx::query("INSERT OR REPLACE INTO sync_kv (key, value) VALUES ('backfilled_screens', '1')")
            .execute(&mut *conn)
            .await?;
    }
    // Today's plan items and rules joined later: their own one-time backfill
    let done: Option<String> = sqlx::query_scalar("SELECT value FROM sync_kv WHERE key = 'backfilled_today'")
        .fetch_optional(&mut *conn)
        .await?;
    if done.is_none() {
        sqlx::query("UPDATE sync_counter SET n = n + 1 WHERE id = 1").execute(&mut *conn).await?;
        for (entity, table) in [("plan", "autorecord_plan_items"), ("rule", "autorecord_rules")] {
            sqlx::query(&format!(
                "INSERT OR IGNORE INTO sync_meta (entity, record_id, rec, origin, created_seq, seq, modified_at, last_src, deleted) \
                 SELECT ?, t.sync_id, NULL, NULL, c.n, c.n, 0, NULL, 0 FROM {} t, sync_counter c WHERE c.id = 1",
                table
            ))
            .bind(entity)
            .execute(&mut *conn)
            .await?;
        }
        sqlx::query("INSERT OR REPLACE INTO sync_kv (key, value) VALUES ('backfilled_today', '1')")
            .execute(&mut *conn)
            .await?;
    }
    Ok(())
}

// ═══════════════════════════════════════════════════════════════════════════
// Key/value (sync on/off, this Mac's id)
// ═══════════════════════════════════════════════════════════════════════════

pub async fn kv_get(pool: &Pool<Sqlite>, key: &str) -> Option<String> {
    sqlx::query_scalar("SELECT value FROM sync_kv WHERE key = ?").bind(key).fetch_optional(pool).await.ok().flatten()
}

pub async fn kv_set(pool: &Pool<Sqlite>, key: &str, value: &str) -> Result<(), String> {
    sqlx::query("INSERT OR REPLACE INTO sync_kv (key, value) VALUES (?, ?)")
        .bind(key)
        .bind(value)
        .execute(pool)
        .await
        .map(|_| ())
        .map_err(err("Couldn't save the sync setting"))
}

/// This Mac's sync device id (made once)
pub async fn device_id(pool: &Pool<Sqlite>) -> Result<String, String> {
    if let Some(id) = kv_get(pool, "device_id").await {
        return Ok(id);
    }
    let id = uuid::Uuid::new_v4().hyphenated().to_string();
    sqlx::query("INSERT OR IGNORE INTO sync_kv (key, value) VALUES ('device_id', ?)")
        .bind(&id)
        .execute(pool)
        .await
        .map_err(err("Couldn't save the sync id"))?;
    Ok(kv_get(pool, "device_id").await.unwrap_or(id))
}

#[derive(Debug, Clone, serde::Serialize, PartialEq)]
pub struct Device {
    pub id: String,
    pub name: String,
    pub paired_at: String,
    pub last_sync_at: Option<String>,
    pub last_error: Option<String>,
}

pub async fn list_devices(pool: &Pool<Sqlite>) -> Result<Vec<Device>, String> {
    let rows = sqlx::query("SELECT id, name, paired_at, last_sync_at, last_error FROM sync_devices ORDER BY paired_at")
        .fetch_all(pool)
        .await
        .map_err(err("Couldn't read paired devices"))?;
    Ok(rows
        .iter()
        .map(|r| Device {
            id: r.get("id"),
            name: r.get("name"),
            paired_at: r.get("paired_at"),
            last_sync_at: r.get("last_sync_at"),
            last_error: r.get("last_error"),
        })
        .collect())
}

pub async fn add_device(pool: &Pool<Sqlite>, id: &str, name: &str) -> Result<(), String> {
    sqlx::query(
        "INSERT INTO sync_devices (id, name, paired_at) VALUES (?, ?, ?) \
         ON CONFLICT(id) DO UPDATE SET name = excluded.name, paired_at = excluded.paired_at, last_error = NULL",
    )
    .bind(id)
    .bind(name)
    .bind(chrono::Utc::now().to_rfc3339())
    .execute(pool)
    .await
    .map(|_| ())
    .map_err(err("Couldn't save the device"))
}

pub async fn remove_device(pool: &Pool<Sqlite>, id: &str) -> Result<(), String> {
    sqlx::query("DELETE FROM sync_devices WHERE id = ?")
        .bind(id)
        .execute(pool)
        .await
        .map(|_| ())
        .map_err(err("Couldn't forget the device"))
}

pub async fn device_known(pool: &Pool<Sqlite>, id: &str) -> bool {
    sqlx::query("SELECT 1 FROM sync_devices WHERE id = ?")
        .bind(id)
        .fetch_optional(pool)
        .await
        .ok()
        .flatten()
        .is_some()
}

/// This device has synced Today's items with this Mac (it said
/// [`p::CAP_TODAY`] in a session that finished).
pub async fn today_peer(pool: &Pool<Sqlite>, id: &str) -> bool {
    kv_get(pool, &format!("today_peer:{}", id)).await.as_deref() == Some("1")
}

pub async fn set_today_peer(pool: &Pool<Sqlite>, id: &str) {
    if let Err(e) = kv_set(pool, &format!("today_peer:{}", id), "1").await {
        log::warn!("Sync: {}", e);
    }
}

pub async fn mark_synced(pool: &Pool<Sqlite>, id: &str, error: Option<&str>) {
    let now = chrono::Utc::now().to_rfc3339();
    let _ = match error {
        None => sqlx::query("UPDATE sync_devices SET last_sync_at = ?, last_error = NULL WHERE id = ?")
            .bind(now)
            .bind(id)
            .execute(pool)
            .await,
        Some(e) => sqlx::query("UPDATE sync_devices SET last_error = ? WHERE id = ?").bind(e).bind(id).execute(pool).await,
    };
}

// ═══════════════════════════════════════════════════════════════════════════
// Outgoing: everything changed since a device's cursor
// ═══════════════════════════════════════════════════════════════════════════

struct MetaRow {
    entity: String,
    record_id: String,
    rec: Option<String>,
    origin: Option<String>,
    created_seq: i64,
    modified_at: i64,
    deleted: bool,
}

pub async fn current_seq(pool: &Pool<Sqlite>) -> Result<i64, String> {
    sqlx::query_scalar("SELECT n FROM sync_counter WHERE id = 1")
        .fetch_one(pool)
        .await
        .map_err(err("Couldn't read the change counter"))
}

fn opt_ms(s: Option<String>) -> Option<i64> {
    s.as_deref().and_then(p::parse_time_ms)
}

/// Which of Today's items (`plan`, `rule`) go to a peer.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TodayOut {
    /// It doesn't sync them (an older version)
    Skip,
    /// The ones changed since its cursor, like everything else
    Changes,
    /// Every one there is: its first session that syncs them
    All,
}

/// Items for `peer`: changes numbered in `(since, upto]` that didn't come
/// from it. Returns the items (removals first) and `upto`.
pub async fn collect(pool: &Pool<Sqlite>, peer: &str, since: i64, token_key: &[u8]) -> Result<(Vec<Item>, i64), String> {
    collect_for(pool, peer, since, token_key, TodayOut::Changes).await
}

/// [`collect`], with Today's items as `today` says.
pub async fn collect_for(pool: &Pool<Sqlite>, peer: &str, since: i64, token_key: &[u8], today: TodayOut) -> Result<(Vec<Item>, i64), String> {
    let upto = current_seq(pool).await?;
    let rows = sqlx::query(
        "SELECT entity, record_id, rec, origin, created_seq, modified_at, deleted FROM sync_meta \
         WHERE ((seq > ? AND seq <= ?) OR (? AND entity IN ('plan', 'rule') AND deleted = 0 AND seq <= ?)) \
         AND (last_src IS NULL OR last_src != ?) ORDER BY seq",
    )
    .bind(since)
    .bind(upto)
    .bind(today == TodayOut::All)
    .bind(upto)
    .bind(peer)
    .fetch_all(pool)
    .await
    .map_err(err("Couldn't read changes"))?;
    let rows: Vec<MetaRow> = rows
        .iter()
        .map(|r| MetaRow {
            entity: r.get("entity"),
            record_id: r.get("record_id"),
            rec: r.get("rec"),
            origin: r.get("origin"),
            created_seq: r.get("created_seq"),
            modified_at: r.get("modified_at"),
            deleted: r.get::<i64, _>("deleted") != 0,
        })
        .collect();
    let gone_recordings: HashSet<String> = sqlx::query_scalar("SELECT record_id FROM sync_meta WHERE entity = 'recording' AND deleted = 1")
        .fetch_all(pool)
        .await
        .map_err(err("Couldn't read changes"))?
        .into_iter()
        .collect();

    let mut conn = pool.acquire().await.map_err(err("Database busy"))?;
    let mut items = Vec::new();
    for row in rows {
        if today == TodayOut::Skip && matches!(row.entity.as_str(), "plan" | "rule") {
            continue;
        }
        let rec_gone = row.rec.as_ref().map(|r| gone_recordings.contains(r)).unwrap_or(false);
        if row.entity != "recording" && rec_gone {
            continue; // the recording's gone covers it
        }
        if row.deleted {
            if let Some(g) = gone_item(&row) {
                items.push(Item::Gone(g));
            }
            continue;
        }
        let built = match row.entity.as_str() {
            "recording" => recording_item(&mut conn, &row.record_id, row.modified_at).await?.map(Item::Recording),
            "line" => {
                let peer_has_it = row.origin.as_deref() == Some(peer) || row.created_seq <= since;
                line_item(&mut conn, &row.record_id, peer_has_it, token_key).await?
            }
            "strike" => strike_item(&mut conn, &row.record_id).await?.map(Item::Strike),
            "notes" => notes_item(&mut conn, &row.record_id, row.modified_at).await?.map(Item::Notes),
            "mark" => mark_item(&mut conn, &row.record_id, row.modified_at).await?.map(Item::Mark),
            "ref" => ref_item(&mut conn, &row.record_id, row.modified_at).await?.map(Item::Ref),
            "topic" => topic_item(&mut conn, &row.record_id).await?.map(Item::Topic),
            "screen" => match screen_item(&mut conn, &row.record_id).await? {
                ScreenOut::Item(s) => Some(Item::Screen(s)),
                // Still here but not sendable (no picture yet, too large, not an image)
                ScreenOut::Skip => continue,
                ScreenOut::Missing => None,
            },
            "plan" => plan_item(&mut conn, &row.record_id).await?.map(Item::Plan),
            "rule" => rule_item(&mut conn, &row.record_id).await?.map(Item::Rule),
            _ => None,
        };
        match built {
            Some(item) => items.push(item),
            // Logged but no longer there (a cascade, or a row we don't sync): gone
            None if row.entity != "strike" => {
                if let Some(g) = gone_item(&row) {
                    items.push(Item::Gone(g));
                }
            }
            None => {}
        }
    }
    items.sort_by_key(|i| i.order());
    Ok((items, upto))
}

fn gone_item(row: &MetaRow) -> Option<p::GoneItem> {
    let id = p::wire_id(&row.record_id)?;
    let entity = match row.entity.as_str() {
        "recording" | "line" | "mark" | "ref" | "topic" | "notes" | "screen" | "plan" | "rule" => row.entity.clone(),
        _ => return None,
    };
    Some(p::GoneItem { entity, id, rec: row.rec.as_deref().and_then(p::wire_id) })
}

async fn recording_item(conn: &mut SqliteConnection, id: &str, modified: i64) -> Result<Option<p::RecordingItem>, String> {
    let Some(wire) = p::wire_id(id) else { return Ok(None) };
    let Some(r) = sqlx::query(
        "SELECT id, title, started_at, ended_at, planned_minutes, class_name, recording_kind, started_by, opened_at FROM meetings WHERE id = ?",
    )
    .bind(id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(err("Couldn't read a recording"))?
    else {
        return Ok(None);
    };
    let Some(started) = p::parse_time_ms(&r.get::<String, _>("started_at")) else { return Ok(None) };
    let details = sqlx::query(
        "SELECT calendar_event_id, scheduled_start, scheduled_end, location, meeting_url, notes FROM meeting_details WHERE meeting_id = ?",
    )
    .bind(id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(err("Couldn't read a recording"))?;
    let cal = details
        .map(|d| p::Calendar {
            event: d.get("calendar_event_id"),
            start: opt_ms(d.get("scheduled_start")),
            end: opt_ms(d.get("scheduled_end")),
            location: d.get("location"),
            url: d.get("meeting_url"),
            notes: d.get("notes"),
        })
        .filter(|c| !c.is_empty());
    let people = sqlx::query(
        "SELECT a.email, a.name, a.role FROM meeting_attendees a WHERE a.meeting_id = ? \
         ORDER BY (a.role = 'organizer') DESC, lower(a.email)",
    )
    .bind(id)
    .fetch_all(&mut *conn)
    .await
    .map_err(err("Couldn't read a recording"))?
    .iter()
    .map(|a| p::PersonEntry {
        email: a.get::<String, _>("email").to_lowercase(),
        name: Some(a.get::<String, _>("name")).filter(|n| !n.trim().is_empty()),
        role: if a.get::<String, _>("role") == "organizer" { "organizer".into() } else { "attendee".into() },
    })
    .collect();
    let kind = crate::recording_kind::RecordingKind::from_stored(r.get::<Option<String>, _>("recording_kind").as_deref())
        .as_str()
        .to_string();
    Ok(Some(p::RecordingItem {
        id: wire,
        title: r.get("title"),
        started,
        ended: opt_ms(r.get("ended_at")),
        kind,
        notebook: r.get::<Option<String>, _>("class_name").filter(|s| !s.trim().is_empty()),
        planned: r.get("planned_minutes"),
        cal,
        people,
        modified,
        started_by: r.get::<Option<String>, _>("started_by").filter(|s| STARTED_BY.contains(&s.as_str())),
        opened: opt_ms(r.get("opened_at")),
    }))
}

/// `startedBy` values that travel (anything else isn't sent or kept)
const STARTED_BY: &[&str] = &["today", "up_next", "always_on"];

// ─── Today's items (docs/AUTO_RECORDING.md §9) ─────────────────────────────

async fn plan_item(conn: &mut SqliteConnection, sync_id: &str) -> Result<Option<p::PlanSyncItem>, String> {
    Ok(plan_row(conn, sync_id).await?.and_then(|it| plan_to_wire(&it)))
}

/// A plan item as it travels (None for a sync id that isn't a UUID)
pub fn plan_to_wire(it: &PlanItem) -> Option<p::PlanSyncItem> {
    Some(p::PlanSyncItem {
        sync_id: p::wire_id(&it.sync_id)?,
        day: it.day.clone(),
        event_key: it.event_key.clone(),
        title: it.title.clone(),
        start: p::ms(it.start_at),
        end: p::ms(it.end_at),
        meeting_url: it.meeting_url.clone(),
        record: it.record,
        record_on: it.record_on.as_str().into(),
        screens: it.screens.as_str().into(),
        why: it.why.as_str().into(),
        user_set: it.user_set,
        kind: it.recording_kind.clone(),
        notebook: it.notebook.clone(),
        state: it.state.as_str().into(),
        reason: it.reason.map(|r| r.as_str().to_string()),
        recording: it.meeting_id.as_deref().and_then(p::wire_id),
        modified: p::ms(it.modified_at),
    })
}

async fn plan_row(conn: &mut SqliteConnection, sync_id: &str) -> Result<Option<PlanItem>, String> {
    let sql = format!("SELECT {} FROM autorecord_plan_items WHERE sync_id = ?", autorecord::store::ITEM_COLUMNS);
    Ok(sqlx::query(&sql)
        .bind(sync_id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(err("Couldn't read a plan item"))?
        .as_ref()
        .map(autorecord::store::item_from_row))
}

async fn rule_item(conn: &mut SqliteConnection, sync_id: &str) -> Result<Option<p::RuleSyncItem>, String> {
    let Some(wire) = p::wire_id(sync_id) else { return Ok(None) };
    let Some(r) = sqlx::query("SELECT kind, value, label, action, record_on, screens, modified_at FROM autorecord_rules WHERE sync_id = ?")
        .bind(sync_id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(err("Couldn't read a rule"))?
    else {
        return Ok(None);
    };
    Ok(Some(p::RuleSyncItem {
        sync_id: wire,
        kind: r.get("kind"),
        value: r.get("value"),
        label: r.get("label"),
        action: r.get("action"),
        record_on: r.get("record_on"),
        screens: r.get("screens"),
        modified: p::parse_time_ms(&r.get::<String, _>("modified_at")).unwrap_or(0),
    }))
}

async fn line_item(conn: &mut SqliteConnection, sync_id: &str, peer_has_it: bool, token_key: &[u8]) -> Result<Option<Item>, String> {
    let Some(id) = p::wire_id(sync_id) else { return Ok(None) };
    let Some(r) = sqlx::query("SELECT meeting_id, text, speaker, timestamp, source FROM transcripts WHERE sync_id = ?")
        .bind(sync_id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(err("Couldn't read a line"))?
    else {
        return Ok(None);
    };
    let Some(rec) = p::wire_id(&r.get::<String, _>("meeting_id")) else { return Ok(None) };
    let wire_text = p::text_to_wire(&r.get::<String, _>("text"));
    if peer_has_it {
        return Ok(Some(Item::Edit(p::EditItem { id, rec, keep: p::keep_list(token_key, &wire_text) })));
    }
    let Some(at) = p::parse_time_ms(&r.get::<String, _>("timestamp")) else { return Ok(None) };
    Ok(Some(Item::Line(p::LineItem {
        id,
        rec,
        text: wire_text,
        at,
        dur: None,
        speaker: r.get("speaker"),
        src: r.get::<Option<String>, _>("source").filter(|s| s == "screen"),
    })))
}

async fn strike_item(conn: &mut SqliteConnection, id: &str) -> Result<Option<p::StrikeItem>, String> {
    let Some(r) = sqlx::query(
        "SELECT r.id, r.meeting_id, r.kind, r.media_start, r.media_end, r.created_at, r.reason, r.item_count, t.sync_id AS line \
         FROM redactions r LEFT JOIN transcripts t ON t.id = r.transcript_id \
         WHERE r.id = ? AND r.action = 'strike' AND r.kind IN ('words', 'line', 'screen')",
    )
    .bind(id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(err("Couldn't read a strike"))?
    else {
        return Ok(None);
    };
    let (Some(wid), Some(rec)) = (p::wire_id(id), p::wire_id(&r.get::<String, _>("meeting_id"))) else { return Ok(None) };
    Ok(Some(p::StrikeItem {
        id: wid,
        rec,
        target: r.get("kind"),
        from: opt_ms(r.get("media_start")),
        to: opt_ms(r.get("media_end")),
        created: opt_ms(r.get("created_at")).unwrap_or(0),
        reason: r.get("reason"),
        line: r.get::<Option<String>, _>("line").as_deref().and_then(p::wire_id),
        count: (r.get::<String, _>("kind") == "screen").then(|| r.get::<i64, _>("item_count")),
    }))
}

enum ScreenOut {
    Item(p::ScreenItem),
    Skip,
    Missing,
}

/// A screen's row: (meeting, file, start, end, state_type). `record_id` is a
/// screen state id, or a frame's `sync_id`.
async fn screen_row(conn: &mut SqliteConnection, record_id: &str) -> Result<Option<(String, Option<String>, String, Option<String>, Option<String>)>, String> {
    if let Some(r) = sqlx::query("SELECT meeting_id, keyframe_path, start_ts, end_ts, state_type FROM screen_states WHERE state_id = ?")
        .bind(record_id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(err("Couldn't read a screen"))?
    {
        return Ok(Some((r.get("meeting_id"), r.get("keyframe_path"), r.get("start_ts"), r.get("end_ts"), r.get("state_type"))));
    }
    let simple = p::simple_id(record_id).unwrap_or_else(|| record_id.to_string());
    Ok(sqlx::query("SELECT meeting_id, file_path, timestamp FROM frames WHERE sync_id = ?")
        .bind(&simple)
        .fetch_optional(&mut *conn)
        .await
        .map_err(err("Couldn't read a screen"))?
        .map(|r| (r.get("meeting_id"), r.get("file_path"), r.get("timestamp"), None, None)))
}

async fn screen_item(conn: &mut SqliteConnection, record_id: &str) -> Result<ScreenOut, String> {
    let Some((meeting, file, start, end, state_type)) = screen_row(conn, record_id).await? else { return Ok(ScreenOut::Missing) };
    let (Some(id), Some(rec), Some(at)) = (p::wire_id(record_id), p::wire_id(&meeting), p::parse_time_ms(&start)) else {
        return Ok(ScreenOut::Skip);
    };
    let Some(path) = file.filter(|f| !f.is_empty()) else { return Ok(ScreenOut::Skip) };
    let Ok(bytes) = std::fs::read(&path) else { return Ok(ScreenOut::Skip) };
    let Some(ext) = p::image_ext(&bytes) else { return Ok(ScreenOut::Skip) };
    if bytes.len() > p::MAX_BLOB {
        return Ok(ScreenOut::Skip);
    }
    Ok(ScreenOut::Item(p::ScreenItem {
        id,
        rec,
        at,
        end: end.as_deref().and_then(p::parse_time_ms).filter(|e| *e > at),
        src: if state_type.as_deref() == Some("photo") { "photo".into() } else { "screen".into() },
        ext: ext.into(),
        size: bytes.len() as i64,
        sha: p::sha256_hex(&bytes),
    }))
}

/// The file of a screen this Mac has (to send it), checked against its item
pub async fn screen_file(pool: &Pool<Sqlite>, wire: &str) -> Option<Vec<u8>> {
    let mut conn = pool.acquire().await.ok()?;
    let (_, file, ..) = screen_row(&mut conn, wire).await.ok()??;
    let bytes = std::fs::read(file?).ok()?;
    (bytes.len() <= p::MAX_BLOB && p::image_ext(&bytes).is_some()).then_some(bytes)
}

async fn notes_item(conn: &mut SqliteConnection, meeting_id: &str, modified: i64) -> Result<Option<p::NotesItem>, String> {
    let Some(rec) = p::wire_id(meeting_id) else { return Ok(None) };
    let Some(r) = sqlx::query(
        "SELECT summary, key_topics, decisions, action_items, generated_at, model_used, stale_after_edit, note_details, filled \
         FROM meeting_notes WHERE meeting_id = ? ORDER BY generated_at DESC, rowid DESC LIMIT 1",
    )
    .bind(meeting_id)
    .fetch_optional(&mut *conn)
    .await
    .map_err(err("Couldn't read notes"))?
    else {
        return Ok(None);
    };
    let model: Option<String> = r.get("model_used");
    let mut md = notes_markdown(
        r.get("summary"),
        r.get("key_topics"),
        r.get("decisions"),
        r.get("action_items"),
        model.as_deref(),
    );
    // What the AI wrote under each note the user typed goes first, in the
    // iPhone's form (docs/design/FADELL_V2.md §6)
    if model.as_deref() != Some(SYNCED_NOTES_MODEL) {
        let typed: Vec<(String, String)> = sqlx::query_as(
            "SELECT id, COALESCE(note, '') FROM meeting_markers WHERE meeting_id = ? AND kind = 'note' ORDER BY ts, created_at",
        )
        .bind(meeting_id)
        .fetch_all(&mut *conn)
        .await
        .map_err(err("Couldn't read notes"))?;
        if let Some(section) = what_you_wrote_markdown(&typed, r.get::<Option<String>, _>("note_details").as_deref()) {
            md = if md.is_empty() { section } else { format!("{}\n\n{}", section, md) };
        }
    }
    // What Fill in the blanks wrote goes last, under the headings the
    // iPhone writes when it fills in the blanks itself
    if let Some(filled) = crate::meeting_notes::fill::markdown(r.get::<Option<String>, _>("filled").as_deref()) {
        // Notes that came from the iPhone may carry its own two sections: this Mac's replace them
        md = crate::meeting_notes::fill::strip_sections(&md);
        md = if md.is_empty() { filled } else { format!("{}\n\n{}", md, filled) };
    }
    Ok(Some(p::NotesItem {
        rec,
        md,
        made: opt_ms(r.get("generated_at")).unwrap_or(modified),
        stale: r.get::<i64, _>("stale_after_edit") != 0,
        modified,
    }))
}

/// Model name stored with notes that came from the iPhone (Markdown in `summary`)
pub const SYNCED_NOTES_MODEL: &str = "synced-markdown";

/// `## What you wrote` with one bullet per typed note, in the order typed:
/// `- **line**: detail` when the notes wrote something under it, `- **line**`
/// when they didn't (a note typed after the notes were made, or beyond what
/// the prompt listed). Every typed note is there, so a device that shows
/// this section in place of its own list loses none. None without notes.
pub fn what_you_wrote_markdown(typed: &[(String, String)], note_details: Option<&str>) -> Option<String> {
    let details: Vec<crate::meeting_notes::NoteDetail> =
        note_details.and_then(|j| serde_json::from_str(j).ok()).unwrap_or_default();
    let one_line = |s: &str| s.split_whitespace().collect::<Vec<_>>().join(" ");
    let bullets: Vec<String> = typed
        .iter()
        .filter_map(|(id, text)| {
            let text = one_line(text).replace("**", "");
            if text.is_empty() {
                return None;
            }
            let detail = details.iter().find(|d| &d.marker_id == id).map(|d| one_line(&d.detail)).filter(|d| !d.is_empty());
            Some(match detail {
                Some(d) => format!("- **{}**: {}", text, d),
                None => format!("- **{}**", text),
            })
        })
        .collect();
    (!bullets.is_empty()).then(|| format!("## What you wrote\n{}", bullets.join("\n")))
}

fn json_list(s: Option<String>) -> Vec<serde_json::Value> {
    s.and_then(|s| serde_json::from_str::<Vec<serde_json::Value>>(&s).ok()).unwrap_or_default()
}

fn field(v: &serde_json::Value, keys: &[&str]) -> Option<String> {
    if let Some(s) = v.as_str() {
        return Some(s.to_string()).filter(|s| !s.trim().is_empty());
    }
    keys.iter()
        .find_map(|k| v.get(*k).and_then(|x| x.as_str()).map(str::to_string))
        .filter(|s| !s.trim().is_empty())
}

/// The Mac's structured notes as Markdown in the iPhone's style: bold
/// headings, `•` bullets, headings by the notes' layout (as the Mac's
/// notes panel shows them).
pub fn notes_markdown(
    summary: Option<String>,
    key_topics: Option<String>,
    decisions: Option<String>,
    action_items: Option<String>,
    model_used: Option<&str>,
) -> String {
    if model_used == Some(SYNCED_NOTES_MODEL) {
        return summary.unwrap_or_default();
    }
    let topics: Vec<String> = json_list(key_topics).iter().filter_map(|v| field(v, &["topic", "text", "name"])).collect();
    let decisions: Vec<String> = json_list(decisions)
        .iter()
        .filter_map(|v| {
            let text = field(v, &["text", "term", "decision"])?;
            Some(match field(v, &["made_by", "definition", "example"]) {
                Some(by) => format!("{} — {}", text, by),
                None => text,
            })
        })
        .collect();
    let actions: Vec<String> = json_list(action_items)
        .iter()
        .filter_map(|v| {
            let task = field(v, &["task", "text"])?;
            let who = field(v, &["assignee"]);
            let due = field(v, &["due_date"]);
            Some(match (who, due) {
                (Some(w), Some(d)) => format!("{}: {} · {}", w, task, d),
                (Some(w), None) => format!("{}: {}", w, task),
                (None, Some(d)) => format!("{} · {}", task, d),
                (None, None) => task,
            })
        })
        .collect();
    let (h_sum, h_topics, h_dec, h_act) = match model_used {
        Some("lecture-notes") => ("Lecture summary", "Key concepts", "Definitions and examples", "Announcements and deadlines"),
        Some("personal-notes") => ("Summary", "Key points", "", "To-dos and reminders"),
        _ => ("Summary", "Key topics", "Decisions", "Action items"),
    };
    let mut parts: Vec<String> = Vec::new();
    if let Some(s) = summary.filter(|s| !s.trim().is_empty()) {
        parts.push(format!("**{}**\n{}", h_sum, s.trim()));
    }
    for (heading, list) in [(h_topics, &topics), (h_dec, &decisions), (h_act, &actions)] {
        if heading.is_empty() || list.is_empty() {
            continue;
        }
        let bullets: Vec<String> = list.iter().map(|x| format!("• {}", x)).collect();
        parts.push(format!("**{}**\n{}", heading, bullets.join("\n")));
    }
    parts.join("\n\n")
}

async fn mark_item(conn: &mut SqliteConnection, id: &str, modified: i64) -> Result<Option<p::MarkItem>, String> {
    let Some(r) = sqlx::query("SELECT id, meeting_id, ts, kind, note, created_at FROM meeting_markers WHERE id = ?")
        .bind(id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(err("Couldn't read a mark"))?
    else {
        return Ok(None);
    };
    let (Some(wid), Some(rec), Some(at)) =
        (p::wire_id(id), p::wire_id(&r.get::<String, _>("meeting_id")), p::parse_time_ms(&r.get::<String, _>("ts")))
    else {
        return Ok(None);
    };
    Ok(Some(p::MarkItem {
        id: wid,
        rec,
        at,
        kind: r.get("kind"),
        note: r.get::<Option<String>, _>("note").filter(|n| !n.trim().is_empty()),
        created: opt_ms(r.get("created_at")).unwrap_or(at),
        modified,
    }))
}

async fn ref_item(conn: &mut SqliteConnection, id: &str, modified: i64) -> Result<Option<p::RefItem>, String> {
    let Some(r) = sqlx::query("SELECT meeting_id, url, title, note, created_at FROM meeting_references WHERE id = ?")
        .bind(id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(err("Couldn't read a link"))?
    else {
        return Ok(None);
    };
    let (Some(wid), Some(rec)) = (p::wire_id(id), p::wire_id(&r.get::<String, _>("meeting_id"))) else { return Ok(None) };
    Ok(Some(p::RefItem {
        id: wid,
        rec,
        url: r.get("url"),
        title: r.get("title"),
        note: r.get("note"),
        created: opt_ms(r.get("created_at")).unwrap_or(0),
        modified,
    }))
}

async fn topic_item(conn: &mut SqliteConnection, id: &str) -> Result<Option<p::TopicItem>, String> {
    let Some(r) = sqlx::query("SELECT meeting_id, topic, topic_key, confidence, source, created_at FROM meeting_topics WHERE id = ?")
        .bind(id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(err("Couldn't read a topic"))?
    else {
        return Ok(None);
    };
    let (Some(wid), Some(rec)) = (p::wire_id(id), p::wire_id(&r.get::<String, _>("meeting_id"))) else { return Ok(None) };
    let conf: Option<f64> = r.get("confidence");
    Ok(Some(p::TopicItem {
        id: wid,
        rec,
        label: r.get("topic"),
        key: r.get("topic_key"),
        conf: (conf.unwrap_or(1.0).clamp(0.0, 1.0) * 1000.0).round() as i64,
        source: r.get("source"),
        created: opt_ms(r.get("created_at")).unwrap_or(0),
    }))
}

// ═══════════════════════════════════════════════════════════════════════════
// Incoming: apply a peer's items
// ═══════════════════════════════════════════════════════════════════════════

#[derive(Debug, Default, Clone, PartialEq)]
pub struct ApplyReport {
    pub applied: usize,
    pub skipped: usize,
    /// Ids the peer should send again next time (couldn't be applied now)
    pub retry: Vec<String>,
    /// Problems (no content), for the device's last error
    pub errors: Vec<String>,
    /// Photos and screens to ask the peer's files for (`want`)
    pub want: Vec<p::ScreenItem>,
}

async fn set_apply(conn: &mut SqliteConnection, src: &str, at: i64) -> Result<(), String> {
    sqlx::query("INSERT OR REPLACE INTO sync_apply (key, value) VALUES ('src', ?), ('at', ?)")
        .bind(src)
        .bind(at.to_string())
        .execute(&mut *conn)
        .await
        .map(|_| ())
        .map_err(err("Database busy"))
}

async fn clear_apply(conn: &mut SqliteConnection) -> Result<(), String> {
    sqlx::query("DELETE FROM sync_apply").execute(&mut *conn).await.map(|_| ()).map_err(err("Database busy"))
}

async fn meta(conn: &mut SqliteConnection, entity: &str, record_id: &str) -> Result<Option<(i64, bool)>, String> {
    let row = sqlx::query("SELECT modified_at, deleted FROM sync_meta WHERE entity = ? AND record_id = ?")
        .bind(entity)
        .bind(record_id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(err("Couldn't read sync state"))?;
    Ok(row.map(|r| (r.get::<i64, _>("modified_at"), r.get::<i64, _>("deleted") != 0)))
}

async fn is_gone(conn: &mut SqliteConnection, entity: &str, record_id: &str) -> Result<bool, String> {
    Ok(meta(conn, entity, record_id).await?.map(|m| m.1).unwrap_or(false))
}

/// Remember an id as deleted, even if this Mac never had it, so a late copy
/// is never imported.
async fn remember_gone(conn: &mut SqliteConnection, entity: &str, record_id: &str, rec: Option<&str>, src: &str) -> Result<(), String> {
    sqlx::query(&format!(
        "INSERT INTO sync_meta (entity, record_id, rec, origin, created_seq, seq, modified_at, last_src, deleted) \
         SELECT ?, ?, ?, ?, n, n, {now}, ?, 1 FROM sync_counter WHERE id = 1 \
         ON CONFLICT(entity, record_id) DO UPDATE SET deleted = 1",
        now = NOW_MS_SQL
    ))
    .bind(entity)
    .bind(record_id)
    .bind(rec)
    .bind(src)
    .bind(src)
    .execute(&mut *conn)
    .await
    .map(|_| ())
    .map_err(err("Couldn't save sync state"))
}

async fn meeting_exists(conn: &mut SqliteConnection, id: &str) -> Result<bool, String> {
    Ok(sqlx::query("SELECT 1 FROM meetings WHERE id = ?")
        .bind(id)
        .fetch_optional(&mut *conn)
        .await
        .map_err(err("Couldn't read a recording"))?
        .is_some())
}

/// Apply `items` from `peer`. Removals go one at a time through the
/// redaction module's purge path; content goes in one transaction.
pub async fn apply(
    pool: &Pool<Sqlite>,
    env: &RedactionEnv,
    peer: &str,
    token_key: &[u8],
    mut items: Vec<Item>,
) -> ApplyReport {
    items.sort_by_key(|i| i.order());
    let mut report = ApplyReport::default();
    // Edits and gones first; then content; strike records last, so the
    // recording they belong to has arrived (a strike for a recording this
    // Mac doesn't have yet is asked for again next time)
    let (removals, content): (Vec<Item>, Vec<Item>) = items.into_iter().partition(|i| i.is_removal());
    let (strikes, removals): (Vec<Item>, Vec<Item>) = removals.into_iter().partition(|i| matches!(i, Item::Strike(_)));
    let (screens, content): (Vec<Item>, Vec<Item>) = content.into_iter().partition(|i| matches!(i, Item::Screen(_)));
    for item in removals {
        let id = item_id(&item);
        match apply_removal(pool, env, peer, token_key, &item).await {
            Ok(true) => report.applied += 1,
            Ok(false) => report.skipped += 1,
            Err(e) => {
                report.errors.push(e);
                if let Some(id) = id {
                    report.retry.push(id);
                }
            }
        }
    }
    if !content.is_empty() {
        if let Err(e) = apply_content(pool, peer, &content, &mut report).await {
            report.errors.push(e);
            report.retry.extend(content.iter().filter_map(item_id));
        }
    }
    for item in screens {
        let Item::Screen(s) = item else { continue };
        match screen_wanted(pool, &s).await {
            Ok(Some(true)) => report.want.push(s),
            Ok(Some(false)) => report.skipped += 1,
            Ok(None) => report.retry.push(s.id.clone()),
            Err(e) => {
                report.errors.push(e);
                report.retry.push(s.id.clone());
            }
        }
    }
    for item in strikes {
        match apply_removal(pool, env, peer, token_key, &item).await {
            Ok(true) => report.applied += 1,
            Ok(false) => report.skipped += 1,
            Err(e) => {
                report.errors.push(e);
                report.retry.extend(item_id(&item));
            }
        }
    }
    report
}

fn item_id(item: &Item) -> Option<String> {
    Some(match item {
        Item::Recording(x) => x.id.clone(),
        Item::Line(x) => x.id.clone(),
        Item::Edit(x) => x.id.clone(),
        Item::Strike(x) => x.id.clone(),
        Item::Notes(x) => x.rec.clone(),
        Item::Mark(x) => x.id.clone(),
        Item::Ref(x) => x.id.clone(),
        Item::Topic(x) => x.id.clone(),
        Item::Screen(x) => x.id.clone(),
        Item::Gone(x) => x.id.clone(),
        Item::Plan(x) => x.sync_id.clone(),
        Item::Rule(x) => x.sync_id.clone(),
    })
}

/// Some(true): ask for its file. Some(false): already here, or deleted for
/// good. None: its recording isn't here yet (send it again next time).
async fn screen_wanted(pool: &Pool<Sqlite>, s: &p::ScreenItem) -> Result<Option<bool>, String> {
    let (Some(id), Some(rec)) = (p::wire_id(&s.id), p::wire_id(&s.rec)) else { return Ok(Some(false)) };
    if !["photo", "screen"].contains(&s.src.as_str()) || !["jpg", "png"].contains(&s.ext.as_str()) || s.size as usize > p::MAX_BLOB {
        return Ok(Some(false));
    }
    let mut conn = pool.acquire().await.map_err(err("Database busy"))?;
    if is_gone(&mut conn, "screen", &id).await? || screen_row(&mut conn, &id).await?.is_some() {
        return Ok(Some(false));
    }
    if !meeting_exists(&mut conn, &rec).await? {
        return Ok(if is_gone(&mut conn, "recording", &rec).await? { Some(false) } else { None });
    }
    Ok(Some(true))
}

/// A photo or screen whose file arrived (already checked against its
/// item): saved next to the recording's screens and added to its Rewind.
pub async fn add_screen(pool: &Pool<Sqlite>, env: &RedactionEnv, peer: &str, s: &p::ScreenItem, bytes: &[u8]) -> Result<bool, String> {
    if screen_wanted(pool, s).await? != Some(true) {
        return Ok(false);
    }
    let (Some(id), Some(rec), Some(simple)) = (p::wire_id(&s.id), p::wire_id(&s.rec), p::simple_id(&s.id)) else { return Ok(false) };
    if crate::commands::meeting_file_dirs(&env.app_data_dir, &env.cache_dir, &rec).is_empty() {
        return Ok(false);
    }
    let dir = env.app_data_dir.join("frames").join(&rec);
    std::fs::create_dir_all(&dir).map_err(err("Couldn't save a screen"))?;
    let path = dir.join(format!("sync_{}.{}", simple, s.ext));
    let tmp = dir.join(format!(".sync_{}.part", simple));
    std::fs::write(&tmp, bytes).map_err(err("Couldn't save a screen"))?;
    std::fs::rename(&tmp, &path).map_err(err("Couldn't save a screen"))?;
    let mut tx = pool.begin().await.map_err(err("Database busy"))?;
    set_apply(&mut tx, peer, p::ms(chrono::Utc::now())).await?;
    sqlx::query(
        "INSERT INTO screen_states (state_id, meeting_id, start_ts, end_ts, phash, delta_score, keyframe_path, state_type, flags, source_key) \
         VALUES (?, ?, ?, ?, '', 0.0, ?, ?, '{}', 'sync')",
    )
    .bind(&id)
    .bind(&rec)
    .bind(p::from_ms(s.at).to_rfc3339())
    .bind(p::from_ms(s.end.unwrap_or(s.at)).to_rfc3339())
    .bind(path.to_string_lossy().to_string())
    .bind(&s.src)
    .execute(&mut *tx)
    .await
    .map_err(err("Couldn't add a screen"))?;
    clear_apply(&mut tx).await?;
    tx.commit().await.map_err(err("Couldn't add a screen"))?;
    Ok(true)
}

/// Ok(true) applied, Ok(false) nothing to do, Err → retry later
async fn apply_removal(
    pool: &Pool<Sqlite>,
    env: &RedactionEnv,
    peer: &str,
    token_key: &[u8],
    item: &Item,
) -> Result<bool, String> {
    let now = p::ms(chrono::Utc::now());
    match item {
        Item::Strike(s) => {
            let (Some(id), Some(rec)) = (p::simple_id(&s.id), p::wire_id(&s.rec)) else { return Ok(false) };
            if !["words", "line", "screen"].contains(&s.target.as_str()) {
                return Ok(false);
            }
            let mut tx = pool.begin().await.map_err(err("Database busy"))?;
            if !meeting_exists(&mut tx, &rec).await? {
                if is_gone(&mut tx, "recording", &rec).await? {
                    return Ok(false);
                }
                return Err("The recording of a strike isn't on this Mac yet".into());
            }
            let exists = sqlx::query("SELECT 1 FROM redactions WHERE id = ?")
                .bind(&id)
                .fetch_optional(&mut *tx)
                .await
                .map_err(err("Database busy"))?
                .is_some();
            if exists {
                return Ok(false);
            }
            let line_local: Option<i64> = match s.line.as_deref().and_then(p::simple_id) {
                Some(l) => sqlx::query_scalar("SELECT id FROM transcripts WHERE sync_id = ?")
                    .bind(l)
                    .fetch_optional(&mut *tx)
                    .await
                    .map_err(err("Database busy"))?,
                None => None,
            };
            set_apply(&mut tx, peer, now).await?;
            sqlx::query(
                "INSERT INTO redactions (id, meeting_id, kind, action, media_start, media_end, created_at, reason, transcript_id, item_count) \
                 VALUES (?, ?, ?, 'strike', ?, ?, ?, ?, ?, ?)",
            )
            .bind(&id)
            .bind(&rec)
            .bind(&s.target)
            .bind(s.from.map(|t| p::from_ms(t).to_rfc3339()))
            .bind(s.to.map(|t| p::from_ms(t).to_rfc3339()))
            .bind(p::from_ms(s.created).to_rfc3339())
            .bind(&s.reason)
            .bind(line_local)
            .bind(s.count.unwrap_or(1).max(1))
            .execute(&mut *tx)
            .await
            .map_err(err("Couldn't save a strike"))?;
            clear_apply(&mut tx).await?;
            tx.commit().await.map_err(err("Couldn't save a strike"))?;
            Ok(true)
        }
        Item::Edit(e) => {
            let (Some(line), Some(rec)) = (p::simple_id(&e.id), p::wire_id(&e.rec)) else { return Ok(false) };
            let Some(keep) = merge::parse_keep(&e.keep) else { return Ok(false) };
            let tid: Option<i64> = sqlx::query_scalar("SELECT id FROM transcripts WHERE sync_id = ? AND meeting_id = ?")
                .bind(&line)
                .bind(&rec)
                .fetch_optional(pool)
                .await
                .map_err(err("Database busy"))?;
            let Some(tid) = tid else { return Ok(false) };
            let key = token_key.to_vec();
            let outcome = redaction::edit_line_synced(pool, env, &rec, tid, Some((peer, now)), move |text| {
                let local = p::tokens_by(text, p::mac_marker_id);
                plan_to_ops(merge::plan(&local, &keep, &key))
            })
            .await?;
            Ok(outcome)
        }
        Item::Gone(g) => apply_gone(pool, env, peer, g).await,
        _ => Ok(false),
    }
}

fn plan_to_ops(plan: merge::LinePlan) -> Vec<redaction::SyncedOp> {
    plan.ops
        .into_iter()
        .map(|op| match op {
            merge::Op::Remove { start16, end16, marker, strike } => redaction::SyncedOp::Remove {
                start16,
                end16,
                marker: marker.as_deref().and_then(p::simple_id),
                strike,
            },
            merge::Op::Insert { at16, markers } => redaction::SyncedOp::Insert {
                at16,
                markers: markers.iter().filter_map(|m| p::simple_id(m)).collect(),
            },
        })
        .collect()
}

async fn apply_gone(pool: &Pool<Sqlite>, env: &RedactionEnv, peer: &str, g: &p::GoneItem) -> Result<bool, String> {
    let now = p::ms(chrono::Utc::now());
    match g.entity.as_str() {
        "recording" => {
            let Some(id) = p::wire_id(&g.id) else { return Ok(false) };
            if env.recording_meetings.iter().any(|m| *m == id) {
                return Err("That recording is still being recorded on this Mac".into());
            }
            let mut conn = pool.acquire().await.map_err(err("Database busy"))?;
            let exists = meeting_exists(&mut conn, &id).await?;
            remember_gone(&mut conn, "recording", &id, Some(&id), peer).await?;
            drop(conn);
            if !exists {
                return Ok(false);
            }
            delete_recording(pool, env, &id).await?;
            Ok(true)
        }
        "line" => {
            let Some(line) = p::simple_id(&g.id) else { return Ok(false) };
            let row: Option<(i64, String)> = sqlx::query_as("SELECT id, meeting_id FROM transcripts WHERE sync_id = ?")
                .bind(&line)
                .fetch_optional(pool)
                .await
                .map_err(err("Database busy"))?;
            {
                let mut conn = pool.acquire().await.map_err(err("Database busy"))?;
                remember_gone(&mut conn, "line", &line, row.as_ref().map(|r| r.1.as_str()), peer).await?;
            }
            let Some((tid, meeting)) = row else { return Ok(false) };
            // Every word of the line goes, with delete semantics; strike
            // markers already in it stay (strikes are permanent)
            redaction::edit_line_synced(pool, env, &meeting, tid, Some((peer, now)), |text| {
                let toks = p::tokens_by(text, p::mac_marker_id);
                let mut ops = Vec::new();
                let mut run: Option<(usize, usize)> = None;
                for t in &toks {
                    match t {
                        p::Tok::Word { start16, end16, .. } => {
                            run = Some(match run {
                                Some((s, _)) => (s, *end16),
                                None => (*start16, *end16),
                            })
                        }
                        p::Tok::Marker { .. } => {
                            if let Some((s, e)) = run.take() {
                                ops.push(redaction::SyncedOp::Remove { start16: s, end16: e, marker: None, strike: false });
                            }
                        }
                    }
                }
                if let Some((s, e)) = run {
                    ops.push(redaction::SyncedOp::Remove { start16: s, end16: e, marker: None, strike: false });
                }
                ops.reverse();
                ops
            })
            .await
        }
        "screen" => {
            let Some(id) = p::wire_id(&g.id) else { return Ok(false) };
            let mut conn = pool.acquire().await.map_err(err("Database busy"))?;
            let row = screen_row(&mut conn, &id).await?;
            // The timeline's id for it: a state id, or a frame's integer id
            let local: Option<(String, String)> = match &row {
                Some((meeting, ..)) => {
                    let simple = p::simple_id(&id).unwrap_or_default();
                    let frame: Option<i64> = sqlx::query_scalar("SELECT id FROM frames WHERE sync_id = ?")
                        .bind(&simple)
                        .fetch_optional(&mut *conn)
                        .await
                        .map_err(err("Database busy"))?;
                    Some((meeting.clone(), frame.map(|f| f.to_string()).unwrap_or_else(|| id.clone())))
                }
                None => None,
            };
            let Some((meeting, local_id)) = local else {
                remember_gone(&mut conn, "screen", &id, g.rec.as_deref().and_then(p::wire_id).as_deref(), peer).await?;
                return Ok(false);
            };
            drop(conn);
            redaction::delete_screens_synced(pool, env, &meeting, &[local_id]).await?;
            let mut conn = pool.acquire().await.map_err(err("Database busy"))?;
            remember_gone(&mut conn, "screen", &id, Some(&meeting), peer).await?;
            Ok(true)
        }
        "plan" | "rule" => {
            let Some(id) = p::wire_id(&g.id) else { return Ok(false) };
            let table = if g.entity == "plan" { "autorecord_plan_items" } else { "autorecord_rules" };
            let mut tx = pool.begin().await.map_err(err("Database busy"))?;
            set_apply(&mut tx, peer, now).await?;
            let n = sqlx::query(&format!("DELETE FROM {} WHERE sync_id = ?", table))
                .bind(&id)
                .execute(&mut *tx)
                .await
                .map_err(err("Couldn't remove it"))?
                .rows_affected();
            remember_gone(&mut tx, &g.entity, &id, None, peer).await?;
            clear_apply(&mut tx).await?;
            tx.commit().await.map_err(err("Couldn't remove it"))?;
            Ok(n > 0)
        }
        "mark" | "ref" | "topic" | "notes" => {
            let (table, key) = match g.entity.as_str() {
                "mark" => ("meeting_markers", "id"),
                "ref" => ("meeting_references", "id"),
                "topic" => ("meeting_topics", "id"),
                _ => ("meeting_notes", "meeting_id"),
            };
            let local = if g.entity == "notes" { p::wire_id(&g.id) } else { p::simple_id(&g.id) };
            let Some(local) = local else { return Ok(false) };
            let mut tx = pool.begin().await.map_err(err("Database busy"))?;
            set_apply(&mut tx, peer, now).await?;
            // A typed note: what the notes wrote under it goes with it
            let note_of: Option<String> = if g.entity == "mark" {
                sqlx::query_scalar("SELECT meeting_id FROM meeting_markers WHERE id = ? AND kind = 'note'")
                    .bind(&local)
                    .fetch_optional(&mut *tx)
                    .await
                    .map_err(err("Couldn't remove it"))?
            } else {
                None
            };
            let n = sqlx::query(&format!("DELETE FROM {} WHERE {} = ?", table, key))
                .bind(&local)
                .execute(&mut *tx)
                .await
                .map_err(err("Couldn't remove it"))?
                .rows_affected();
            if let Some(meeting_id) = note_of {
                crate::meeting_notes::typed_notes_changed(&mut tx, &meeting_id).await.map_err(err("Couldn't remove it"))?;
            }
            if g.entity != "notes" {
                remember_gone(&mut tx, &g.entity, &local, g.rec.as_deref().and_then(p::wire_id).as_deref(), peer).await?;
            }
            clear_apply(&mut tx).await?;
            tx.commit().await.map_err(err("Couldn't remove it"))?;
            Ok(n > 0)
        }
        _ => Ok(false),
    }
}

/// Delete a recording the way Delete recording does on this Mac: the
/// database purge (transcript, topics, chat answers, links, markers, notes…)
/// and the recording's file folders.
pub async fn delete_recording(pool: &Pool<Sqlite>, env: &RedactionEnv, id: &str) -> Result<(), String> {
    let db = crate::database::DatabaseManager::from_pool(pool.clone());
    db.delete_meeting(id).await.map_err(err("Couldn't delete the recording"))?;
    crate::always_on::live::forget(id);
    for d in crate::commands::meeting_file_dirs(&env.app_data_dir, &env.cache_dir, id).iter().filter(|d| d.exists()) {
        if let Err(e) = std::fs::remove_dir_all(d) {
            log::warn!("Sync: could not remove a deleted recording's folder: {}", e);
        }
    }
    Ok(())
}

async fn apply_content(pool: &Pool<Sqlite>, peer: &str, items: &[Item], report: &mut ApplyReport) -> Result<(), String> {
    let mut tx = pool.begin().await.map_err(err("Database busy"))?;
    for item in items {
        let changed = match item {
            Item::Recording(r) => apply_recording(&mut tx, peer, r).await?,
            Item::Line(l) => apply_line(&mut tx, peer, l).await?,
            Item::Notes(n) => apply_notes(&mut tx, peer, n).await?,
            Item::Mark(m) => apply_mark(&mut tx, peer, m).await?,
            Item::Ref(r) => apply_ref(&mut tx, peer, r).await?,
            Item::Topic(t) => apply_topic(&mut tx, peer, t).await?,
            Item::Plan(x) => apply_plan(&mut tx, peer, x).await?,
            Item::Rule(x) => apply_rule(&mut tx, peer, x).await?,
            _ => false,
        };
        if changed {
            report.applied += 1;
        } else {
            report.skipped += 1;
        }
    }
    clear_apply(&mut tx).await?;
    tx.commit().await.map_err(err("Couldn't save synced changes"))
}

/// LWW: should an incoming record with `incoming_mod` replace ours?
async fn newer(conn: &mut SqliteConnection, entity: &str, record_id: &str, incoming_mod: i64) -> Result<Option<bool>, String> {
    match meta(conn, entity, record_id).await? {
        Some((_, true)) => Ok(None), // gone: never re-imported
        Some((local_mod, false)) => Ok(Some(incoming_mod > local_mod)),
        None => Ok(Some(true)),
    }
}

async fn apply_recording(tx: &mut SqliteConnection, peer: &str, r: &p::RecordingItem) -> Result<bool, String> {
    let Some(id) = p::wire_id(&r.id) else { return Ok(false) };
    let exists = meeting_exists(tx, &id).await?;
    match newer(tx, "recording", &id, r.modified).await? {
        None => return Ok(false),
        Some(false) if exists => {
            // Ours is newer, but opened on the peer still counts: merged as
            // a change of ours, so every device gets the earliest
            clear_apply(tx).await?;
            return merge_opened(tx, &id, r.opened).await;
        }
        _ => {}
    }
    set_apply(tx, peer, r.modified).await?;
    let started = p::from_ms(r.started).to_rfc3339();
    let ended = r.ended.map(|e| p::from_ms(e).to_rfc3339());
    let duration = r.ended.map(|e| ((e - r.started) / 1000).max(0));
    let kind = crate::recording_kind::RecordingKind::from_stored(Some(&r.kind)).as_str().to_string();
    let notebook = r.notebook.as_deref().map(str::trim).filter(|s| !s.is_empty());
    if exists {
        sqlx::query(
            "UPDATE meetings SET title = ?, started_at = ?, ended_at = ?, duration_seconds = ?, planned_minutes = ?, \
             class_name = ?, recording_kind = ? WHERE id = ?",
        )
        .bind(&r.title)
        .bind(&started)
        .bind(&ended)
        .bind(duration)
        .bind(r.planned)
        .bind(notebook)
        .bind(&kind)
        .bind(&id)
        .execute(&mut *tx)
        .await
        .map_err(err("Couldn't update a recording"))?;
    } else {
        sqlx::query(
            "INSERT INTO meetings (id, title, started_at, ended_at, duration_seconds, planned_minutes, class_name, recording_kind) \
             VALUES (?, ?, ?, ?, ?, ?, ?, ?)",
        )
        .bind(&id)
        .bind(&r.title)
        .bind(&started)
        .bind(&ended)
        .bind(duration)
        .bind(r.planned)
        .bind(notebook)
        .bind(&kind)
        .execute(&mut *tx)
        .await
        .map_err(err("Couldn't add a recording"))?;
    }
    if let Some(by) = r.started_by.as_deref().filter(|b| STARTED_BY.contains(b)) {
        // Who started it (Today, Up next, Always on); never cleared by an older peer
        sqlx::query("UPDATE meetings SET started_by = ? WHERE id = ?")
            .bind(by)
            .bind(&id)
            .execute(&mut *tx)
            .await
            .map_err(err("Couldn't update a recording"))?;
    }
    merge_opened(tx, &id, r.opened).await?;
    // Calendar details and people
    match &r.cal {
        Some(c) => {
            sqlx::query(
                "INSERT INTO meeting_details (meeting_id, calendar_event_id, scheduled_start, scheduled_end, location, meeting_url, notes) \
                 VALUES (?, ?, ?, ?, ?, ?, ?) ON CONFLICT(meeting_id) DO UPDATE SET \
                 calendar_event_id = excluded.calendar_event_id, scheduled_start = excluded.scheduled_start, \
                 scheduled_end = excluded.scheduled_end, location = excluded.location, meeting_url = excluded.meeting_url, \
                 notes = excluded.notes",
            )
            .bind(&id)
            .bind(&c.event)
            .bind(c.start.map(|t| p::from_ms(t).to_rfc3339()))
            .bind(c.end.map(|t| p::from_ms(t).to_rfc3339()))
            .bind(&c.location)
            .bind(&c.url)
            .bind(&c.notes)
            .execute(&mut *tx)
            .await
            .map_err(err("Couldn't save calendar details"))?;
            sqlx::query("UPDATE meetings SET calendar_event_id = ? WHERE id = ?")
                .bind(&c.event)
                .bind(&id)
                .execute(&mut *tx)
                .await
                .map_err(err("Couldn't save calendar details"))?;
        }
        None => {
            sqlx::query("DELETE FROM meeting_details WHERE meeting_id = ?")
                .bind(&id)
                .execute(&mut *tx)
                .await
                .map_err(err("Couldn't save calendar details"))?;
        }
    }
    let mut keep_emails: Vec<String> = Vec::new();
    for person in &r.people {
        let email = person.email.trim().to_lowercase();
        if email.is_empty() {
            continue;
        }
        let name = person
            .name
            .clone()
            .filter(|n| !n.trim().is_empty())
            .unwrap_or_else(|| crate::attendee_intel::extract_name_from_email(&email));
        let role = if person.role == "organizer" { "organizer" } else { "attendee" };
        sqlx::query(
            "INSERT INTO people (id, email, name) VALUES (?, ?, ?) \
             ON CONFLICT(id) DO UPDATE SET name = COALESCE(people.name, excluded.name)",
        )
        .bind(&email)
        .bind(&email)
        .bind(&name)
        .execute(&mut *tx)
        .await
        .map_err(err("Couldn't save people"))?;
        sqlx::query(
            "INSERT INTO meeting_attendees (meeting_id, name, email, role) VALUES (?, ?, ?, ?) \
             ON CONFLICT(meeting_id, email) DO UPDATE SET name = excluded.name, role = excluded.role",
        )
        .bind(&id)
        .bind(&name)
        .bind(&email)
        .bind(role)
        .execute(&mut *tx)
        .await
        .map_err(err("Couldn't save people"))?;
        keep_emails.push(email);
    }
    let existing: Vec<String> = sqlx::query_scalar("SELECT email FROM meeting_attendees WHERE meeting_id = ?")
        .bind(&id)
        .fetch_all(&mut *tx)
        .await
        .map_err(err("Couldn't save people"))?;
    for e in existing {
        if !keep_emails.contains(&e.to_lowercase()) {
            sqlx::query("DELETE FROM meeting_attendees WHERE meeting_id = ? AND email = ?")
                .bind(&id)
                .bind(&e)
                .execute(&mut *tx)
                .await
                .map_err(err("Couldn't save people"))?;
        }
    }
    // The triggers stamped `now`-ish times inside this transaction with the
    // item's own time; make sure the record carries exactly that
    sqlx::query("UPDATE sync_meta SET modified_at = ? WHERE entity = 'recording' AND record_id = ?")
        .bind(r.modified)
        .bind(&id)
        .execute(&mut *tx)
        .await
        .map_err(err("Couldn't save sync state"))?;
    Ok(true)
}

/// First opened (or used in a Your day) on any device: the earliest of ours
/// and the peer's, never cleared ("90 days if unused", docs/AUTO_RECORDING.md
/// §5.5). true if it changed.
async fn merge_opened(tx: &mut SqliteConnection, id: &str, incoming: Option<i64>) -> Result<bool, String> {
    let Some(incoming) = incoming else { return Ok(false) };
    let ours: Option<String> = sqlx::query_scalar("SELECT opened_at FROM meetings WHERE id = ?")
        .bind(id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(err("Couldn't read a recording"))?
        .flatten();
    if opt_ms(ours).is_some_and(|o| o <= incoming) {
        return Ok(false);
    }
    sqlx::query("UPDATE meetings SET opened_at = ? WHERE id = ?")
        .bind(p::from_ms(incoming).to_rfc3339())
        .bind(id)
        .execute(&mut *tx)
        .await
        .map_err(err("Couldn't update a recording"))?;
    Ok(true)
}

async fn apply_line(tx: &mut SqliteConnection, peer: &str, l: &p::LineItem) -> Result<bool, String> {
    let (Some(sid), Some(rec)) = (p::simple_id(&l.id), p::wire_id(&l.rec)) else { return Ok(false) };
    if is_gone(tx, "line", &sid).await? || !meeting_exists(tx, &rec).await? {
        return Ok(false);
    }
    let exists = sqlx::query("SELECT 1 FROM transcripts WHERE sync_id = ?")
        .bind(&sid)
        .fetch_optional(&mut *tx)
        .await
        .map_err(err("Database busy"))?
        .is_some();
    if exists {
        return Ok(false); // lines change only by edits
    }
    let text = p::text_from_wire(&l.text);
    if text.trim().is_empty() {
        return Ok(false);
    }
    set_apply(tx, peer, p::ms(chrono::Utc::now())).await?;
    sqlx::query(
        "INSERT INTO transcripts (meeting_id, text, speaker, timestamp, is_final, confidence, text_hash, sync_id, source) \
         VALUES (?, ?, ?, ?, 1, 0.0, ?, ?, ?)",
    )
    .bind(&rec)
    .bind(&text)
    .bind(&l.speaker)
    .bind(p::from_ms(l.at).to_rfc3339())
    .bind(crate::database::transcript_text_hash(&text))
    .bind(&sid)
    .bind(l.src.as_deref().filter(|s| *s == "screen"))
    .execute(&mut *tx)
    .await
    .map_err(err("Couldn't add a line"))?;
    Ok(true)
}

async fn apply_notes(tx: &mut SqliteConnection, peer: &str, n: &p::NotesItem) -> Result<bool, String> {
    let Some(rec) = p::wire_id(&n.rec) else { return Ok(false) };
    if !meeting_exists(tx, &rec).await? || is_gone(tx, "recording", &rec).await? {
        return Ok(false);
    }
    let local_mod = meta(tx, "notes", &rec).await?.filter(|m| !m.1).map(|m| m.0);
    let has_local = sqlx::query("SELECT 1 FROM meeting_notes WHERE meeting_id = ?")
        .bind(&rec)
        .fetch_optional(&mut *tx)
        .await
        .map_err(err("Database busy"))?
        .is_some();
    if has_local && local_mod.map_or(false, |m| n.modified <= m) {
        return Ok(false);
    }
    set_apply(tx, peer, n.modified).await?;
    sqlx::query("DELETE FROM meeting_notes WHERE meeting_id = ?")
        .bind(&rec)
        .execute(&mut *tx)
        .await
        .map_err(err("Couldn't save notes"))?;
    sqlx::query(
        "INSERT INTO meeting_notes (id, meeting_id, summary, generated_at, model_used, stale_after_edit) VALUES (?, ?, ?, ?, ?, ?)",
    )
    .bind(uuid::Uuid::new_v4().simple().to_string())
    .bind(&rec)
    .bind(&n.md)
    .bind(p::from_ms(n.made).format("%Y-%m-%d %H:%M:%S").to_string())
    .bind(SYNCED_NOTES_MODEL)
    .bind(n.stale as i32)
    .execute(&mut *tx)
    .await
    .map_err(err("Couldn't save notes"))?;
    Ok(true)
}

async fn apply_mark(tx: &mut SqliteConnection, peer: &str, m: &p::MarkItem) -> Result<bool, String> {
    let (Some(id), Some(rec)) = (p::simple_id(&m.id), p::wire_id(&m.rec)) else { return Ok(false) };
    // The three marks, and a typed note (which always has text). A kind
    // this version doesn't know is skipped, never an error.
    let is_note = crate::markers::is_note(&m.kind);
    let known = is_note || crate::markers::KINDS.contains(&m.kind.as_str());
    let empty_note = is_note && m.note.as_deref().map_or(true, |n| n.trim().is_empty());
    if !known || empty_note || !meeting_exists(tx, &rec).await? {
        return Ok(false);
    }
    if newer(tx, "mark", &id, m.modified).await? != Some(true) {
        return Ok(false);
    }
    set_apply(tx, peer, m.modified).await?;
    sqlx::query(
        "INSERT INTO meeting_markers (id, meeting_id, ts, kind, note, created_at) VALUES (?, ?, ?, ?, ?, ?) \
         ON CONFLICT(id) DO UPDATE SET ts = excluded.ts, kind = excluded.kind, note = excluded.note",
    )
    .bind(&id)
    .bind(&rec)
    .bind(p::from_ms(m.at).to_rfc3339())
    .bind(&m.kind)
    .bind(m.note.as_deref().filter(|n| !n.trim().is_empty()))
    .bind(p::from_ms(m.created).to_rfc3339())
    .execute(&mut *tx)
    .await
    .map_err(err("Couldn't save a mark"))?;
    // A typed note that arrived or was edited on the other device: what
    // was written beside the old line doesn't outlive it (meeting_notes.rs)
    if is_note {
        crate::meeting_notes::typed_notes_changed(tx, &rec).await.map_err(err("Couldn't save a mark"))?;
    }
    Ok(true)
}

async fn apply_ref(tx: &mut SqliteConnection, peer: &str, r: &p::RefItem) -> Result<bool, String> {
    let (Some(id), Some(rec)) = (p::simple_id(&r.id), p::wire_id(&r.rec)) else { return Ok(false) };
    let web = url::Url::parse(&r.url).map(|u| matches!(u.scheme(), "http" | "https")).unwrap_or(false);
    if !web || !meeting_exists(tx, &rec).await? {
        return Ok(false); // http(s) links only, like a link added by hand
    }
    if newer(tx, "ref", &id, r.modified).await? != Some(true) {
        return Ok(false);
    }
    set_apply(tx, peer, r.modified).await?;
    sqlx::query(
        "INSERT INTO meeting_references (id, meeting_id, url, title, note, created_at) VALUES (?, ?, ?, ?, ?, ?) \
         ON CONFLICT(id) DO UPDATE SET url = excluded.url, title = excluded.title, note = excluded.note",
    )
    .bind(&id)
    .bind(&rec)
    .bind(&r.url)
    .bind(&r.title)
    .bind(&r.note)
    .bind(p::from_ms(r.created).to_rfc3339())
    .execute(&mut *tx)
    .await
    .map_err(err("Couldn't save a link"))?;
    Ok(true)
}

async fn apply_topic(tx: &mut SqliteConnection, peer: &str, t: &p::TopicItem) -> Result<bool, String> {
    let (Some(id), Some(rec)) = (p::simple_id(&t.id), p::wire_id(&t.rec)) else { return Ok(false) };
    if !["ai", "user"].contains(&t.source.as_str()) || !meeting_exists(tx, &rec).await? || is_gone(tx, "topic", &id).await? {
        return Ok(false);
    }
    set_apply(tx, peer, p::ms(chrono::Utc::now())).await?;
    let n = sqlx::query(
        "INSERT OR IGNORE INTO meeting_topics (id, meeting_id, topic, topic_key, confidence, source, created_at) \
         VALUES (?, ?, ?, ?, ?, ?, ?)",
    )
    .bind(&id)
    .bind(&rec)
    .bind(&t.label)
    .bind(&t.key)
    .bind((t.conf.clamp(0, 1000) as f64) / 1000.0)
    .bind(&t.source)
    .bind(p::from_ms(t.created).to_rfc3339())
    .execute(&mut *tx)
    .await
    .map_err(err("Couldn't save a topic"))?
    .rows_affected();
    Ok(n > 0)
}

// ─── Today's items from a peer (docs/AUTO_RECORDING.md §9) ─────────────────

/// Longest event key a plan item takes (`x:<external id>@<minute>`)
const MAX_EVENT_KEY: usize = 1100;
const MAX_URL: usize = 2048;

/// Send this record to every device again, the peer it came from too (a
/// merge kept something of ours it doesn't have).
async fn resend(conn: &mut SqliteConnection, entity: &str, record_id: &str) -> Result<(), String> {
    sqlx::query("UPDATE sync_counter SET n = n + 1 WHERE id = 1").execute(&mut *conn).await.map_err(err("Couldn't save sync state"))?;
    sqlx::query("UPDATE sync_meta SET seq = (SELECT n FROM sync_counter WHERE id = 1), last_src = NULL WHERE entity = ? AND record_id = ?")
        .bind(entity)
        .bind(record_id)
        .execute(&mut *conn)
        .await
        .map(|_| ())
        .map_err(err("Couldn't save sync state"))
}

/// A peer's record that lost a duplicate merge: gone for good here, and the
/// gone goes back to that peer too (it still has it).
async fn gone_to_peer(conn: &mut SqliteConnection, entity: &str, record_id: &str) -> Result<(), String> {
    sqlx::query("UPDATE sync_counter SET n = n + 1 WHERE id = 1").execute(&mut *conn).await.map_err(err("Couldn't save sync state"))?;
    sqlx::query(&format!(
        "INSERT INTO sync_meta (entity, record_id, rec, origin, created_seq, seq, modified_at, last_src, deleted) \
         SELECT ?, ?, NULL, NULL, n, n, {now}, NULL, 1 FROM sync_counter WHERE id = 1 \
         ON CONFLICT(entity, record_id) DO UPDATE SET deleted = 1, seq = excluded.seq, last_src = NULL",
        now = NOW_MS_SQL
    ))
    .bind(entity)
    .bind(record_id)
    .execute(&mut *conn)
    .await
    .map(|_| ())
    .map_err(err("Couldn't save sync state"))
}

/// A peer's plan item, checked with the commands' rules (§12). None: skipped.
pub fn plan_from_wire(x: &p::PlanSyncItem) -> Option<PlanItem> {
    let sync_id = p::wire_id(&x.sync_id)?;
    let day = chrono::NaiveDate::parse_from_str(&x.day, "%Y-%m-%d").ok()?.format("%Y-%m-%d").to_string();
    let event_key = x.event_key.trim();
    let (start_at, end_at) = (p::from_ms(x.start), p::from_ms(x.end));
    if day != x.day || event_key.is_empty() || event_key.chars().count() > MAX_EVENT_KEY || end_at <= start_at {
        return None;
    }
    Some(PlanItem {
        id: String::new(),
        sync_id,
        day,
        event_key: event_key.to_string(),
        // The calendar's event id is this device's own (filled by the next plan)
        event_id: None,
        title: autorecord::clean_title(&x.title),
        start_at,
        end_at,
        meeting_url: x.meeting_url.as_deref().map(str::trim).filter(|u| !u.is_empty() && u.len() <= MAX_URL).map(str::to_string),
        record: x.record,
        record_on: RecordOn::parse(&x.record_on)?,
        screens: Screens::parse(&x.screens)?,
        why: Why::parse(&x.why)?,
        user_set: x.user_set,
        recording_kind: x
            .kind
            .as_deref()
            .and_then(crate::recording_kind::RecordingKind::parse)
            .map(|k| k.as_str().to_string()),
        notebook: x.notebook.as_deref().and_then(crate::notebooks::normalize),
        state: ItemState::parse(&x.state)?,
        reason: x.reason.as_deref().and_then(MissReason::parse),
        meeting_id: x.recording.as_deref().and_then(p::wire_id),
        modified_at: p::from_ms(x.modified),
    })
}

async fn write_plan_row(conn: &mut SqliteConnection, it: &PlanItem, exists: bool) -> Result<(), String> {
    let sql = if exists {
        "UPDATE autorecord_plan_items SET id = ?, sync_id = ?, day = ?, event_key = ?, event_id = ?, title = ?, start_at = ?, \
         end_at = ?, meeting_url = ?, record = ?, record_on = ?, screens = ?, why = ?, user_set = ?, recording_kind = ?, \
         notebook = ?, state = ?, reason = ?, meeting_id = ?, modified_at = ? WHERE sync_id = ?"
            .to_string()
    } else {
        format!(
            "INSERT INTO autorecord_plan_items ({}) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
            autorecord::store::ITEM_COLUMNS
        )
    };
    let mut q = autorecord::store::bind_item(sqlx::query(&sql), it);
    if exists {
        q = q.bind(&it.sync_id);
    }
    q.execute(&mut *conn).await.map(|_| ()).map_err(err("Couldn't save a plan item"))
}

/// Last writer wins by `mod` (the iPhone's copy wins a tie: the Mac only
/// hears from iPhones), `state` only forward, and one item per meeting: of
/// two for the same day and event key, the one set by hand (else the later)
/// stays and the other becomes a gone on both devices.
async fn apply_plan(tx: &mut SqliteConnection, peer: &str, x: &p::PlanSyncItem) -> Result<bool, String> {
    let Some(mut incoming) = plan_from_wire(x) else { return Ok(false) };
    let today = autorecord::local_day(chrono::Local::now().fixed_offset());
    if autorecord::keep_from_day(&today).is_some_and(|k| incoming.day < k) || is_gone(tx, "plan", &incoming.sync_id).await? {
        return Ok(false);
    }
    // Linked to a recording only once that recording is here
    if let Some(m) = incoming.meeting_id.clone() {
        if !meeting_exists(tx, &m).await? {
            incoming.meeting_id = None;
        }
    }
    let local = plan_row(tx, &incoming.sync_id).await?;
    let mut candidate = match &local {
        Some(l) => {
            let merged = autorecord::merge_synced(l, &incoming, true);
            if merged == *l {
                return Ok(false);
            }
            merged
        }
        None => PlanItem { id: uuid::Uuid::new_v4().to_string(), ..incoming.clone() },
    };
    set_apply(tx, peer, x.modified).await?;
    let sql = format!(
        "SELECT {} FROM autorecord_plan_items WHERE day = ? AND event_key = ? AND sync_id != ?",
        autorecord::store::ITEM_COLUMNS
    );
    let twin = sqlx::query(&sql)
        .bind(&candidate.day)
        .bind(&candidate.event_key)
        .bind(&candidate.sync_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(err("Couldn't read a plan item"))?
        .as_ref()
        .map(autorecord::store::item_from_row);
    if let Some(twin) = twin {
        if autorecord::keeps_first(&twin, &candidate) {
            if local.is_some() {
                sqlx::query("DELETE FROM autorecord_plan_items WHERE sync_id = ?")
                    .bind(&candidate.sync_id)
                    .execute(&mut *tx)
                    .await
                    .map_err(err("Couldn't remove a plan item"))?;
            }
            gone_to_peer(tx, "plan", &candidate.sync_id).await?;
            resend(tx, "plan", &twin.sync_id).await?;
            return Ok(true);
        }
        // Ours goes; the calendar's event id stays with the meeting
        candidate.event_id = candidate.event_id.or(twin.event_id.clone());
        sqlx::query("DELETE FROM autorecord_plan_items WHERE sync_id = ?")
            .bind(&twin.sync_id)
            .execute(&mut *tx)
            .await
            .map_err(err("Couldn't remove a plan item"))?;
    }
    write_plan_row(tx, &candidate, local.is_some()).await?;
    // The merge kept something of ours (a later state): the peer gets it
    if plan_to_wire(&candidate).as_ref() != plan_to_wire(&incoming).as_ref() {
        resend(tx, "plan", &candidate.sync_id).await?;
    }
    Ok(true)
}

/// A peer's rule, checked with the commands' rules (§12). None: skipped.
pub fn rule_from_wire(x: &p::RuleSyncItem) -> Option<Rule> {
    let sync_id = p::wire_id(&x.sync_id)?;
    let kind = RuleKind::parse(&x.kind)?;
    let value = match kind {
        RuleKind::Series => Some(x.value.trim().to_string()).filter(|v| !v.is_empty() && v.chars().count() <= 512)?,
        RuleKind::Person => Some(x.value.trim().to_lowercase()).filter(|v| v.contains('@') && v.chars().count() <= 254)?,
        RuleKind::CallLink => Some(String::new()).filter(|_| x.value.trim().is_empty())?,
    };
    let at = p::from_ms(x.modified);
    Some(Rule {
        id: String::new(),
        sync_id,
        kind,
        value,
        label: autorecord::clean_title(&x.label),
        action: RuleAction::parse(&x.action)?,
        record_on: RecordOn::parse(&x.record_on)?,
        screens: Screens::parse(&x.screens)?,
        created_at: at,
        modified_at: at,
    })
}

async fn rule_row(conn: &mut SqliteConnection, sync_id: &str) -> Result<Option<Rule>, String> {
    let sql = "SELECT id, sync_id, kind, value, label, action, record_on, screens, created_at, modified_at FROM autorecord_rules WHERE sync_id = ?";
    let Some(r) = sqlx::query(sql).bind(sync_id).fetch_optional(&mut *conn).await.map_err(err("Couldn't read a rule"))? else {
        return Ok(None);
    };
    let ts = |c: &str| autorecord::store::parse_ts(&r.get::<String, _>(c));
    Ok(Some(Rule {
        id: r.get("id"),
        sync_id: r.get("sync_id"),
        kind: RuleKind::parse(&r.get::<String, _>("kind")).unwrap_or(RuleKind::Series),
        value: r.get("value"),
        label: r.get("label"),
        action: RuleAction::parse(&r.get::<String, _>("action")).unwrap_or(RuleAction::Never),
        record_on: RecordOn::parse(&r.get::<String, _>("record_on")).unwrap_or(RecordOn::Mac),
        screens: Screens::parse(&r.get::<String, _>("screens")).unwrap_or(Screens::None),
        created_at: ts("created_at"),
        modified_at: ts("modified_at"),
    }))
}

/// Last writer wins by `mod` (the iPhone's on a tie); of two rules for the
/// same thing (kind and value), the later stays and the other becomes a gone.
async fn apply_rule(tx: &mut SqliteConnection, peer: &str, x: &p::RuleSyncItem) -> Result<bool, String> {
    let Some(incoming) = rule_from_wire(x) else { return Ok(false) };
    if is_gone(tx, "rule", &incoming.sync_id).await? {
        return Ok(false);
    }
    let local = rule_row(tx, &incoming.sync_id).await?;
    let candidate = match &local {
        Some(l) => {
            if incoming.modified_at < l.modified_at {
                return Ok(false);
            }
            let c = Rule { id: l.id.clone(), created_at: l.created_at, ..incoming.clone() };
            if c == *l {
                return Ok(false);
            }
            c
        }
        None => Rule { id: uuid::Uuid::new_v4().to_string(), ..incoming.clone() },
    };
    set_apply(tx, peer, x.modified).await?;
    let twin = {
        let sql = "SELECT sync_id, modified_at FROM autorecord_rules WHERE kind = ? AND value = ? AND sync_id != ?";
        sqlx::query_as::<_, (String, String)>(sql)
            .bind(candidate.kind.as_str())
            .bind(&candidate.value)
            .bind(&candidate.sync_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(err("Couldn't read a rule"))?
    };
    if let Some((twin_id, twin_mod)) = twin {
        let twin_mod = autorecord::store::parse_ts(&twin_mod);
        let twin_stays = twin_mod > candidate.modified_at || (twin_mod == candidate.modified_at && twin_id <= candidate.sync_id);
        if twin_stays {
            if local.is_some() {
                sqlx::query("DELETE FROM autorecord_rules WHERE sync_id = ?")
                    .bind(&candidate.sync_id)
                    .execute(&mut *tx)
                    .await
                    .map_err(err("Couldn't remove a rule"))?;
            }
            gone_to_peer(tx, "rule", &candidate.sync_id).await?;
            resend(tx, "rule", &twin_id).await?;
            return Ok(true);
        }
        sqlx::query("DELETE FROM autorecord_rules WHERE sync_id = ?")
            .bind(&twin_id)
            .execute(&mut *tx)
            .await
            .map_err(err("Couldn't remove a rule"))?;
    }
    if local.is_none() {
        let n: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM autorecord_rules")
            .fetch_one(&mut *tx)
            .await
            .map_err(err("Couldn't read a rule"))?;
        if n >= autorecord::MAX_RULES as i64 {
            return Ok(false);
        }
    }
    let sql = if local.is_some() {
        "UPDATE autorecord_rules SET id = ?, sync_id = ?, kind = ?, value = ?, label = ?, action = ?, record_on = ?, screens = ?, \
         created_at = ?, modified_at = ? WHERE sync_id = ?"
    } else {
        "INSERT INTO autorecord_rules (id, sync_id, kind, value, label, action, record_on, screens, created_at, modified_at) \
         VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)"
    };
    let mut q = sqlx::query(sql)
        .bind(&candidate.id)
        .bind(&candidate.sync_id)
        .bind(candidate.kind.as_str())
        .bind(&candidate.value)
        .bind(&candidate.label)
        .bind(candidate.action.as_str())
        .bind(candidate.record_on.as_str())
        .bind(candidate.screens.as_str())
        .bind(autorecord::store::ts(candidate.created_at))
        .bind(autorecord::store::ts(candidate.modified_at));
    if local.is_some() {
        q = q.bind(&candidate.sync_id);
    }
    q.execute(&mut *tx).await.map_err(err("Couldn't save a rule"))?;
    Ok(true)
}
