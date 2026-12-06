//! First-class MCP 2.0 write tools (`item_update`, `moodboard_create`, `stack_create`).
//! Every write tool enforces `--allow-write`, `NO_MCP` fail-closed isolation,
//! In-Place physical-folder guards, and `dry_run=true` default preview.

use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use trove_core::asset::clean_name;
use trove_core::library::load_item_raw;
use trove_core::LibraryMode;
use trove_store::{MoodboardNodeRow, MoodboardRow, StackRow, WorkflowMutation};
use trove_write::guard::{acquire_write_lock_for_lib, ensure_writable_for_lib};
use trove_write::item_update::{apply as apply_legacy_item_update, build_changes};
use trove_write::store_ops::update_items_from_spec_managed;

use crate::privacy::check_visible_item;
use crate::tools_read::{
    arg_bool, arg_opt_str, merged_str_list_arg, parse_str_list_arg, parse_triage_value,
    triage_label,
};
use crate::{gen_workflow_id, now_ms, Session};

pub(crate) fn ensure_write_enabled(sess: &Session) -> Result<(), String> {
    if !sess.allow_write {
        return Err("写操作未启用：服务端要用 --allow-write 启动才能写库（当前只读）".into());
    }
    Ok(())
}

fn dedup_str_list(items: Vec<String>, case_insensitive: bool) -> Vec<String> {
    let mut seen = HashSet::with_capacity(items.len());
    let mut out = Vec::with_capacity(items.len());
    for s in items {
        let key = if case_insensitive {
            s.to_lowercase()
        } else {
            s.clone()
        };
        if seen.insert(key) {
            out.push(s);
        }
    }
    out
}

