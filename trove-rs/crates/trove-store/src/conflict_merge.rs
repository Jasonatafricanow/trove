//! Table-driven semantic conflict DB merger (`merge_latest`) with zero N+1 queries,
//! preloaded primary key/timestamp indices, cached prepared statements, deletion tombstone
//! protection (preventing zombie resurrection across synced conflict copies), and key-level
//! `workflow_kv` structural merging.

use rusqlite::types::Value as SqlValue;
use rusqlite::{params, params_from_iter, Connection, OptionalExtension, Transaction, TransactionBehavior};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};

use crate::read::{self, ASSET_SELECT_COLS, FOLDER_SELECT_COLS};
use crate::schema::{rebuild_fts_in_tx, table_columns};
use crate::{detect_fts_table, StoreResult};

/// `workflow_kv.section` storing durable deletion tombstones (`key = "<kind>:<id>"`) so
/// conflict resolution never resurrects hard-deleted assets/folders/boards/filters/tags even
/// after `undo_log` compaction.
pub const SYNC_TOMBSTONES_SECTION: &str = "sync_tombstones";

const MAX_PERSISTED_TOMBSTONES: usize = 20_000;

fn tombstone_key(kind: &str, id: &str) -> String {
    format!("{kind}:{id}")
}

/// Harvest active deletion tombstones (`"<kind>:<id>" -> deleted_at_ms`) from:
/// 1. Durable `workflow_kv(section = 'sync_tombstones')`, and
/// 2. Active non-undone `undo_log` entries (`seq <= undo_cursor`).
fn harvest_tombstones(conn: &Connection) -> HashMap<String, i64> {
    let mut tombstones: HashMap<String, i64> = HashMap::new();

    if sqlite_has_table(conn, "workflow_kv") {
        if let Ok(mut stmt) = conn.prepare(
            "SELECT key, value_json, updated_at_ms FROM workflow_kv WHERE section = ?1",
        ) {
            if let Ok(mut rows) = stmt.query(params![SYNC_TOMBSTONES_SECTION]) {
                while let Ok(Some(r)) = rows.next() {
                    let Ok(key) = r.get::<_, String>(0) else { continue };
                    let val_s = r.get::<_, String>(1).unwrap_or_default();
                    let upd = r.get::<_, i64>(2).unwrap_or(0);
                    let parsed_ts = serde_json::from_str::<Value>(&val_s)
                        .ok()
                        .and_then(|v| {
                            v.get("deletedAtMs")
                                .or_else(|| v.get("deleted_at_ms"))
                                .and_then(Value::as_i64)
                        })
                        .unwrap_or(0);
                    let ts = upd.max(parsed_ts);
                    tombstones
                        .entry(key)
                        .and_modify(|e| *e = (*e).max(ts))
                        .or_insert(ts);
                }
            }
        }
    }

    if sqlite_has_table(conn, "undo_log") {
        let cursor: i64 = if sqlite_has_table(conn, "library_meta") {
            conn.query_row(
                "SELECT CAST(value AS INTEGER) FROM library_meta WHERE key = 'undo_cursor'",
                [],
                |r| r.get::<_, i64>(0),
            )
            .optional()
            .ok()
            .flatten()
            .unwrap_or(i64::MAX)
        } else {
            i64::MAX
        };

        let mut undo_tombstones: HashMap<String, i64> = HashMap::new();
        if let Ok(mut stmt) = conn.prepare(
            "SELECT created_at_ms, redo_ops_json FROM undo_log WHERE seq <= ?1 ORDER BY seq ASC",
        ) {
            if let Ok(mut rows) = stmt.query(params![cursor]) {
                while let Ok(Some(r)) = rows.next() {
                    let created_ms = r.get::<_, i64>(0).unwrap_or(0);
                    let Ok(redo_s) = r.get::<_, String>(1) else { continue };
                    let Ok(Value::Array(ops)) = serde_json::from_str::<Value>(&redo_s) else {
                        continue;
                    };
                    for op in ops {
                        let Some(obj) = op.as_object() else { continue };
                        let Some(kind) = obj.get("kind").and_then(Value::as_str) else {
                            continue;
                        };
                        match kind {
                            "delete_asset" => {
                                if let Some(id) = obj.get("asset_id").and_then(Value::as_str) {
                                    undo_tombstones.insert(tombstone_key("asset", id), created_ms);
                                }
                            }
                            "upsert_asset" => {
                                if let Some(id) = obj
                                    .get("snapshot")
                                    .and_then(|s| s.get("asset"))
                                    .and_then(|a| a.get("id"))
                                    .and_then(Value::as_str)
                                {
                                    undo_tombstones.remove(&tombstone_key("asset", id));
                                }
                            }
                            "delete_folder" => {
                                if let Some(id) = obj.get("folder_id").and_then(Value::as_str) {
                                    undo_tombstones.insert(tombstone_key("folder", id), created_ms);
                                }
                            }
                            "upsert_folder" => {
                                if let Some(id) = obj
                                    .get("folder")
                                    .and_then(|f| f.get("id"))
                                    .and_then(Value::as_str)
                                {
                                    undo_tombstones.remove(&tombstone_key("folder", id));
                                }
                            }
                            "delete_smart_folder" => {
                                if let Some(id) = obj.get("id").and_then(Value::as_str) {
                                    undo_tombstones
                                        .insert(tombstone_key("smart_folder", id), created_ms);
                                }
                            }
                            "upsert_smart_folder" => {
                                if let Some(id) = obj
                                    .get("smart_folder")
                                    .and_then(|f| f.get("id"))
                                    .and_then(Value::as_str)
                                {
                                    undo_tombstones.remove(&tombstone_key("smart_folder", id));
                                }
                            }
                            "delete_saved_filter" => {
                                if let Some(id) = obj.get("id").and_then(Value::as_str) {
                                    undo_tombstones
                                        .insert(tombstone_key("saved_filter", id), created_ms);
                                }
                            }
                            "upsert_saved_filter" => {
                                if let Some(id) = obj
                                    .get("filter")
                                    .and_then(|f| f.get("id"))
                                    .and_then(Value::as_str)
                                {
                                    undo_tombstones.remove(&tombstone_key("saved_filter", id));
                                }
                            }
                            "delete_moodboard" => {
                                if let Some(id) = obj.get("board_id").and_then(Value::as_str) {
                                    undo_tombstones
                                        .insert(tombstone_key("moodboard", id), created_ms);
                                }
                            }
                            "upsert_moodboard" => {
                                if let Some(id) = obj
                                    .get("board")
                                    .and_then(|b| b.get("id"))
                                    .and_then(Value::as_str)
                                {
                                    undo_tombstones.remove(&tombstone_key("moodboard", id));
                                }
                            }
                            "delete_tag" => {
                                if let Some(low) = obj.get("name_lower").and_then(Value::as_str) {
                                    undo_tombstones.insert(tombstone_key("tag", low), created_ms);
                                }
                            }
                            "upsert_tag" => {
                                if let Some(low) = obj
                                    .get("tag")
                                    .and_then(|t| t.get("nameLower").or_else(|| t.get("name_lower")))
                                    .and_then(Value::as_str)
                                {
                                    undo_tombstones.remove(&tombstone_key("tag", low));
                                }
                            }
                            _ => {}
                        }
                    }
                }
            }
        }
        for (k, ts) in undo_tombstones {
            tombstones
                .entry(k)
                .and_modify(|e| *e = (*e).max(ts))
                .or_insert(ts);
        }
    }

    tombstones
}

fn value_updated_ts(v: &Value) -> Option<i64> {
    v.as_object().and_then(|m| {
        m.get("updatedAtMs")
            .or_else(|| m.get("updated_at_ms"))
            .or_else(|| m.get("deletedAtMs"))
            .or_else(|| m.get("deleted_at_ms"))
            .or_else(|| m.get("lastWatchedAtMs"))
            .and_then(Value::as_i64)
    })
}

fn merge_json_objects_key_level(
    primary: &Map<String, Value>,
    conflict: &Map<String, Value>,
    conflict_is_newer: bool,
) -> Map<String, Value> {
    let mut out = primary.clone();
    for (k, cv) in conflict {
        match out.get(k) {
            None => {
                out.insert(k.clone(), cv.clone());
            }
            Some(pv) => {
                if let (Some(po), Some(co)) = (pv.as_object(), cv.as_object()) {
                    match (value_updated_ts(pv), value_updated_ts(cv)) {
                        (Some(pts), Some(cts)) => {
                            if cts > pts {
                                out.insert(k.clone(), cv.clone());
                            }
                        }
                        _ => {
                            let merged = merge_json_objects_key_level(po, co, conflict_is_newer);
                            out.insert(k.clone(), Value::Object(merged));
                        }
                    }
                } else if conflict_is_newer {
                    out.insert(k.clone(), cv.clone());
                }
            }
        }
    }
    out
}

