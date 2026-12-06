//! Library-level metadata transaction wrapper (`meta_apply`), op constants, and unified
//! 6-key `RESULT_KEYS` shape — aligned with `src/eagle_meta_tx.py`.

use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use trove_core::{load_item_raw, valid_id};

use crate::atomic::{atomic_write_json, jload, now_ms, ts_name, WResult, WriteError};
use crate::journal::{
    acquire_write_lock, ensure_writable, prepare_item_meta, rel_in_root, reserve_emulate_backup,
    update_mtime_index, write_emulate_backup, Journal,
};

pub const OP_FOLDER_CREATE: &str = "folder-create";
pub const OP_FOLDER_RENAME: &str = "folder-rename";
pub const OP_FOLDER_DELETE: &str = "folder-delete";
pub const OP_FOLDER_MOVE: &str = "folder-move";
pub const OP_FOLDER_SORT: &str = "folder-sort";
pub const OP_FOLDER_ORDER_BY: &str = "folder-orderby";
pub const OP_SMARTFOLDER_CREATE: &str = "smartfolder-create";
pub const OP_SMARTFOLDER_UPDATE: &str = "smartfolder-update";
pub const OP_SMARTFOLDER_DELETE: &str = "smartfolder-delete";
pub const OP_TAG_RENAME: &str = "tag-rename";
pub const OP_TAG_MERGE: &str = "tag-merge";
pub const OP_TAG_DELETE: &str = "tag-delete";
pub const OP_TAG_SET: &str = "tag-set";
pub const OP_SAVEDFILTER_CREATE: &str = "savedfilter-create";
pub const OP_SAVEDFILTER_UPDATE: &str = "savedfilter-update";
pub const OP_SAVEDFILTER_DELETE: &str = "savedfilter-delete";
pub const OP_TAGGROUP_CREATE: &str = "taggroup-create";
pub const OP_TAGGROUP_UPDATE: &str = "taggroup-update";
pub const OP_TAGGROUP_DELETE: &str = "taggroup-delete";
pub const OP_MISSING_RELINK: &str = "missing-relink";

pub fn op_result(
    updated: usize,
    journal: Option<String>,
    touched: Vec<String>,
    notes: Vec<String>,
    ids: Vec<String>,
    result: Value,
) -> Value {
    json!({
        "updated": updated,
        "journal": journal,
        "touched": touched,
        "notes": notes,
        "ids": ids,
        "result": result,
    })
}

pub fn normalize_result(r: Value, result: Value) -> Value {
    let skipped = r.get("skipped").and_then(|v| v.as_u64()).unwrap_or(0);
    let mut notes: Vec<String> = r
        .get("notes")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect())
        .unwrap_or_default();
    if skipped > 0 {
        notes.push(format!("有 {skipped} 条条目未找到"));
    }
    let touched = r
        .get("touched")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect())
        .unwrap_or_default();
    let ids = r
        .get("ids")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect())
        .unwrap_or_default();
    op_result(
        r.get("updated").and_then(|v| v.as_u64()).unwrap_or(0) as usize,
        r.get("journal").and_then(|v| v.as_str()).map(str::to_string),
        touched,
        notes,
        ids,
        result,
    )
}

pub struct TxContext<'a> {
    pub lib: &'a Path,
    pub time: i64,
    pub notes: Vec<String>,
    pub result: Value,
    pub tags_obj: Value,
    pub tags_dirty: bool,
    pub touched_items: HashMap<String, Map<String, Value>>,
}

impl<'a> TxContext<'a> {
    pub fn set_item(&mut self, iid: &str, changes: Map<String, Value>) {
        let entry = self.touched_items.entry(iid.to_string()).or_default();
        for (k, v) in changes {
            entry.insert(k, v);
        }
    }