pub(crate) fn tool_item_update(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;

    // Flatten optional nested `patch` object (top-level keys override `patch` if duplicated).
    let mut eff = Map::new();
    if let Some(patch_obj) = args.get("patch").and_then(|v| v.as_object()) {
        for (k, v) in patch_obj {
            eff.insert(k.clone(), v.clone());
        }
    }
    for (k, v) in args {
        if k != "patch" {
            eff.insert(k.clone(), v.clone());
        }
    }

    let dry_run = arg_bool(&eff, &["dry_run"], true);
    let force = arg_bool(&eff, &["force"], false);
    let jdir_opt = arg_opt_str(&eff, &["journal_dir", "journalDir"]).map(PathBuf::from);

    // 1. Collect target item IDs (`id`, `iid`, and `ids`, deduplicated preserving order)
    let mut raw_ids = Vec::new();
    for key in ["id", "iid"] {
        if let Some(one) = arg_opt_str(&eff, &[key]) {
            raw_ids.push(one.to_string());
        }
    }
    raw_ids.extend(parse_str_list_arg(eff.get("ids")));
    let target_ids = dedup_str_list(raw_ids, false);
    if target_ids.is_empty() {
        return Err("item_update 缺少目标条目 id / iid 或 ids".into());
    }

    // 2. Parse & pre-validate mutation fields
    let want_name: Option<String> = eff
        .get("name")
        .filter(|v| !v.is_null())
        .map(|nv| {
            let raw_s = nv.as_str().ok_or_else(|| "name 必须是字符串".to_string())?;
            clean_name(raw_s)
        })
        .transpose()?;

    let want_star: Option<i64> = eff
        .get("star")
        .filter(|v| !v.is_null())
        .map(|sv| {
            let v = sv
                .as_i64()
                .or_else(|| sv.as_str().and_then(|s| s.trim().parse::<i64>().ok()))
                .ok_or_else(|| "star 必须是整数 0..=5".to_string())?;
            if !(0..=5).contains(&v) {
                return Err("star 必须在 0..=5 之间".to_string());
            }
            Ok(v)
        })
        .transpose()?;

    let want_triage: Option<u8> = eff
        .get("triage")
        .filter(|v| !v.is_null())
        .map(parse_triage_value)
        .transpose()?;

    let parse_nullable_str = |key: &str, label: &str| -> Result<Option<String>, String> {
        match eff.get(key) {
            None => Ok(None),
            Some(v) if v.is_null() => Ok(Some(String::new())),
            Some(v) => v
                .as_str()
                .map(|s| Some(s.to_string()))
                .ok_or_else(|| format!("{label} 只能是字符串或 null")),
        }
    };
    let want_ann = parse_nullable_str("annotation", "annotation")?;
    let want_url = parse_nullable_str("url", "url")?;

    let want_deleted: Option<bool> = eff
        .get("is_deleted")
        .or_else(|| eff.get("isDeleted"))
        .filter(|v| !v.is_null())
        .map(|v| {
            v.as_bool()
                .ok_or_else(|| "is_deleted 必须是布尔值".to_string())
        })
        .transpose()?;

    let replace_tags = eff
        .get("tags")
        .filter(|v| !v.is_null())
        .map(|tv| dedup_str_list(parse_str_list_arg(Some(tv)), true));
    let add_tags = merged_str_list_arg(&eff, "tags_add", "addTags");
    let remove_tags = merged_str_list_arg(&eff, "tags_remove", "removeTags");
    let has_tag_op = replace_tags.is_some() || !add_tags.is_empty() || !remove_tags.is_empty();

    let replace_folders = eff
        .get("folders")
        .filter(|v| !v.is_null())
        .map(|fv| dedup_str_list(parse_str_list_arg(Some(fv)), false));
    let add_folders = merged_str_list_arg(&eff, "folders_add", "addFolders");
    let remove_folders = merged_str_list_arg(&eff, "folders_remove", "removeFolders");
    let has_folder_op =
        replace_folders.is_some() || !add_folders.is_empty() || !remove_folders.is_empty();

    if want_name.is_none()
        && want_star.is_none()
        && want_triage.is_none()
        && want_ann.is_none()
        && want_url.is_none()
        && want_deleted.is_none()
        && !has_tag_op
        && !has_folder_op
    {
        return Err(
            "item_update 至少需要提供一个修改字段（star/annotation/url/tags_add/tags_remove/folders_add/folders_remove/name/triage/is_deleted）"
                .into(),
        );
    }

    // 3. Enforce fail-closed MCP privacy checks & In-Place fs-folder guard BEFORE dry_run or write
    let (mode, diffs, would_change_lines, normalized_spec) = {
        let lib = sess.lib_mut()?;
        if want_triage.is_some() && lib.mode == LibraryMode::EagleLegacy {
            return Err("triage 审片状态仅支持原生 .trovelib / In-Place 库".into());
        }

        for iid in &target_ids {
            let _ = check_visible_item(lib, iid)?;
        }

        // Refuse assigning into or referencing ANY missing or mcp_visible=0 folder (zero oracle).
        for fid in replace_folders
            .iter()
            .flatten()
            .chain(add_folders.iter())
            .chain(remove_folders.iter())
        {
            if !lib.folder_nodes.contains_key(fid) || !lib.is_folder_mcp_visible(fid) {
                return Err(format!("文件夹不存在：{fid}"));
            }
        }

        // In-Place physical folder safety check (mirrors store_ops.rs even in dry_run=true).
        let fs_folders_map: HashMap<&str, &str> = if lib.mode == LibraryMode::InPlace
            && (replace_folders.is_some() || !add_folders.is_empty())
        {
            lib.flat_folders
                .iter()
                .filter(|f| f.source == "fs")
                .map(|f| (f.id.as_str(), f.name.as_str()))
                .collect()
        } else {
            HashMap::new()
        };
        for fid in &add_folders {
            if let Some(&fname) = fs_folders_map.get(fid.as_str()) {
                return Err(format!(
                    "[fs_folder_readonly] 原位模式下禁止向物理磁盘目录（{fname} / {fid}）添加虚拟归属映射，请改用虚拟文件夹或在 Finder 移动文件"
                ));
            }
        }

        // Build normalized spec map for execution
        let mut spec = Map::new();
        if let Some(ref nn) = want_name {
            spec.insert("name".into(), json!(nn));
        }
        if let Some(s) = want_star {
            spec.insert("star".into(), json!(s));
        }
        if let Some(t) = want_triage {
            spec.insert("triage".into(), json!(t as i64));
        }
        if let Some(ref a) = want_ann {
            spec.insert(
                "annotation".into(),
                if a.is_empty() { Value::Null } else { json!(a) },
            );
        }
        if let Some(ref u) = want_url {
            spec.insert("url".into(), if u.is_empty() { Value::Null } else { json!(u) });
        }
        if let Some(d) = want_deleted {
            spec.insert("isDeleted".into(), json!(d));
        }
        if let Some(ref rt) = replace_tags {
            spec.insert("tags".into(), json!(rt));
        } else {
            if !add_tags.is_empty() {
                spec.insert("tags_add".into(), json!(add_tags));
            }
            if !remove_tags.is_empty() {
                spec.insert("tags_remove".into(), json!(remove_tags));
            }
        }
        if let Some(ref rf) = replace_folders {
            spec.insert("folders".into(), json!(rf));
        } else {
            if !add_folders.is_empty() {
                spec.insert("folders_add".into(), json!(add_folders));
            }
            if !remove_folders.is_empty() {
                spec.insert("folders_remove".into(), json!(remove_folders));
            }
        }

        // Compute deterministic per-item diff preview
        let mut diffs: Vec<Value> = Vec::new();
        let mut lines: Vec<String> = Vec::new();
        for iid in &target_ids {
            let rec = &lib.records[*lib.id_to_idx.get(iid).unwrap()];
            let mut ch = Map::new();
            let mut notes: Vec<String> = Vec::new();

            if let Some(ref nn) = want_name {
                if rec.name != *nn {
                    ch.insert("name".into(), json!({"from": rec.name, "to": nn}));
                    notes.push(format!("name: {} → {nn}", rec.name));
                }
            }
            if let Some(s) = want_star {
                let cur = rec.star.unwrap_or(0);
                if cur != s {
                    ch.insert("star".into(), json!({"from": cur, "to": s}));
                    notes.push(format!("star: ★{cur} → ★{s}"));
                }
            }
            if let Some(t) = want_triage {
                if rec.triage != t {
                    ch.insert(
                        "triage".into(),
                        json!({"from": triage_label(rec.triage), "to": triage_label(t)}),
                    );
                    notes.push(format!(
                        "triage: {} → {}",
                        triage_label(rec.triage),
                        triage_label(t)
                    ));
                }
            }
            if let Some(ref a) = want_ann {
                if rec.annotation.as_str() != a.as_str() {
                    ch.insert(
                        "annotation".into(),
                        json!({"from": rec.annotation.as_str(), "to": a}),
                    );
                    notes.push("更新备注".into());
                }
            }
            if let Some(ref u) = want_url {
                if rec.url.as_str() != u.as_str() {
                    ch.insert("url".into(), json!({"from": rec.url.as_str(), "to": u}));
                    notes.push("更新 URL".into());
                }
            }
            if let Some(d) = want_deleted {
                if rec.is_deleted != d {
                    ch.insert("isDeleted".into(), json!({"from": rec.is_deleted, "to": d}));
                    notes.push(if d { "移入回收站".into() } else { "从回收站还原".into() });
                }
            }
            if let Some(ref rt) = replace_tags {
                if rec.tags != *rt {
                    ch.insert("tags".into(), json!({"from": rec.tags, "to": rt}));
                    notes.push(format!("tags → {}", rt.len()));
                }
            } else if !add_tags.is_empty() || !remove_tags.is_empty() {
                let mut next = rec.tags.clone();
                for rem in &remove_tags {
                    let rl = rem.to_lowercase();
                    next.retain(|x| x.trim().to_lowercase() != rl);
                }
                for add in &add_tags {
                    let al = add.to_lowercase();
                    if !next.iter().any(|x| x.trim().to_lowercase() == al) {
                        next.push(add.clone());
                    }
                }
                if next != rec.tags {
                    ch.insert("tags".into(), json!({"from": rec.tags, "to": next}));
                    notes.push(format!("tags: {} → {}", rec.tags.len(), next.len()));
                }
            }
            if let Some(ref rf) = replace_folders {
                for fid in rf {
                    if let Some(&fname) = fs_folders_map.get(fid.as_str()) {
                        if !rec.folders.iter().any(|c| c == fid) {
                            return Err(format!(
                                "[fs_folder_readonly] 原位模式下禁止向物理磁盘目录（{fname} / {fid}）添加虚拟归属映射，请改用虚拟文件夹或在 Finder 移动文件"
                            ));
                        }
                    }
                }
                if rec.folders != *rf {
                    ch.insert("folders".into(), json!({"from": rec.folders, "to": rf}));
                    notes.push(format!("folders → {}", rf.len()));
                }
            } else if !add_folders.is_empty() || !remove_folders.is_empty() {
                let mut next = rec.folders.clone();
                for rem in &remove_folders {
                    next.retain(|x| x != rem);
                }
                for add in &add_folders {
                    if !next.contains(add) {
                        next.push(add.clone());
                    }
                }
                if next != rec.folders {
                    ch.insert("folders".into(), json!({"from": rec.folders, "to": next}));
                    notes.push(format!("folders: {} → {}", rec.folders.len(), next.len()));
                }
            }

            if !ch.is_empty() {
                lines.push(format!("{} ({}): {}", rec.id, rec.name, notes.join(", ")));
                diffs.push(json!({
                    "id": rec.id,
                    "name": rec.name,
                    "changes": ch,
                    "notes": notes,
                }));
            }
        }
        (lib.mode, diffs, lines, spec)
    };

    if dry_run {
        return Ok(json!({
            "action": "item.update",
            "dry_run": true,
            "needs_write": true,
            "targetCount": target_ids.len(),
            "changeCount": diffs.len(),
            "would_change": would_change_lines,
            "items": diffs,
        }));
    }
    if diffs.is_empty() {
        return Ok(json!({
            "action": "item.update",
            "dry_run": false,
            "updated": 0,
            "ids": [],
            "would_change": [],
            "items": [],
            "notes": ["所有字段与当前值一致，无实际写入"],
        }));
    }

    // 4. Commit atomically with SQLite Undo/Redo (ManagedV1 / InPlace) or SHA-256 Journal (EagleLegacy)
    if mode != LibraryMode::EagleLegacy {
        let label = format!("MCP 更新资产 ({})", diffs.len());
        let (_, res) = update_items_from_spec_managed(
            &sess.path,
            sess.lib.as_ref(),
            &target_ids,
            &normalized_spec,
            Some(&label),
            force,
        )
        .map_err(|e| e.to_string())?;
        let mut out = res.as_object().cloned().unwrap_or_default();
        out.insert("action".into(), json!("item.update"));
        out.insert("dry_run".into(), json!(false));
        out.insert("undoSupported".into(), json!(true));
        out.insert("redoSupported".into(), json!(true));
        out.insert("undoMode".into(), json!("sqlite_tx"));
        out.insert("items".into(), Value::Array(diffs));
        let out_val = Value::Object(out);
        sess.after_self_write(&out_val);
        return Ok(out_val);
    }

    let mut planned = Vec::with_capacity(target_ids.len());
    for iid in &target_ids {
        if let Some(raw) = load_item_raw(&sess.path, iid) {
            let (ch, _) = build_changes(&raw, &normalized_spec).map_err(|e| e.to_string())?;
            if !ch.is_empty() {
                planned.push((iid.clone(), ch));
            }
        }
    }
    if planned.is_empty() {
        return Ok(json!({
            "action": "item.update",
            "dry_run": false,
            "updated": 0,
            "ids": [],
            "items": [],
        }));
    }
    let res = apply_legacy_item_update(
        &sess.path,
        &planned,
        "mcp-item-update",
        jdir_opt.as_deref(),
        force,
        true,
    )
    .map_err(|e| e.to_string())?;
    sess.forget();
    let mut out = res.as_object().cloned().unwrap_or_default();
    out.insert("action".into(), json!("item.update"));
    out.insert("dry_run".into(), json!(false));
    out.insert("undoSupported".into(), json!(true));
    out.insert("redoSupported".into(), json!(false));
    out.insert("undoMode".into(), json!("sha256_journal"));
    out.insert("items".into(), Value::Array(diffs));
    Ok(Value::Object(out))
}