fn merge_json_set_arrays(primary: &[Value], conflict: &[Value]) -> Value {
    let mut out: Vec<Value> = Vec::with_capacity(primary.len() + conflict.len());
    let mut seen: HashSet<String> = HashSet::with_capacity(primary.len() + conflict.len());
    for item in primary.iter().chain(conflict.iter()) {
        let key = serde_json::to_string(item).unwrap_or_default();
        if seen.insert(key) {
            out.push(item.clone());
        }
    }
    Value::Array(out)
}

fn bookmark_identity(v: &Value) -> Option<String> {
    let obj = v.as_object()?;
    if let Some(id) = obj.get("id").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        return Some(format!("id:{id}"));
    }
    let ts = obj
        .get("tsSec")
        .or_else(|| obj.get("ts_sec"))
        .or_else(|| obj.get("time"))
        .and_then(Value::as_f64);
    let label = obj
        .get("label")
        .or_else(|| obj.get("note"))
        .or_else(|| obj.get("text"))
        .and_then(Value::as_str)
        .unwrap_or("");
    ts.map(|t| format!("ts:{:.3}:{label}", t))
}

fn merge_video_bookmarks_array(
    primary: &[Value],
    conflict: &[Value],
    conflict_is_newer: bool,
) -> Value {
    let mut out: Vec<Value> = Vec::with_capacity(primary.len() + conflict.len());
    let mut idx_by_key: HashMap<String, usize> = HashMap::new();
    for item in primary {
        let key = bookmark_identity(item)
            .unwrap_or_else(|| serde_json::to_string(item).unwrap_or_default());
        if !idx_by_key.contains_key(&key) {
            idx_by_key.insert(key, out.len());
            out.push(item.clone());
        }
    }
    for item in conflict {
        let key = bookmark_identity(item)
            .unwrap_or_else(|| serde_json::to_string(item).unwrap_or_default());
        if let Some(&pos) = idx_by_key.get(&key) {
            let take_conflict = match (value_updated_ts(&out[pos]), value_updated_ts(item)) {
                (Some(pts), Some(cts)) => cts > pts,
                _ => conflict_is_newer,
            };
            if take_conflict {
                out[pos] = item.clone();
            }
        } else {
            idx_by_key.insert(key, out.len());
            out.push(item.clone());
        }
    }
    Value::Array(out)
}

fn merge_watch_stats_objects(
    primary: &Map<String, Value>,
    conflict: &Map<String, Value>,
    conflict_is_newer: bool,
) -> Value {
    let p_last = primary
        .get("lastWatchedAtMs")
        .or_else(|| primary.get("last_watched_at_ms"))
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let c_last = conflict
        .get("lastWatchedAtMs")
        .or_else(|| conflict.get("last_watched_at_ms"))
        .and_then(Value::as_i64)
        .unwrap_or(0);
    let prefer_c = if p_last != c_last {
        c_last > p_last
    } else {
        conflict_is_newer
    };
    let mut out = if prefer_c {
        merge_json_objects_key_level(primary, conflict, true)
    } else {
        merge_json_objects_key_level(conflict, primary, true)
    };
    // Monotonic counters: keep max across replicas
    for int_key in ["playCount", "play_count"] {
        let pv = primary.get(int_key).and_then(Value::as_i64);
        let cv = conflict.get(int_key).and_then(Value::as_i64);
        if let (Some(a), Some(b)) = (pv, cv) {
            out.insert(int_key.to_string(), json!(a.max(b)));
        }
    }
    for flt_key in ["totalWatchedSec", "total_watched_sec"] {
        let pv = primary.get(flt_key).and_then(Value::as_f64);
        let cv = conflict.get(flt_key).and_then(Value::as_f64);
        if let (Some(a), Some(b)) = (pv, cv) {
            out.insert(flt_key.to_string(), json!(a.max(b)));
        }
    }
    Value::Object(out)
}

/// Merge one `(section, key)` value pair structurally instead of overwriting the whole JSON blob.
fn merge_workflow_kv_value(
    section: &str,
    primary_json: &str,
    primary_ts: i64,
    conflict_json: &str,
    conflict_ts: i64,
) -> (String, i64) {
    let merged_ts = primary_ts.max(conflict_ts);
    let conflict_is_newer = conflict_ts > primary_ts;
    let Ok(p_val) = serde_json::from_str::<Value>(primary_json) else {
        return if conflict_is_newer {
            (conflict_json.to_string(), merged_ts)
        } else {
            (primary_json.to_string(), merged_ts)
        };
    };
    let Ok(c_val) = serde_json::from_str::<Value>(conflict_json) else {
        return (primary_json.to_string(), merged_ts);
    };

    let merged_val = match (section, &p_val, &c_val) {
        (SYNC_TOMBSTONES_SECTION, Value::Object(po), Value::Object(co)) => {
            let pts = value_updated_ts(&p_val).unwrap_or(primary_ts);
            let cts = value_updated_ts(&c_val).unwrap_or(conflict_ts);
            let mut out = if cts > pts { co.clone() } else { po.clone() };
            out.insert("deletedAtMs".to_string(), json!(pts.max(cts)));
            Value::Object(out)
        }
        ("watch_stats", Value::Object(po), Value::Object(co)) => {
            merge_watch_stats_objects(po, co, conflict_is_newer)
        }
        ("video_bookmarks", Value::Array(pa), Value::Array(ca)) => {
            merge_video_bookmarks_array(pa, ca, conflict_is_newer)
        }
        (
            "vault_folders" | "shelf" | "font_activated",
            Value::Array(pa),
            Value::Array(ca),
        ) => merge_json_set_arrays(pa, ca),
        (_, Value::Object(po), Value::Object(co)) => {
            Value::Object(merge_json_objects_key_level(po, co, conflict_is_newer))
        }
        _ => {
            if conflict_is_newer {
                c_val
            } else {
                p_val
            }
        }
    };
    let s = serde_json::to_string(&merged_val).unwrap_or_else(|_| {
        if conflict_is_newer {
            conflict_json.to_string()
        } else {
            primary_json.to_string()
        }
    });
    (s, merged_ts)
}

/// Key-level structural merger for `workflow_kv` (never clobbers unrelated keys inside JSON objects
/// or distinct items inside `vault_folders` / `shelf` / `video_bookmarks` / `watch_stats`).
fn merge_workflow_kv_key_level(cconn: &Connection, tx: &Transaction<'_>) -> StoreResult<()> {
    if !sqlite_has_table(cconn, "workflow_kv") || !sqlite_has_table(tx, "workflow_kv") {
        return Ok(());
    }
    let mut primary_rows: HashMap<(String, String), (String, i64)> = HashMap::new();
    {
        let mut stmt = tx.prepare("SELECT section, key, value_json, updated_at_ms FROM workflow_kv")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            primary_rows.insert(
                (r.get::<_, String>(0)?, r.get::<_, String>(1)?),
                (r.get::<_, String>(2)?, r.get::<_, i64>(3)?),
            );
        }
    }
    let mut cstmt = cconn.prepare("SELECT section, key, value_json, updated_at_ms FROM workflow_kv")?;
    let mut ups = tx.prepare_cached(
        "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms)
         VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT(section, key) DO UPDATE SET
            value_json = excluded.value_json,
            updated_at_ms = excluded.updated_at_ms",
    )?;
    let mut rows = cstmt.query([])?;
    while let Some(r) = rows.next()? {
        let section: String = r.get(0)?;
        let key: String = r.get(1)?;
        let c_val: String = r.get(2)?;
        let c_ts: i64 = r.get(3)?;
        let (final_val, final_ts) = if let Some((p_val, p_ts)) =
            primary_rows.get(&(section.clone(), key.clone()))
        {
            merge_workflow_kv_value(&section, p_val, *p_ts, &c_val, c_ts)
        } else {
            (c_val, c_ts)
        };
        let _ = ups.execute(params![&section, &key, &final_val, final_ts]);
        primary_rows.insert((section, key), (final_val, final_ts));
    }
    Ok(())
}

pub(crate) fn sqlite_has_table(conn: &Connection, table: &str) -> bool {
    conn.query_row(
        "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?1",
        params![table],
        |_| Ok(true),
    )
    .optional()
    .ok()
    .flatten()
    .unwrap_or(false)
}

fn load_id_set(conn: &Connection, table: &str, col: &str) -> StoreResult<HashSet<String>> {
    let sql = format!("SELECT {col} FROM {table}");
    let mut stmt = conn.prepare(&sql)?;
    let mut rows = stmt.query([])?;
    let mut out = HashSet::new();
    while let Some(r) = rows.next()? {
        out.insert(r.get::<_, String>(0)?);
    }
    Ok(out)
}