    pub fn strip_folders(&mut self, fids: &HashSet<String>, candidate_ids: Option<&[String]>) -> usize {
        if fids.is_empty() {
            return 0;
        }
        let ids: Vec<String> = if let Some(c) = candidate_ids {
            c.to_vec()
        } else {
            let Ok(l) = trove_core::Library::open(self.lib, None) else {
                return 0;
            };
            let mut idxs: HashSet<usize> = HashSet::new();
            for fid in fids {
                if let Some(s) = l.folder_items.get(fid) {
                    idxs.extend(s.iter().map(|&i| i as usize));
                }
            }
            let mut sorted: Vec<usize> = idxs.into_iter().collect();
            sorted.sort_unstable();
            sorted.into_iter().map(|i| l.records[i].id.clone()).collect()
        };
        let mut n = 0usize;
        for iid in ids {
            let folders: Vec<String> = if let Some(existing) = self.touched_items.get(&iid).and_then(|m| m.get("folders")) {
                existing
                    .as_array()
                    .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
                    .unwrap_or_default()
            } else {
                load_item_raw(self.lib, &iid)
                    .and_then(|v| v.get("folders")?.as_array().cloned())
                    .map(|a| a.into_iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
                    .unwrap_or_default()
            };
            if folders.iter().any(|f| fids.contains(f)) {
                let next: Vec<String> = folders.into_iter().filter(|f| !fids.contains(f)).collect();
                let mut ch = Map::new();
                ch.insert("folders".into(), json!(next));
                self.set_item(&iid, ch);
                n += 1;
            }
        }
        n
    }

    pub fn strip_folder(&mut self, fid: &str, candidate_ids: Option<&[String]>) -> usize {
        let mut set = HashSet::with_capacity(1);
        set.insert(fid.to_string());
        self.strip_folders(&set, candidate_ids)
    }
}

pub fn meta_apply<F>(
    lib: &Path,
    op: &str,
    mut fn_mut: F,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value>
where
    F: FnMut(&mut Value, &mut TxContext<'_>) -> WResult<()>,
{
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable(&lib, force)?;
    let _write_lock = acquire_write_lock(&lib)?;
    let meta_path = lib.join("metadata.json");
    if !meta_path.is_file() {
        return Err(WriteError::NotFound(format!("库根缺少 metadata.json：{}", meta_path.display())));
    }
    let mut meta = jload(&meta_path)?;
    let tags_path = lib.join("tags.json");
    let tags_obj = if tags_path.is_file() {
        jload(&tags_path).unwrap_or_else(|_| json!({"historyTags": [], "starredTags": []}))
    } else {
        json!({"historyTags": [], "starredTags": []})
    };

    let t = now_ms();
    let mut ctx = TxContext {
        lib: &lib,
        time: t,
        notes: Vec::new(),
        result: Value::Null,
        tags_obj,
        tags_dirty: false,
        touched_items: HashMap::new(),
    };
    fn_mut(&mut meta, &mut ctx)?;

    let jdir = journal_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| lib.parent().unwrap_or(&lib).join("m2-journal"));
    fs::create_dir_all(&jdir).map_err(|e| WriteError::Io(format!("mkdir journal: {e}")))?;
    let mut journal = Journal::new(jdir.join(format!("{}-{op}.json", ts_name())));
    journal.backup(&meta_path, &lib)?;

    let mut item_writes: Vec<(String, PathBuf, Value)> = Vec::new();
    for (iid, changes) in &ctx.touched_items {
        if !valid_id(iid) {
            ctx.notes.push(format!("条目不存在:{iid}"));
            continue;
        }
        let Some(raw) = load_item_raw(&lib, iid) else {
            ctx.notes.push(format!("条目不存在:{iid}"));
            continue;
        };
        let mp = lib.join("images").join(format!("{iid}.info")).join("metadata.json");
        journal.backup(&mp, &lib)?;
        item_writes.push((iid.clone(), mp, prepare_item_meta(&raw, changes, t)));
    }

    let mtime_path = lib.join("mtime.json");
    if !item_writes.is_empty() && mtime_path.is_file() {
        journal.backup(&mtime_path, &lib)?;
    }
    if ctx.tags_dirty {
        journal.backup(&tags_path, &lib)?;
    }
    let backup_rel = if emulate_backup {
        reserve_emulate_backup(&lib, &mut journal)?
    } else {
        None
    };

    let mut planned: Vec<String> = item_writes
        .iter()
        .filter_map(|(_, mp, _)| rel_in_root(mp, &lib).ok())
        .collect();
    planned.push("metadata.json".into());
    if ctx.tags_dirty {
        planned.push("tags.json".into());
    }
    if !item_writes.is_empty() && mtime_path.is_file() {
        planned.push("mtime.json".into());
    }
    if let Some(ref br) = backup_rel {
        planned.push(br.clone());
    }
    journal.save_with_state(&lib, op, &planned, "pending")?;

    let mut touched = Vec::new();
    let mut changed_ids = Vec::new();
    for (iid, mp, obj) in item_writes {
        atomic_write_json(&obj, &mp)?;
        touched.push(rel_in_root(&mp, &lib)?);
        changed_ids.push(iid);
    }

    if let Some(obj) = meta.as_object_mut() {
        obj.insert("modificationTime".into(), json!(t));
    }
    atomic_write_json(&meta, &meta_path)?;
    touched.push("metadata.json".into());

    if ctx.tags_dirty {
        atomic_write_json(&ctx.tags_obj, &tags_path)?;
        touched.push("tags.json".into());
    }
    update_mtime_index(&lib, &changed_ids, t, &mut touched)?;
    if let Some(ref br) = backup_rel {
        write_emulate_backup(&lib, br, &mut touched)?;
    }
    let jp = journal.save(&lib, op, &touched)?;

    Ok(op_result(
        changed_ids.len(),
        Some(jp.to_string_lossy().into_owned()),
        touched,
        ctx.notes,
        changed_ids,
        ctx.result,
    ))
}