pub(crate) fn run_moodboard_create(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;
    let name = arg_opt_str(args, &["name"])
        .ok_or("moodboard_create：name 不能为空")?
        .to_string();
    let dry = arg_bool(args, &["dry_run"], true);
    let lib = sess.lib_mut()?;
    if lib.mode == LibraryMode::EagleLegacy {
        return Err("moodboard_create 仅支持原生 .trovelib / 原位库".into());
    }

    let board_id = gen_workflow_id("mb");
    let mut nodes: Vec<MoodboardNodeRow> = Vec::new();
    let mut seen_node_items: Vec<String> = Vec::new();

    if let Some(raw_nodes) = args.get("nodes").and_then(|v| v.as_array()) {
        for (idx, nv) in raw_nodes.iter().enumerate() {
            let no = nv
                .as_object()
                .ok_or("moodboard_create：nodes 元素必须是对象")?;
            let kind = no
                .get("kind")
                .and_then(|v| v.as_str())
                .unwrap_or("asset")
                .to_string();
            let aid = arg_opt_str(no, &["item_id", "itemId", "asset_id", "assetId"])
                .unwrap_or("")
                .to_string();
            if !aid.is_empty() || kind == "asset" {
                let _ = check_visible_item(lib, &aid)?;
                seen_node_items.push(aid.clone());
            }
            nodes.push(MoodboardNodeRow {
                id: format!("{board_id}_n_{idx}"),
                board_id: board_id.clone(),
                asset_id: aid,
                x: no
                    .get("x")
                    .and_then(|v| v.as_f64())
                    .unwrap_or((idx % 4) as f64 * 320.0),
                y: no
                    .get("y")
                    .and_then(|v| v.as_f64())
                    .unwrap_or((idx / 4) as f64 * 260.0),
                w: no.get("w").and_then(|v| v.as_f64()).unwrap_or(280.0).max(40.0),
                h: no.get("h").and_then(|v| v.as_f64()).unwrap_or(220.0).max(40.0),
                z_index: no
                    .get("z_index")
                    .or_else(|| no.get("zIndex"))
                    .and_then(|v| v.as_i64())
                    .unwrap_or(idx as i64),
                note: no
                    .get("note")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string(),
                rotation: no.get("rotation").and_then(|v| v.as_f64()).unwrap_or(0.0),
                locked: arg_bool(no, &["locked"], false),
                kind,
                meta_json: None,
            });
        }
    } else if let Some(item_ids) = args.get("item_ids").and_then(|v| v.as_array()) {
        for (idx, iv) in item_ids.iter().enumerate() {
            let aid = iv.as_str().map(str::trim).unwrap_or("");
            let (_, rec) = check_visible_item(lib, aid)?;
            let aspect = match (rec.width, rec.height) {
                (Some(w), Some(h)) if w > 0.0 && h > 0.0 => (w / h).clamp(0.4, 2.5),
                _ => 4.0 / 3.0,
            };
            seen_node_items.push(aid.to_string());
            nodes.push(MoodboardNodeRow {
                id: format!("{board_id}_n_{idx}"),
                board_id: board_id.clone(),
                asset_id: aid.to_string(),
                x: (idx % 4) as f64 * 320.0,
                y: (idx / 4) as f64 * 320.0,
                w: 280.0,
                h: (280.0 / aspect).clamp(120.0, 420.0),
                z_index: idx as i64,
                note: String::new(),
                rotation: 0.0,
                locked: false,
                kind: "asset".into(),
                meta_json: None,
            });
        }
    }

    if dry {
        return Ok(json!({
            "action": "moodboard.create",
            "dry_run": true,
            "needs_write": true,
            "would_change": [format!("新建情绪板「{name}」，包含 {} 个节点", nodes.len())],
            "nodeCount": nodes.len(),
            "itemIds": seen_node_items,
        }));
    }

    let lib_path = lib.path.clone();
    ensure_writable_for_lib(&lib_path, Some(lib), false).map_err(|e| e.to_string())?;
    let _lock = acquire_write_lock_for_lib(&lib_path, Some(lib)).map_err(|e| e.to_string())?;
    let node_count = nodes.len();
    let board = MoodboardRow {
        id: board_id.clone(),
        name: name.clone(),
        canvas_state_json: None,
        updated_at_ms: now_ms(),
        nodes,
    };
    {
        let mtx = lib.store.as_ref().ok_or("managed store unavailable")?;
        let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertMoodboard(board),
                &format!("MCP 创建情绪板「{name}」"),
            )
            .map_err(|e| e.to_string())?;
    }
    let out = json!({
        "action": "moodboard.create",
        "dry_run": false,
        "id": board_id,
        "name": name,
        "nodeCount": node_count,
        "itemIds": seen_node_items,
    });
    sess.after_self_write(&out);
    Ok(out)
}