fn read_sql_row(r: &rusqlite::Row<'_>, ncols: usize) -> rusqlite::Result<Vec<SqlValue>> {
    let mut vals = Vec::with_capacity(ncols);
    for i in 0..ncols {
        vals.push(r.get::<_, SqlValue>(i)?);
    }
    Ok(vals)
}

fn sql_str(vals: &[SqlValue], idx: usize) -> Option<&str> {
    match vals.get(idx) {
        Some(SqlValue::Text(s)) => Some(s.as_str()),
        _ => None,
    }
}

fn sql_i64(vals: &[SqlValue], idx: usize) -> i64 {
    match vals.get(idx) {
        Some(SqlValue::Integer(n)) => *n,
        _ => 0,
    }
}

fn placeholders(n: usize) -> String {
    (1..=n).map(|i| format!("?{i}")).collect::<Vec<_>>().join(",")
}

/// Copy rows via `INSERT OR IGNORE` with prepared statements and an optional FK filter.
fn merge_table_ignore<F>(
    cconn: &Connection,
    tx: &Transaction<'_>,
    table: &str,
    cols: &[&str],
    require_in_primary: bool,
    mut keep: F,
) -> StoreResult<()>
where
    F: FnMut(&[SqlValue]) -> bool,
{
    if !sqlite_has_table(cconn, table) || (require_in_primary && !sqlite_has_table(tx, table)) {
        return Ok(());
    }
    let col_list = cols.join(", ");
    let sel_sql = format!("SELECT {col_list} FROM {table}");
    let ins_sql = format!(
        "INSERT OR IGNORE INTO {table} ({col_list}) VALUES ({})",
        placeholders(cols.len())
    );
    let mut cstmt = cconn.prepare(&sel_sql)?;
    let mut ins = tx.prepare_cached(&ins_sql)?;
    let mut rows = cstmt.query([])?;
    while let Some(r) = rows.next()? {
        let vals = read_sql_row(r, cols.len())?;
        if keep(&vals) {
            let _ = ins.execute(params_from_iter(vals.iter()));
        }
    }
    Ok(())
}

/// Upsert rows keeping the strictly newer `updated_at_ms` row via a single SQLite `ON CONFLICT`
/// statement (`WHERE excluded.updated_at_ms > <table>.updated_at_ms`) — zero per-row SELECTs.
fn merge_table_newer_ts<F>(
    cconn: &Connection,
    tx: &Transaction<'_>,
    table: &str,
    cols: &[&str],
    pk_cols: &[&str],
    require_in_primary: bool,
    mut keep: F,
) -> StoreResult<()>
where
    F: FnMut(&[SqlValue]) -> bool,
{
    if !sqlite_has_table(cconn, table) || (require_in_primary && !sqlite_has_table(tx, table)) {
        return Ok(());
    }
    let col_list = cols.join(", ");
    let pk_list = pk_cols.join(", ");
    let updates: Vec<String> = cols
        .iter()
        .filter(|c| !pk_cols.contains(c))
        .map(|c| format!("{c} = excluded.{c}"))
        .collect();
    let sel_sql = format!("SELECT {col_list} FROM {table}");
    let upsert_sql = format!(
        "INSERT INTO {table} ({col_list}) VALUES ({}) ON CONFLICT({pk_list}) DO UPDATE SET {} WHERE excluded.updated_at_ms > {table}.updated_at_ms",
        placeholders(cols.len()),
        updates.join(", "),
    );
    let mut cstmt = cconn.prepare(&sel_sql)?;
    let mut upsert = tx.prepare_cached(&upsert_sql)?;
    let mut rows = cstmt.query([])?;
    while let Some(r) = rows.next()? {
        let vals = read_sql_row(r, cols.len())?;
        if keep(&vals) {
            let _ = upsert.execute(params_from_iter(vals.iter()));
        }
    }
    Ok(())
}

/// Merge child rows using `INSERT OR REPLACE` when `should_replace` holds, else `INSERT OR IGNORE`,
/// with both statements prepared once outside the scan loop.
#[allow(clippy::too_many_arguments)]
fn merge_table_replace_if<FK, FR>(
    cconn: &Connection,
    tx: &Transaction<'_>,
    table: &str,
    select_sql: &str,
    cols: &[&str],
    mut keep: FK,
    mut should_replace: FR,
) -> StoreResult<()>
where
    FK: FnMut(&[SqlValue]) -> bool,
    FR: FnMut(&[SqlValue]) -> bool,
{
    if !sqlite_has_table(cconn, table) {
        return Ok(());
    }
    let col_list = cols.join(", ");
    let ph = placeholders(cols.len());
    let rep_sql = format!("INSERT OR REPLACE INTO {table} ({col_list}) VALUES ({ph})");
    let ign_sql = format!("INSERT OR IGNORE INTO {table} ({col_list}) VALUES ({ph})");
    let mut cstmt = cconn.prepare(select_sql)?;
    let mut rep = tx.prepare_cached(&rep_sql)?;
    let mut ign = tx.prepare_cached(&ign_sql)?;
    let mut rows = cstmt.query([])?;
    while let Some(r) = rows.next()? {
        let vals = read_sql_row(r, cols.len())?;
        if !keep(&vals) {
            continue;
        }
        if should_replace(&vals) {
            let _ = rep.execute(params_from_iter(vals.iter()));
        } else {
            let _ = ign.execute(params_from_iter(vals.iter()));
        }
    }
    Ok(())
}

