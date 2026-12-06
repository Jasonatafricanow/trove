//! Table-driven semantic conflict DB merger (`merge_latest`) with zero N+1 queries,
//! preloaded primary key/timestamp indices, and cached prepared statements.

use rusqlite::types::Value as SqlValue;
use rusqlite::{params, params_from_iter, Connection, OptionalExtension, Transaction, TransactionBehavior};
use std::collections::{HashMap, HashSet};

use crate::read::{self, ASSET_SELECT_COLS, FOLDER_SELECT_COLS};
use crate::schema::{rebuild_fts_in_tx, table_columns};
use crate::{detect_fts_table, StoreResult};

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

    // Preload primary asset IDs -> mtime_ms in one sequential scan (eliminates N per-asset SELECTs).
    let mut primary_mtimes: HashMap<String, i64> = HashMap::new();
    {
        let mut stmt = tx.prepare("SELECT id, mtime_ms FROM assets")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            primary_mtimes.insert(r.get::<_, String>(0)?, r.get::<_, i64>(1)?);
        }
    }
    let mut newer_asset_ids: HashSet<String> = HashSet::new();

    // 1. Merge `assets` (all v1 + v2 + v3 columns in one streaming SELECT on conflict DB)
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
            let apply_ext = match primary_mtimes.get(&row.id).copied() {
                Some(pm) if row.mtime_ms > pm => {
                    upd_base.execute(params![
                        row.name, row.star, row.triage, row.annotation, row.url,
                        i64::from(row.is_deleted), row.deleted_at_ms, i64::from(row.is_missing),
                        row.ai_privacy, row.extra_json, row.dominant_rgb, row.palettes_json,
                        row.thumb_rel_path, row.thumb_max_dim, row.width, row.height,
                        row.size_bytes, row.duration_sec, row.content_prefix_sha1,
                        row.content_sha256, row.mtime_ms, row.file_mtime_ns, row.id,
                    ])?;
                    primary_mtimes.insert(row.id.clone(), row.mtime_ms);
                    merged_updated += 1;
                    true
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
                        primary_mtimes.insert(row.id.clone(), row.mtime_ms);
                        merged_inserted += 1;
                        true
                    } else {
                        false
                    }
                }
                _ => false,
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
            let _ = ups.execute(params![
                r.get::<_, String>(0)?,
                r.get::<_, String>(1)?,
                r.get::<_, i64>(2)?,
                r.get::<_, i64>(3)?,
                r.get::<_, Option<String>>(4)?,
                r.get::<_, i64>(5)?,
            ]);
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

    // 3. Merge `folders` (two-pass parent-safe) + `asset_folders`
    let mut primary_folder_upd: HashMap<String, i64> = HashMap::new();
    {
        let mut stmt = tx.prepare("SELECT id, updated_at_ms FROM folders")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            primary_folder_upd.insert(r.get::<_, String>(0)?, r.get::<_, i64>(1)?);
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
    merge_table_newer_ts(
        cconn,
        &tx,
        "smart_folders",
        &["id", "parent_id", "name", "icon", "icon_color", "description", "conditions_json", "sort_order", "updated_at_ms"],
        &["id"],
        false,
        |_| true,
    )?;
    merge_table_newer_ts(
        cconn,
        &tx,
        "saved_filters",
        &["id", "name", "rule_json", "sort_order", "updated_at_ms"],
        &["id"],
        false,
        |_| true,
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
    merge_table_newer_ts(
        cconn,
        &tx,
        "workflow_kv",
        &["section", "key", "value_json", "updated_at_ms"],
        &["section", "key"],
        false,
        |_| true,
    )?;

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