pub(crate) fn run_stack_create(
    sess: &mut Session,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    ensure_write_enabled(sess)?;
    let dedup_ids = dedup_str_list(parse_str_list_arg(args.get("ids")), false);
    if dedup_ids.len() < 2 {
        return Err("stack_create：ids 至少需要 2 个不重复条目 ID".into());
    }
    let dry = arg_bool(args, &["dry_run"], true);
    let lib = sess.lib_mut()?;
    if lib.mode == LibraryMode::EagleLegacy {
        return Err("stack_create 仅支持原生 .trovelib / 原位库".into());
    }

    for id in &dedup_ids {
        let _ = check_visible_item(lib, id)?;
    }
    let lead_id = match arg_opt_str(args, &["lead_id", "leadId"]) {
        Some(lid) => {
            let _ = check_visible_item(lib, lid)?;
            if !dedup_ids.iter().any(|x| x == lid) {
                return Err(format!("lead_id 必须包含在 ids 中：{lid}"));
            }
            lid.to_string()
        }
        None => dedup_ids[0].clone(),
    };
    let name = arg_opt_str(args, &["name"])
        .map(str::to_string)
        .unwrap_or_else(|| format!("Stack ({} items)", dedup_ids.len()));

    if dry {
        return Ok(json!({
            "action": "stack.create",
            "dry_run": true,
            "needs_write": true,
            "would_change": [format!("新建叠放组「{name}」（{} 项，封面 {lead_id}）", dedup_ids.len())],
            "leadId": lead_id,
            "ids": dedup_ids,
        }));
    }

    let lib_path = lib.path.clone();
    ensure_writable_for_lib(&lib_path, Some(lib), false).map_err(|e| e.to_string())?;
    let _lock = acquire_write_lock_for_lib(&lib_path, Some(lib)).map_err(|e| e.to_string())?;
    let stack_id = gen_workflow_id("stk");
    let row = StackRow {
        id: stack_id.clone(),
        name: name.clone(),
        lead_asset_id: lead_id.clone(),
        created_at_ms: now_ms(),
        member_ids: dedup_ids.clone(),
    };
    {
        let mtx = lib.store.as_ref().ok_or("managed store unavailable")?;
        let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertStack(row),
                &format!("MCP 创建叠放组「{name}」"),
            )
            .map_err(|e| e.to_string())?;
    }
    let out = json!({
        "action": "stack.create",
        "dry_run": false,
        "id": stack_id,
        "name": name,
        "leadId": lead_id,
        "ids": dedup_ids,
    });
    sess.after_self_write(&out);
    Ok(out)
}