/// Full Schema v1 + v2 + v3 semantic merge from `cconn` (conflict DB) into `pconn` (primary DB).
pub(crate) fn merge_conflict_db_into_primary(
    pconn: &mut Connection,
    cconn: &Connection,
    ts: i64,
) -> StoreResult<(usize, usize)> {
    let mut merged_inserted = 0usize;
    let mut merged_updated = 0usize;

    let c_asset_cols = table_columns(cconn, "assets").unwrap_or_default();
    let has_v2 = c_asset_cols.contains("rotation_deg")
        && c_asset_cols.contains("focal_x")
        && c_asset_cols.contains("media_flags");
    let has_v3_c = c_asset_cols.contains("domain")
        && c_asset_cols.contains("representation")
        && c_asset_cols.contains("bundle_policy");

    let tx = pconn.transaction_with_behavior(TransactionBehavior::Immediate)?;
    let p_asset_cols = table_columns(&tx, "assets").unwrap_or_default();
    let merge_v2 = has_v2
        && p_asset_cols.contains("rotation_deg")
        && p_asset_cols.contains("focal_x")
        && p_asset_cols.contains("media_flags");
    let merge_v3 = has_v3_c
        && p_asset_cols.contains("domain")
        && p_asset_cols.contains("representation")
        && p_asset_cols.contains("bundle_policy");

    // 0. Harvest deletion tombstones from BOTH primary and conflict DBs (`workflow_kv` + active `undo_log`).
    let primary_tombstones = harvest_tombstones(&tx);
    let conflict_tombstones = harvest_tombstones(cconn);
    let mut combined_tombstones = primary_tombstones.clone();
    for (k, c_ts) in &conflict_tombstones {
        combined_tombstones
            .entry(k.clone())
            .and_modify(|p_ts| *p_ts = (*p_ts).max(*c_ts))
            .or_insert(*c_ts);
    }

    // Preload primary asset state in one sequential scan (eliminates N per-asset SELECTs).
    // Value: (mtime_ms, btime_ms, is_deleted, deleted_at_ms)
    let mut primary_assets: HashMap<String, (i64, i64, bool, Option<i64>)> = HashMap::new();
    {
        let mut stmt = tx.prepare("SELECT id, mtime_ms, btime_ms, is_deleted, deleted_at_ms FROM assets")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            primary_assets.insert(
                r.get::<_, String>(0)?,
                (
                    r.get::<_, i64>(1)?,
                    r.get::<_, i64>(2)?,
                    r.get::<_, i64>(3)? != 0,
                    r.get::<_, Option<i64>>(4)?,
                ),
            );
        }
    }

    // Propagate conflict hard-delete tombstones against older primary assets so deletions sync cleanly.
    {
        let mut del_asset = tx.prepare_cached("DELETE FROM assets WHERE id = ?1")?;
        for (tkey, &del_ts) in &conflict_tombstones {
            if let Some(aid) = tkey.strip_prefix("asset:") {
                if let Some(&(pm, pb, _pdel, pdel_at)) = primary_assets.get(aid) {
                    let p_eff = pm.max(pb).max(pdel_at.unwrap_or(0));
                    if p_eff <= del_ts {
                        if del_asset.execute(params![aid]).unwrap_or(0) > 0 {
                            primary_assets.remove(aid);
                            merged_updated += 1;
                        }
                    }
                }
            }
        }
    }

    let mut primary_mtimes: HashMap<String, i64> = primary_assets
        .iter()
        .map(|(k, &(m, _, _, _))| (k.clone(), m))
        .collect();
    let mut newer_asset_ids: HashSet<String> = HashSet::new();

    // 1. Merge `assets` (all v1 + v2 + v3 columns in one streaming SELECT on conflict DB,
    //    enforcing both hard-delete and soft-delete tombstone guards).
    {
        let v2_sel = if merge_v2 {
            ", COALESCE(xmp_mtime_ns, 0), COALESCE(rotation_deg, 0), focal_x, focal_y, \
             COALESCE(media_flags, 0), COALESCE(frame_count, 1), raw_preview_offset, \
             raw_preview_len, color_profile"
        } else {
            ", 0, 0, NULL, NULL, 0, 1, NULL, NULL, NULL"
        };
        let v3_sel = if merge_v3 {
            ", COALESCE(domain, 0), COALESCE(representation, 0), COALESCE(subtype, 0), \
             COALESCE(card_grammar, 0), COALESCE(traits, 0), COALESCE(compound_kind, 0), \
             COALESCE(compound_count, 0), COALESCE(bundle_policy, 0)"
        } else {
            ", 0, 0, 0, 0, 0, 0, 0, 0"
        };
        let asset_sql = format!("SELECT {ASSET_SELECT_COLS}{v2_sel}{v3_sel} FROM assets");
        let mut cstmt = cconn.prepare(&asset_sql)?;
        let mut upd_base = tx.prepare_cached(
            "UPDATE assets SET
                name = ?1, star = ?2, triage = ?3, annotation = ?4, url = ?5,
                is_deleted = ?6, deleted_at_ms = ?7, is_missing = ?8, ai_privacy = ?9,
                extra_json = ?10, dominant_rgb = ?11, palettes_json = ?12,
                thumb_rel_path = ?13, thumb_max_dim = ?14, width = ?15, height = ?16,
                size_bytes = ?17, duration_sec = ?18, content_prefix_sha1 = ?19,
                content_sha256 = ?20, mtime_ms = ?21, file_mtime_ns = ?22
             WHERE id = ?23",
        )?;
        let mut ins_base = tx.prepare_cached(
            "INSERT OR IGNORE INTO assets (
                id, root_id, rel_path, fs_dev, fs_ino, content_prefix_sha1, content_sha256,
                name, ext, mime, width, height, size_bytes, duration_sec, btime_ms, mtime_ms,
                file_mtime_ns, star, triage, is_deleted, deleted_at_ms, is_missing, url, annotation,
                dominant_rgb, palettes_json, thumb_rel_path, thumb_max_dim, ai_privacy, extra_json
             ) VALUES (
                ?1,?2,?3,?4,?5,?6,?7,?8,?9,?10,?11,?12,?13,?14,?15,?16,
                ?17,?18,?19,?20,?21,?22,?23,?24,?25,?26,?27,?28,?29,?30
             )",
        )?;
        let mut upd_v2 = if merge_v2 {
            Some(tx.prepare_cached(
                "UPDATE assets SET
                    xmp_mtime_ns = ?1, rotation_deg = ?2, focal_x = ?3, focal_y = ?4,
                    media_flags = ?5, frame_count = ?6, raw_preview_offset = ?7,
                    raw_preview_len = ?8, color_profile = ?9
                 WHERE id = ?10",
            )?)
        } else {
            None
        };
        let mut upd_v3 = if merge_v3 {
            Some(tx.prepare_cached(
                "UPDATE assets SET
                    domain = ?1, representation = ?2, subtype = ?3, card_grammar = ?4,
                    traits = ?5, compound_kind = ?6, compound_count = ?7, bundle_policy = ?8
                 WHERE id = ?9",
            )?)
        } else {
            None
        };

        let mut crows = cstmt.query([])?;
        while let Some(r) = crows.next()? {
            let row = read::map_asset_row(r)?;
            let c_eff = row.mtime_ms.max(row.deleted_at_ms.unwrap_or(0));
            // Hard-delete tombstone guard: never resurrect an asset deleted at >= conflict row timestamp.
            if let Some(&tomb_ts) = combined_tombstones.get(&tombstone_key("asset", &row.id)) {
                if c_eff.max(row.btime_ms) <= tomb_ts {
                    continue;
                }
            }
            let apply_ext = match primary_assets.get(&row.id).copied() {
                Some((pm, _pb, p_deleted, p_del_at)) => {
                    let p_eff = pm.max(p_del_at.unwrap_or(0));
                    let should_update = if p_deleted && !row.is_deleted {
                        // Primary soft-deleted: only resurrect if conflict was explicitly edited strictly AFTER delete.
                        c_eff > p_eff
                    } else if !p_deleted && row.is_deleted {
                        // Conflict soft-deleted: deletion wins on newer OR equal timestamp.
                        c_eff >= p_eff
                    } else {
                        c_eff > p_eff || row.mtime_ms > pm
                    };
                    if should_update {
                        upd_base.execute(params![
                            row.name, row.star, row.triage, row.annotation, row.url,
                            i64::from(row.is_deleted), row.deleted_at_ms, i64::from(row.is_missing),
                            row.ai_privacy, row.extra_json, row.dominant_rgb, row.palettes_json,
                            row.thumb_rel_path, row.thumb_max_dim, row.width, row.height,
                            row.size_bytes, row.duration_sec, row.content_prefix_sha1,
                            row.content_sha256, row.mtime_ms, row.file_mtime_ns, row.id,
                        ])?;
                        primary_assets.insert(
                            row.id.clone(),
                            (row.mtime_ms, row.btime_ms, row.is_deleted, row.deleted_at_ms),
                        );
                        primary_mtimes.insert(row.id.clone(), row.mtime_ms);
                        merged_updated += 1;
                        true
                    } else {
                        false
                    }
                }
                None => {
                    let changed = ins_base
                        .execute(params![
                            row.id, row.root_id, row.rel_path, row.fs_dev, row.fs_ino,
                            row.content_prefix_sha1, row.content_sha256, row.name, row.ext,
                            row.mime, row.width, row.height, row.size_bytes, row.duration_sec,
                            row.btime_ms, row.mtime_ms, row.file_mtime_ns, row.star, row.triage,
                            i64::from(row.is_deleted), row.deleted_at_ms, i64::from(row.is_missing),
                            row.url, row.annotation, row.dominant_rgb, row.palettes_json,
                            row.thumb_rel_path, row.thumb_max_dim, row.ai_privacy, row.extra_json,
                        ])
                        .unwrap_or(0);
                    if changed > 0 {
                        primary_assets.insert(
                            row.id.clone(),
                            (row.mtime_ms, row.btime_ms, row.is_deleted, row.deleted_at_ms),
                        );
                        primary_mtimes.insert(row.id.clone(), row.mtime_ms);
                        merged_inserted += 1;
                        true
                    } else {
                        false
                    }
                }
            };
            if apply_ext {
                if let Some(ref mut st) = upd_v2 {
                    let _ = st.execute(params![
                        r.get::<_, i64>(30)?,
                        r.get::<_, i64>(31)?,
                        r.get::<_, Option<f64>>(32)?,
                        r.get::<_, Option<f64>>(33)?,
                        r.get::<_, i64>(34)?,
                        r.get::<_, i64>(35)?.max(1),
                        r.get::<_, Option<i64>>(36)?,
                        r.get::<_, Option<i64>>(37)?,
                        r.get::<_, Option<String>>(38)?,
                        row.id,
                    ]);
                }
                if let Some(ref mut st) = upd_v3 {
                    let _ = st.execute(params![
                        r.get::<_, i64>(39)?,
                        r.get::<_, i64>(40)?,
                        r.get::<_, i64>(41)?,
                        r.get::<_, i64>(42)?,
                        r.get::<_, i64>(43)?,
                        r.get::<_, i64>(44)?,
                        r.get::<_, i64>(45)?,
                        r.get::<_, i64>(46)?,
                        row.id,
                    ]);
                }
                newer_asset_ids.insert(row.id);
            }
        }
    }

    // 2. Merge `tags` (keyed by `name_lower`) + `asset_tags`
    if sqlite_has_table(cconn, "tags") {
        let mut tstmt = cconn.prepare(
            "SELECT name, name_lower, is_starred, in_history, color, updated_at_ms FROM tags",
        )?;
        let mut ups = tx.prepare_cached(
            "INSERT INTO tags (name, name_lower, is_starred, in_history, color, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4, ?5, ?6)
             ON CONFLICT(name_lower) DO UPDATE SET
               is_starred = MAX(tags.is_starred, excluded.is_starred),
               in_history = MAX(tags.in_history, excluded.in_history),
               color = CASE WHEN excluded.updated_at_ms > tags.updated_at_ms AND excluded.color IS NOT NULL THEN excluded.color ELSE COALESCE(tags.color, excluded.color) END,
               updated_at_ms = MAX(tags.updated_at_ms, excluded.updated_at_ms)",
        )?;
        let mut trows = tstmt.query([])?;
        while let Some(r) = trows.next()? {
            let name_lower: String = r.get(1)?;
            let upd: i64 = r.get(5)?;
            if let Some(&tomb_ts) = combined_tombstones.get(&tombstone_key("tag", &name_lower)) {
                if upd <= tomb_ts {
                    continue;
                }
            }
            let _ = ups.execute(params![
                r.get::<_, String>(0)?,
                name_lower,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, Option<String>>(4)?,
                upd,
            ]);
        }
    }
    // Propagate conflict tag deletions when newer than primary tag.
    {
        let mut del_tag = tx.prepare_cached("DELETE FROM tags WHERE name_lower = ?1 AND updated_at_ms <= ?2")?;
        for (tkey, &del_ts) in &conflict_tombstones {
            if let Some(low) = tkey.strip_prefix("tag:") {
                let _ = del_tag.execute(params![low, del_ts]);
            }
        }
    }
    if sqlite_has_table(cconn, "asset_tags") && sqlite_has_table(cconn, "tags") {
        let mut tag_ids: HashMap<String, i64> = HashMap::new();
        {
            let mut stmt = tx.prepare("SELECT name_lower, id FROM tags")?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                tag_ids.insert(r.get::<_, String>(0)?, r.get::<_, i64>(1)?);
            }
        }
        let mut atstmt = cconn.prepare(
            "SELECT at.asset_id, t.name, t.name_lower, at.is_shadow
             FROM asset_tags at JOIN tags t ON t.id = at.tag_id",
        )?;
        let mut ins_tag = tx.prepare_cached(
            "INSERT OR IGNORE INTO tags (name, name_lower, is_starred, in_history, updated_at_ms)
             VALUES (?1, ?2, 0, 1, ?3)",
        )?;
        let mut sel_tid = tx.prepare_cached("SELECT id FROM tags WHERE name_lower = ?1")?;
        let mut ins_at = tx.prepare_cached(
            "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow) VALUES (?1, ?2, ?3)",
        )?;
        let mut atrows = atstmt.query([])?;
        while let Some(r) = atrows.next()? {
            let aid: String = r.get(0)?;
            if !primary_mtimes.contains_key(&aid) {
                continue;
            }
            let tname: String = r.get(1)?;
            let low: String = r.get(2)?;
            if combined_tombstones.contains_key(&tombstone_key("tag", &low))
                && !tag_ids.contains_key(&low)
            {
                continue;
            }
            let is_shadow: i64 = r.get(3)?;
            let tid = if let Some(&id) = tag_ids.get(&low) {
                Some(id)
            } else {
                let _ = ins_tag.execute(params![tname, low, ts]);
                sel_tid.query_row(params![&low], |pr| pr.get::<_, i64>(0)).ok().inspect(|&id| {
                    tag_ids.insert(low, id);
                })
            };
            if let Some(tid) = tid {
                let _ = ins_at.execute(params![aid, tid, is_shadow]);
            }
        }
    }

    // 3. Merge `folders` (two-pass parent-safe) + `asset_folders` (with deletion tombstone guard)
    let mut primary_folder_upd: HashMap<String, i64> = HashMap::new();
    {
        let mut stmt = tx.prepare("SELECT id, updated_at_ms FROM folders")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            primary_folder_upd.insert(r.get::<_, String>(0)?, r.get::<_, i64>(1)?);
        }
    }
    // Apply conflict hard-delete tombstones against older primary folders.
    {
        let mut del_f = tx.prepare_cached("DELETE FROM folders WHERE id = ?1")?;
        for (tkey, &del_ts) in &conflict_tombstones {
            if let Some(fid) = tkey.strip_prefix("folder:") {
                if let Some(&pu) = primary_folder_upd.get(fid) {
                    if pu <= del_ts && del_f.execute(params![fid]).unwrap_or(0) > 0 {
                        primary_folder_upd.remove(fid);
                    }
                }
            }
        }
    }
    if sqlite_has_table(cconn, "folders") {
        let fsql = format!("SELECT {FOLDER_SELECT_COLS} FROM folders");
        let mut fstmt = cconn.prepare(&fsql)?;
        let mut frows = fstmt.query([])?;
        let mut ins_f = tx.prepare_cached(
            "INSERT OR IGNORE INTO folders (
                id, parent_id, name, description, icon, icon_color, source, fs_rel_dir,
                sort_order, order_by, sort_increase, password_hash, password_tips,
                ai_indexing_allowed, mcp_visible, cloud_ai_allowed, blueprint_json,
                created_at_ms, updated_at_ms, extra_json
             ) VALUES (
                ?1, NULL, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15, ?16, ?17, ?18, ?19
             )",
        )?;
        let mut upd_f = tx.prepare_cached(
            "UPDATE folders SET
                name = ?1, description = ?2, icon = ?3, icon_color = ?4,
                sort_order = ?5, order_by = ?6, sort_increase = ?7,
                password_hash = ?8, password_tips = ?9,
                ai_indexing_allowed = ?10, mcp_visible = ?11, cloud_ai_allowed = ?12,
                blueprint_json = ?13, updated_at_ms = ?14, extra_json = ?15
             WHERE id = ?16",
        )?;
        let mut inserted_parents: Vec<(String, String)> = Vec::new();
        let mut updated_parents: Vec<(String, Option<String>)> = Vec::new();
        while let Some(r) = frows.next()? {
            let f = read::map_folder_row(r)?;
            if let Some(&tomb_ts) = combined_tombstones.get(&tombstone_key("folder", &f.id)) {
                if f.updated_at_ms.max(f.created_at_ms) <= tomb_ts {
                    continue;
                }
            }
            match primary_folder_upd.get(&f.id).copied() {
                None => {
                    let _ = ins_f.execute(params![
                        f.id, f.name, f.description, f.icon, f.icon_color, f.source, f.fs_rel_dir,
                        f.sort_order, f.order_by, i64::from(f.sort_increase), f.password_hash,
                        f.password_tips, i64::from(f.ai_indexing_allowed), i64::from(f.mcp_visible),
                        i64::from(f.cloud_ai_allowed), f.blueprint_json, f.created_at_ms,
                        f.updated_at_ms, f.extra_json,
                    ]);
                    primary_folder_upd.insert(f.id.clone(), f.updated_at_ms);
                    if let Some(pid) = f.parent_id {
                        inserted_parents.push((f.id, pid));
                    }
                }
                Some(pu) if f.updated_at_ms > pu => {
                    let _ = upd_f.execute(params![
                        f.name, f.description, f.icon, f.icon_color, f.sort_order, f.order_by,
                        i64::from(f.sort_increase), f.password_hash, f.password_tips,
                        i64::from(f.ai_indexing_allowed), i64::from(f.mcp_visible),
                        i64::from(f.cloud_ai_allowed), f.blueprint_json, f.updated_at_ms,
                        f.extra_json, f.id,
                    ]);
                    primary_folder_upd.insert(f.id.clone(), f.updated_at_ms);
                    updated_parents.push((f.id, f.parent_id));
                }
                _ => {}
            }
        }
        let mut upd_parent = tx.prepare_cached("UPDATE folders SET parent_id = ?1 WHERE id = ?2")?;
        for (fid, pid) in inserted_parents {
            if pid != fid && primary_folder_upd.contains_key(&pid) {
                let _ = upd_parent.execute(params![pid, fid]);
            }
        }
        let mut sel_parent = tx.prepare_cached("SELECT parent_id FROM folders WHERE id = ?1")?;
        for (fid, pid_opt) in updated_parents {
            match pid_opt {
                None => {
                    let _ = upd_parent.execute(params![Option::<String>::None, fid]);
                }
                Some(pid) if pid != fid && primary_folder_upd.contains_key(&pid) => {
                    // Prevent creating a folder cycle if `fid` is currently an ancestor of `pid`.
                    let mut creates_cycle = false;
                    let mut cur = Some(pid.clone());
                    let mut depth = 0usize;
                    while let Some(node) = cur {
                        if node == fid {
                            creates_cycle = true;
                            break;
                        }
                        depth += 1;
                        if depth > 64 {
                            creates_cycle = true;
                            break;
                        }
                        cur = sel_parent
                            .query_row(params![node], |r| r.get::<_, Option<String>>(0))
                            .ok()
                            .flatten();
                    }
                    if !creates_cycle {
                        let _ = upd_parent.execute(params![pid, fid]);
                    }
                }
                _ => {}
            }
        }
    }
    merge_table_ignore(
        cconn,
        &tx,
        "asset_folders",
        &["asset_id", "folder_id", "added_at_ms"],
        false,
        |v| {
            sql_str(v, 0).is_some_and(|a| primary_mtimes.contains_key(a))
                && sql_str(v, 1).is_some_and(|f| primary_folder_upd.contains_key(f))
        },
    )?;

    // 4. Merge `smart_folders`, `saved_filters`, `tag_groups`, `tag_group_members`, ontology & rules
    {
        let mut del_sf = tx.prepare_cached("DELETE FROM smart_folders WHERE id = ?1 AND updated_at_ms <= ?2")?;
        let mut del_svf = tx.prepare_cached("DELETE FROM saved_filters WHERE id = ?1 AND updated_at_ms <= ?2")?;
        for (tkey, &del_ts) in &conflict_tombstones {
            if let Some(id) = tkey.strip_prefix("smart_folder:") {
                let _ = del_sf.execute(params![id, del_ts]);
            } else if let Some(id) = tkey.strip_prefix("saved_filter:") {
                let _ = del_svf.execute(params![id, del_ts]);
            }
        }
    }
    merge_table_newer_ts(
        cconn,
        &tx,
        "smart_folders",
        &["id", "parent_id", "name", "icon", "icon_color", "description", "conditions_json", "sort_order", "updated_at_ms"],
        &["id"],
        false,
        |v| {
            let id = sql_str(v, 0).unwrap_or("");
            let upd = sql_i64(v, 8);
            combined_tombstones
                .get(&tombstone_key("smart_folder", id))
                .is_none_or(|&t| upd > t)
        },
    )?;
    merge_table_newer_ts(
        cconn,
        &tx,
        "saved_filters",
        &["id", "name", "rule_json", "sort_order", "updated_at_ms"],
        &["id"],
        false,
        |v| {
            let id = sql_str(v, 0).unwrap_or("");
            let upd = sql_i64(v, 4);
            combined_tombstones
                .get(&tombstone_key("saved_filter", id))
                .is_none_or(|&t| upd > t)
        },
    )?;
    merge_table_ignore(
        cconn,
        &tx,
        "tag_groups",
        &["id", "name", "color", "description", "sort_order"],
        false,
        |_| true,
    )?;
    let valid_tgs = load_id_set(&tx, "tag_groups", "id")?;
    merge_table_ignore(
        cconn,
        &tx,
        "tag_group_members",
        &["group_id", "tag_name_lower", "sort_order"],
        false,
        |v| sql_str(v, 0).is_some_and(|g| valid_tgs.contains(g)),
    )?;
    merge_table_ignore(cconn, &tx, "tag_synonyms", &["alias_lower", "canonical"], false, |_| true)?;
    merge_table_ignore(cconn, &tx, "tag_parents", &["child_lower", "parent_canonical"], false, |_| true)?;
    merge_table_ignore(cconn, &tx, "exclusive_folder_groups", &["id", "name", "folder_ids_json"], false, |_| true)?;
    merge_table_ignore(cconn, &tx, "auto_triage_rules", &["id", "name", "enabled", "rule_json", "sort_order"], false, |_| true)?;

    // 5. Merge `stacks` & `stack_members`
    merge_table_ignore(
        cconn,
        &tx,
        "stacks",
        &["id", "name", "lead_asset_id", "created_at_ms"],
        false,
        |v| sql_str(v, 2).is_some_and(|a| primary_mtimes.contains_key(a)),
    )?;
    let valid_stacks = load_id_set(&tx, "stacks", "id")?;
    merge_table_ignore(
        cconn,
        &tx,
        "stack_members",
        &["stack_id", "asset_id", "position"],
        false,
        |v| {
            sql_str(v, 0).is_some_and(|s| valid_stacks.contains(s))
                && sql_str(v, 1).is_some_and(|a| primary_mtimes.contains_key(a))
        },
    )?;

    // 6. Merge `moodboards` & `moodboard_nodes` (v1 + v2 node columns)
    let mut newer_boards: HashSet<String> = HashSet::new();
    if sqlite_has_table(cconn, "moodboards") {
        let mut primary_mb_upd: HashMap<String, i64> = HashMap::new();
        {
            let mut stmt = tx.prepare("SELECT id, updated_at_ms FROM moodboards")?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                primary_mb_upd.insert(r.get::<_, String>(0)?, r.get::<_, i64>(1)?);
            }
        }
        let mut del_mb = tx.prepare_cached("DELETE FROM moodboards WHERE id = ?1 AND updated_at_ms <= ?2")?;
        for (tkey, &del_ts) in &conflict_tombstones {
            if let Some(id) = tkey.strip_prefix("moodboard:") {
                if del_mb.execute(params![id, del_ts]).unwrap_or(0) > 0 {
                    primary_mb_upd.remove(id);
                }
            }
        }
        let mut stmt = cconn.prepare("SELECT id, name, canvas_state_json, updated_at_ms FROM moodboards")?;
        let mut rep = tx.prepare_cached(
            "INSERT INTO moodboards (id, name, canvas_state_json, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(id) DO UPDATE SET
               name = excluded.name,
               canvas_state_json = excluded.canvas_state_json,
               updated_at_ms = excluded.updated_at_ms",
        )?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let id: String = r.get(0)?;
            let upd: i64 = r.get(3)?;
            if let Some(&tomb_ts) = combined_tombstones.get(&tombstone_key("moodboard", &id)) {
                if upd <= tomb_ts {
                    continue;
                }
            }
            if primary_mb_upd.get(&id).is_none_or(|&pu| upd > pu) {
                let _ = rep.execute(params![id, r.get::<_, String>(1)?, r.get::<_, Option<String>>(2)?, upd]);
                newer_boards.insert(id);
            }
        }
    }
    if sqlite_has_table(cconn, "moodboard_nodes") {
        let valid_boards = load_id_set(&tx, "moodboards", "id")?;
        let mb_cols = table_columns(cconn, "moodboard_nodes").unwrap_or_default();
        let mb_sel = if mb_cols.contains("rotation") && mb_cols.contains("kind") {
            "SELECT id, board_id, asset_id, x, y, w, h, z_index, note, rotation, locked, kind, meta_json FROM moodboard_nodes"
        } else {
            "SELECT id, board_id, asset_id, x, y, w, h, z_index, note, 0.0, 0, 'asset', NULL FROM moodboard_nodes"
        };
        merge_table_replace_if(
            cconn,
            &tx,
            "moodboard_nodes",
            mb_sel,
            &["id", "board_id", "asset_id", "x", "y", "w", "h", "z_index", "note", "rotation", "locked", "kind", "meta_json"],
            |v| sql_str(v, 1).is_some_and(|b| valid_boards.contains(b)),
            |v| sql_str(v, 1).is_some_and(|b| newer_boards.contains(b)),
        )?;
    }

    // 7. Merge `people` & `asset_people`
    if sqlite_has_table(cconn, "people") {
        let mut stmt = cconn.prepare("SELECT id, name, seq, favorite, hidden FROM people")?;
        let mut ups = tx.prepare_cached(
            "INSERT INTO people (id, name, seq, favorite, hidden) VALUES (?1, ?2, ?3, ?4, ?5)
             ON CONFLICT(id) DO UPDATE SET
               name = CASE WHEN people.name = '' AND excluded.name != '' THEN excluded.name ELSE people.name END,
               favorite = MAX(people.favorite, excluded.favorite)",
        )?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let _ = ups.execute(params![
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, i64>(4)?,
            ]);
        }
    }
    let valid_people = load_id_set(&tx, "people", "id")?;
    merge_table_ignore(
        cconn,
        &tx,
        "asset_people",
        &["asset_id", "person_id"],
        false,
        |v| {
            sql_str(v, 0).is_some_and(|a| primary_mtimes.contains_key(a))
                && sql_str(v, 1).is_some_and(|p| valid_people.contains(p))
        },
    )?;

    // 8. Merge `asset_exif`, `asset_ai_meta`, `asset_ocr`
    let has_asset0 = |v: &[SqlValue]| sql_str(v, 0).is_some_and(|a| primary_mtimes.contains_key(a));
    let newer_asset0 = |v: &[SqlValue]| sql_str(v, 0).is_some_and(|a| newer_asset_ids.contains(a));
    merge_table_replace_if(
        cconn,
        &tx,
        "asset_exif",
        "SELECT asset_id, camera, lens, iso, aperture, focal_length, shutter_sec, taken_at_ms, orientation, color_space, gps_lat, gps_lon, raw_exif_json FROM asset_exif",
        &["asset_id", "camera", "lens", "iso", "aperture", "focal_length", "shutter_sec", "taken_at_ms", "orientation", "color_space", "gps_lat", "gps_lon", "raw_exif_json"],
        has_asset0,
        newer_asset0,
    )?;
    merge_table_replace_if(
        cconn,
        &tx,
        "asset_ai_meta",
        "SELECT asset_id, generator, prompt, negative_prompt, model_name, model_hash, sampler, scheduler, seed, steps, cfg_scale, loras_json, workflow_json, raw_params_text FROM asset_ai_meta",
        &["asset_id", "generator", "prompt", "negative_prompt", "model_name", "model_hash", "sampler", "scheduler", "seed", "steps", "cfg_scale", "loras_json", "workflow_json", "raw_params_text"],
        has_asset0,
        newer_asset0,
    )?;
    merge_table_newer_ts(
        cconn,
        &tx,
        "asset_ocr",
        &["asset_id", "text", "empty_stamp", "lang", "updated_at_ms"],
        &["asset_id"],
        false,
        has_asset0,
    )?;

    // 9. Merge Schema v2 tables
    merge_table_newer_ts(
        cconn,
        &tx,
        "asset_quality",
        &["asset_id", "aesthetic_score", "is_utility", "blur_score", "eyes_closed", "sharp_score", "updated_at_ms"],
        &["asset_id"],
        false,
        has_asset0,
    )?;
    merge_table_newer_ts(
        cconn,
        &tx,
        "asset_ai_enrichment",
        &["asset_id", "caption", "style", "lighting", "mood", "shadow_tags_json", "model_id", "updated_at_ms"],
        &["asset_id"],
        false,
        has_asset0,
    )?;
    merge_table_ignore(
        cconn,
        &tx,
        "video_keyframes",
        &["asset_id", "frame_idx", "ts_sec", "thumb_rel_path", "extra_json"],
        false,
        has_asset0,
    )?;
    merge_table_ignore(cconn, &tx, "dup_ignore_pairs", &["asset_a", "asset_b", "created_at_ms"], false, |_| true)?;
    merge_table_newer_ts(
        cconn,
        &tx,
        "audio_waveforms",
        &["asset_id", "peaks", "sample_rate", "bitrate_kbps", "bpm", "updated_at_ms"],
        &["asset_id"],
        false,
        has_asset0,
    )?;
    // Key-level / structural `workflow_kv` merge (never clobbers unrelated keys inside JSON objects
    // or distinct entries in `vault_folders` / `shelf` / `video_bookmarks` / `watch_stats`).
    merge_workflow_kv_key_level(cconn, &tx)?;

    // Persist combined deletion tombstones into durable `workflow_kv(section = 'sync_tombstones')`
    // so subsequent conflict merges remember hard deletes even after `undo_log` compaction.
    if !combined_tombstones.is_empty() && sqlite_has_table(&tx, "workflow_kv") {
        let mut sorted: Vec<(&String, &i64)> = combined_tombstones.iter().collect();
        if sorted.len() > MAX_PERSISTED_TOMBSTONES {
            sorted.sort_by(|a, b| b.1.cmp(a.1).then_with(|| a.0.cmp(b.0)));
            sorted.truncate(MAX_PERSISTED_TOMBSTONES);
        }
        let mut ups_tomb = tx.prepare_cached(
            "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(section, key) DO UPDATE SET
                value_json = excluded.value_json,
                updated_at_ms = excluded.updated_at_ms
             WHERE excluded.updated_at_ms > workflow_kv.updated_at_ms",
        )?;
        for (k, &del_ts) in sorted {
            let kind = k.split_once(':').map(|(p, _)| p).unwrap_or("entity");
            let val = json!({ "kind": kind, "deletedAtMs": del_ts }).to_string();
            let _ = ups_tomb.execute(params![SYNC_TOMBSTONES_SECTION, k, val, del_ts]);
        }
    }

    // 9b. Merge Schema v3 tables (when present in both conflict & primary DBs)
    merge_table_ignore(
        cconn,
        &tx,
        "asset_members",
        &[
            "id", "parent_asset_id", "root_id", "rel_path", "role", "is_primary", "sort_order",
            "frame_index", "weight_value", "sub_label", "ext", "size_bytes", "width", "height",
            "fs_dev", "fs_ino", "file_mtime_ns", "content_prefix_sha1", "content_sha256",
            "is_missing", "meta_json",
        ],
        true,
        |v| sql_str(v, 1).is_some_and(|p| primary_mtimes.contains_key(p)),
    )?;
    merge_table_ignore(
        cconn,
        &tx,
        "bundle_suppressions",
        &["root_id", "dir_rel", "group_key", "created_at_ms"],
        true,
        |_| true,
    )?;
    merge_table_newer_ts(
        cconn,
        &tx,
        "asset_payloads",
        &["asset_id", "payload_kind", "schema_version", "mime", "body_text", "body_json", "preview_text", "content_sha256", "updated_at_ms"],
        &["asset_id"],
        true,
        has_asset0,
    )?;
    merge_table_newer_ts(
        cconn,
        &tx,
        "asset_domain_meta",
        &[
            "asset_id", "font_family", "font_subfamily", "font_style_cls", "font_license",
            "font_cjk_mask", "font_axes_json", "audio_bpm", "audio_key", "audio_lufs",
            "audio_ucs_cat", "mesh_triangles", "mesh_materials", "pbr_slots_mask",
            "aigc_arch", "page_count", "code_lang", "aggregation_key",
            "embedded_preview_json", "meta_json", "updated_at_ms",
        ],
        &["asset_id"],
        true,
        has_asset0,
    )?;
    merge_table_newer_ts(
        cconn,
        &tx,
        "asset_text_content",
        &["asset_id", "source_kind", "chunk_index", "ts_start_sec", "ts_end_sec", "lang", "text", "updated_at_ms"],
        &["asset_id", "source_kind", "chunk_index"],
        true,
        has_asset0,
    )?;
    merge_table_ignore(
        cconn,
        &tx,
        "asset_links",
        &["src_asset_id", "dst_asset_id", "link_kind", "meta_json", "created_at_ms"],
        true,
        |v| {
            sql_str(v, 0).is_some_and(|s| primary_mtimes.contains_key(s))
                && sql_str(v, 1).is_some_and(|d| primary_mtimes.contains_key(d))
        },
    )?;

    // 10. Rebuild `fts_assets` if present so full-text search never drifts out of sync.
    if detect_fts_table(&tx) {
        rebuild_fts_in_tx(&tx)?;
    }

    let _ = tx.execute(
        "INSERT INTO library_meta (key, value) VALUES ('updated_at_ms', ?1)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        params![ts.to_string()],
    );

    tx.commit()?;
    Ok((merged_inserted, merged_updated))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AssetRow, AssetUpsert, Store, TagMutation};
    use serde_json::json;
    use std::fs;
    use std::path::PathBuf;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn tmp_dir(tag: &str) -> PathBuf {
        let ns = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let p = std::env::temp_dir().join(format!("trove_w2_cm_{tag}_{}_{ns}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        p
    }

    fn mk_asset(id: &str, name: &str, mtime_ms: i64, is_deleted: bool) -> AssetUpsert {
        let row = AssetRow {
            id: id.to_string(),
            root_id: "managed".to_string(),
            rel_path: format!("aa/{id}__{name}.png"),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: name.to_string(),
            ext: "png".to_string(),
            mime: None,
            width: Some(128.0),
            height: Some(128.0),
            size_bytes: 128,
            duration_sec: None,
            btime_ms: 1_700_000_000_000,
            mtime_ms,
            file_mtime_ns: 0,
            star: 0,
            triage: 0,
            is_deleted,
            deleted_at_ms: if is_deleted { Some(mtime_ms) } else { None },
            is_missing: false,
            url: String::new(),
            annotation: String::new(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        };
        AssetUpsert {
            asset: row,
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        }
    }

    #[test]
    fn wave2_conflict_merge_hard_soft_tombstones_and_key_level_workflow_kv() {
        let base = tmp_dir("tombstones_kv");
        let lib_dir = base.join("Sync.trovelib");
        let mut st = Store::create_managed(&lib_dir, "Sync").unwrap();

        // Seed shared baseline: assets A, B, C + tag "legacy"
        let t0 = 1_700_000_001_000i64;
        st.upsert_assets_batch(
            &[
                mk_asset("A_PRIM_DEL", "alpha", t0, false),
                mk_asset("B_CONF_DEL", "beta", t0, false),
                mk_asset("C_SOFT_DEL", "gamma", t0, false),
            ],
            "seed baseline",
        )
        .unwrap();
        st.mutate_tags(
            &TagMutation::AddToAssets {
                asset_ids: vec!["C_SOFT_DEL".into()],
                tags: vec!["legacy".into()],
                is_shadow: false,
            },
            "seed tag",
        )
        .unwrap();
        // Flush WAL so a clean file copy becomes the conflict SQLite replica
        st.checkpoint(true).unwrap();
        let conflict_db = lib_dir.join("catalog.sqlite-conflict-20260601");
        fs::copy(lib_dir.join("catalog.sqlite"), &conflict_db).unwrap();

        // --- Mutate PRIMARY ---
        let t1 = t0 + 10_000;
        // 1. Hard-delete A_PRIM_DEL + record tombstone at t1
        st.remove_assets_from_catalog(&["A_PRIM_DEL".to_string()], "hard delete A")
            .unwrap();
        st.record_sync_tombstones(&[("asset", "A_PRIM_DEL")], t1)
            .unwrap();
        // 2. Delete tag "legacy" via normal API (records DeleteTag in undo_log!)
        st.mutate_tags(
            &TagMutation::DeleteTag {
                name: "legacy".into(),
            },
            "delete legacy tag",
        )
        .unwrap();
        // 3. Populate primary workflow_kv sections
        st.workflow_mutate_json(
            "workflow_kv.set",
            &json!({
                "section": "collected_source_urls",
                "key": "ledger",
                "value": {"https://primary.example/1": "P1"}
            })
            .to_string(),
        )
        .unwrap();
        st.workflow_mutate_json(
            "workflow_kv.set",
            &json!({
                "section": "workspace_presets",
                "key": "p1",
                "value": {"id": "p1", "name": "Colorist", "updatedAtMs": t1}
            })
            .to_string(),
        )
        .unwrap();
        st.workflow_mutate_json(
            "workflow_kv.set",
            &json!({
                "section": "vault_folders",
                "key": "list",
                "value": ["F_VAULT_1"]
            })
            .to_string(),
        )
        .unwrap();
        st.workflow_mutate_json(
            "workflow_kv.set",
            &json!({
                "section": "watch_stats",
                "key": "C_SOFT_DEL",
                "value": {"playCount": 3, "totalWatchedSec": 45.5, "lastWatchedAtMs": 1000}
            })
            .to_string(),
        )
        .unwrap();
        st.workflow_mutate_json(
            "workflow_kv.set",
            &json!({
                "section": "video_bookmarks",
                "key": "C_SOFT_DEL",
                "value": [{"id": "bm1", "tsSec": 1.5, "label": "Intro", "updatedAtMs": t1}]
            })
            .to_string(),
        )
        .unwrap();

        // --- Mutate CONFLICT replica independently ---
        let t2 = t0 + 20_000;
        {
            let cconn = Connection::open(&conflict_db).unwrap();
            // 1. Hard-delete B_CONF_DEL in conflict replica + tombstone at t2 (> primary t0)
            cconn
                .execute("DELETE FROM assets WHERE id = 'B_CONF_DEL'", [])
                .unwrap();
            cconn
                .execute(
                    "INSERT OR REPLACE INTO workflow_kv (section, key, value_json, updated_at_ms)
                     VALUES (?1, 'asset:B_CONF_DEL', ?2, ?3)",
                    params![
                        SYNC_TOMBSTONES_SECTION,
                        json!({"kind": "asset", "id": "B_CONF_DEL", "deletedAtMs": t2}).to_string(),
                        t2
                    ],
                )
                .unwrap();
            // 2. Soft-delete C_SOFT_DEL in conflict replica at t2 (> primary t0)
            cconn
                .execute(
                    "UPDATE assets SET is_deleted = 1, deleted_at_ms = ?1, mtime_ms = ?1 WHERE id = 'C_SOFT_DEL'",
                    params![t2],
                )
                .unwrap();
            // 3. Populate conflict workflow_kv with disjoint keys / updates
            cconn
                .execute(
                    "INSERT OR REPLACE INTO workflow_kv (section, key, value_json, updated_at_ms)
                     VALUES ('collected_source_urls', 'ledger', ?1, ?2)",
                    params![json!({"https://conflict.example/2": "C2"}).to_string(), t2],
                )
                .unwrap();
            cconn
                .execute(
                    "INSERT OR REPLACE INTO workflow_kv (section, key, value_json, updated_at_ms)
                     VALUES ('workspace_presets', 'p2', ?1, ?2)",
                    params![json!({"id": "p2", "name": "3D LookDev", "updatedAtMs": t2}).to_string(), t2],
                )
                .unwrap();
            cconn
                .execute(
                    "INSERT OR REPLACE INTO workflow_kv (section, key, value_json, updated_at_ms)
                     VALUES ('vault_folders', 'list', ?1, ?2)",
                    params![json!(["F_VAULT_2"]).to_string(), t2],
                )
                .unwrap();
            cconn
                .execute(
                    "INSERT OR REPLACE INTO workflow_kv (section, key, value_json, updated_at_ms)
                     VALUES ('watch_stats', 'C_SOFT_DEL', ?1, ?2)",
                    params![
                        json!({"playCount": 7, "totalWatchedSec": 20.0, "lastWatchedAtMs": 2500}).to_string(),
                        t2
                    ],
                )
                .unwrap();
            cconn
                .execute(
                    "INSERT OR REPLACE INTO workflow_kv (section, key, value_json, updated_at_ms)
                     VALUES ('video_bookmarks', 'C_SOFT_DEL', ?1, ?2)",
                    params![
                        json!([{"id": "bm2", "tsSec": 9.2, "label": "Climax", "updatedAtMs": t2}]).to_string(),
                        t2
                    ],
                )
                .unwrap();
        }

        // Execute full semantic conflict merge
        let cconn = Connection::open(&conflict_db).unwrap();
        let (_ins, _upd) = merge_conflict_db_into_primary(st.conn_mut(), &cconn, t2 + 1000).unwrap();
        drop(cconn);

        // Assert 1: A_PRIM_DEL stays deleted (NOT resurrected as zombie!)
        let a_cnt: i64 = st
            .conn()
            .query_row("SELECT COUNT(*) FROM assets WHERE id = 'A_PRIM_DEL'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(a_cnt, 0, "primary hard-delete tombstone must prevent zombie resurrection");

        // Assert 2: B_CONF_DEL deletion propagated from conflict replica!
        let b_cnt: i64 = st
            .conn()
            .query_row("SELECT COUNT(*) FROM assets WHERE id = 'B_CONF_DEL'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(b_cnt, 0, "conflict hard-delete tombstone must propagate to primary");

        // Assert 3: C_SOFT_DEL soft-delete propagated!
        let c_del: i64 = st
            .conn()
            .query_row("SELECT is_deleted FROM assets WHERE id = 'C_SOFT_DEL'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(c_del, 1, "newer conflict soft-delete must propagate");

        // Assert 4: Tag "legacy" deleted via undo_log NOT resurrected!
        let tag_cnt: i64 = st
            .conn()
            .query_row("SELECT COUNT(*) FROM tags WHERE name_lower = 'legacy'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(tag_cnt, 0, "undo_log tag tombstone must prevent tag resurrection");

        // Assert 5: Key-level workflow_kv merges
        let urls_raw: String = st
            .conn()
            .query_row(
                "SELECT value_json FROM workflow_kv WHERE section = 'collected_source_urls' AND key = 'ledger'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let urls: serde_json::Value = serde_json::from_str(&urls_raw).unwrap();
        assert_eq!(urls["https://primary.example/1"], json!("P1"));
        assert_eq!(urls["https://conflict.example/2"], json!("C2"));

        let preset_cnt: i64 = st
            .conn()
            .query_row("SELECT COUNT(*) FROM workflow_kv WHERE section = 'workspace_presets'", [], |r| r.get(0))
            .unwrap();
        assert_eq!(preset_cnt, 2, "both disjoint workspace presets must survive");

        let vault_raw: String = st
            .conn()
            .query_row(
                "SELECT value_json FROM workflow_kv WHERE section = 'vault_folders' AND key = 'list'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let vault: Vec<String> = serde_json::from_str(&vault_raw).unwrap();
        assert!(vault.contains(&"F_VAULT_1".to_string()) && vault.contains(&"F_VAULT_2".to_string()));

        let ws_raw: String = st
            .conn()
            .query_row(
                "SELECT value_json FROM workflow_kv WHERE section = 'watch_stats' AND key = 'C_SOFT_DEL'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let ws: serde_json::Value = serde_json::from_str(&ws_raw).unwrap();
        assert_eq!(ws["playCount"], json!(7));
        assert_eq!(ws["totalWatchedSec"], json!(45.5));
        assert_eq!(ws["lastWatchedAtMs"], json!(2500));

        let bm_raw: String = st
            .conn()
            .query_row(
                "SELECT value_json FROM workflow_kv WHERE section = 'video_bookmarks' AND key = 'C_SOFT_DEL'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        let bms: Vec<serde_json::Value> = serde_json::from_str(&bm_raw).unwrap();
        assert_eq!(bms.len(), 2, "video_bookmarks must merge by id: {bms:?}");

        let _ = fs::remove_dir_all(&base);
    }
}
