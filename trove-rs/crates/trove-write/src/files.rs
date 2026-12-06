//! File-level library operations: `rename_item`, `rename_batch`, `import_files`,
//! `import_tree`, `list_trash`, `trash_empty`, `trash_purge`, `merge_plan`, `merge_duplicates`.

use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use trove_core::asset::{clean_name, mtime_path, new_item_meta, probe_asset_for_import};
use trove_core::library::{load_item_raw, resolve_child, valid_id};
use trove_core::platform::{
    is_junk_name, path_is_inside, same_path, stable_library_key, stable_library_key_in,
    state_dir_default,
};
use trove_core::Library;

use crate::atomic::{atomic_write_json, jload, new_id, now_ms, ts_name, WResult, WriteError};
use crate::folder::ensure_folder_paths_in_meta;
use crate::journal::{
    acquire_write_lock, apply as apply_items, build_changes, ensure_writable, rel_in_root, Journal,
};

/// Fast APFS CoW zero-copy via `clonefile(2)` on macOS, transparently falling back to
/// `fs::copy` (or recursive directory copy for macOS bundle packages) across volumes / non-APFS.
pub fn copy_entry_fast(src: &Path, dst: &Path) -> WResult<()> {
    if matches!(trove_store::try_clonefile_macos(src, dst), Ok(true)) {
        return Ok(());
    }
    if src.is_dir() {
        crate::journal::copy_dir_all(src, dst)
    } else {
        fs::copy(src, dst)
            .map(|_| ())
            .map_err(|e| WriteError::Io(format!("copy src: {e}")))
    }
}

pub fn copy_file_fast(src: &Path, dst: &Path) -> WResult<()> {
    copy_entry_fast(src, dst)
}

/// Canonical out-of-library quarantine directory: `STATE_DIR/m2-journal/trash/<lib_key>/`.
/// Never creates `<libname>.trash/` next to the `.library` bundle.
pub fn quarantine_root_in(state_dir: &Path, lib: &Path) -> PathBuf {
    let key = stable_library_key_in(state_dir, lib);
    state_dir.join("m2-journal").join("trash").join(key)
}

pub fn quarantine_root(lib: &Path) -> PathBuf {
    let sdir = state_dir_default(None);
    quarantine_root_in(&sdir, lib)
}

/// Historical sibling quarantine directory (`<parent>/<libname>.trash`), kept read-only for
/// backward-compatible inspection and undo restoration of pre-P0-1 quarantine batches.
pub fn legacy_quarantine_root(lib: &Path) -> PathBuf {
    let fname = lib.file_name().and_then(|s| s.to_str()).unwrap_or("library");
    lib.parent().unwrap_or(lib).join(format!("{fname}.trash"))
}

/// All quarantine roots for `lib` (canonical `STATE_DIR/m2-journal/trash/<lib_key>/` first,
/// followed by legacy sibling `<libname>.trash/` when distinct).
pub fn quarantine_roots(lib: &Path) -> Vec<PathBuf> {
    let primary = quarantine_root(lib);
    let legacy = legacy_quarantine_root(lib);
    if same_path(&primary, &legacy) {
        vec![primary]
    } else {
        vec![primary, legacy]
    }
}

/// List quarantine batches across both the canonical `STATE_DIR/m2-journal/trash/<lib_key>/`
/// and legacy `<libname>.trash/` directories for backward-compatible reads.
pub fn list_quarantine_batches(lib: &Path) -> Vec<Value> {
    let mut batches = Vec::new();
    for (idx, root) in quarantine_roots(lib).into_iter().enumerate() {
        let is_legacy = idx > 0;
        let Ok(rd) = fs::read_dir(&root) else {
            continue;
        };
        for entry in rd.flatten() {
            let dir = entry.path();
            if !dir.is_dir() {
                continue;
            }
            let stamp = entry.file_name().to_string_lossy().into_owned();
            let mp = dir.join("manifest.json");
            let mut row = if mp.is_file() {
                jload(&mp).unwrap_or_else(|_| json!({}))
            } else {
                json!({})
            };
            if let Some(obj) = row.as_object_mut() {
                obj.entry("time".to_string()).or_insert_with(|| json!(stamp));
                obj.insert("dir".into(), json!(dir.to_string_lossy().into_owned()));
                obj.insert("legacy".into(), json!(is_legacy));
            }
            batches.push((stamp, row));
        }
    }
    batches.sort_by(|a, b| b.0.cmp(&a.0));
    batches.into_iter().map(|(_, v)| v).collect()
}

pub fn load_mtime_map(lib: &Path) -> Map<String, Value> {
    let mp = mtime_path(lib);
    if !mp.is_file() {
        return Map::new();
    }
    match jload(&mp) {
        Ok(Value::Object(o)) => o,
        _ => Map::new(),
    }
}

fn load_mtime(lib: &Path) -> Map<String, Value> {
    load_mtime_map(lib)
}

pub fn plan_rename(lib: &Path, iid: &str, new_name: &str) -> WResult<(Value, String, String, PathBuf, PathBuf, String)> {
    let nn = clean_name(new_name).map_err(WriteError::BadRequest)?;
    if !valid_id(iid) {
        return Err(WriteError::BadRequest(format!("条目不存在：{iid}")));
    }
    let dir = lib.join("images").join(format!("{iid}.info"));
    let Some(raw) = load_item_raw(lib, iid) else {
        return Err(WriteError::BadRequest(format!("条目不存在：{iid}")));
    };
    let old = raw.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let ext = raw.get("ext").and_then(|v| v.as_str()).unwrap_or("").to_lowercase();
    if nn == old {
        return Err(WriteError::BadRequest("新旧名字相同，不需要改名".into()));
    }
    let old_orig = if ext.is_empty() {
        None
    } else {
        resolve_child(&dir, &format!("{old}.{ext}"), None)
    };
    let Some(old_file) = old_orig else {
        return Err(WriteError::BadRequest(format!("条目在库里没有原文件（只有元数据时不能改名）：{iid}")));
    };
    let disk_ext = old_file
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| format!(".{s}"))
        .unwrap_or_default();
    let new_file = dir.join(format!("{nn}{disk_ext}"));
    if new_file.exists() && !same_path(&new_file, &old_file) {
        return Err(WriteError::BadRequest(format!("目标文件名已存在：{}", new_file.display())));
    }
    Ok((raw, old, nn, old_file, new_file, ext))
}

pub(crate) fn rename_file_atomic(src: &Path, dst: &Path) -> WResult<()> {
    if src == dst {
        return Ok(());
    }
    let may_be_same_ci = match (src.parent(), dst.parent(), src.file_name(), dst.file_name()) {
        (Some(sp), Some(dp), Some(sn), Some(dn)) if sp == dp => {
            sn.to_string_lossy().to_lowercase() == dn.to_string_lossy().to_lowercase()
        }
        _ => true,
    };
    if may_be_same_ci && src.exists() && same_path(src, dst) {
        let sname = src.file_name().and_then(|s| s.to_str()).unwrap_or("tmp");
        let tmp = src.with_file_name(format!(".rename-{}-{sname}", std::process::id()));
        fs::rename(src, &tmp).map_err(|e| WriteError::Io(format!("rename tmp: {e}")))?;
        fs::rename(&tmp, dst).map_err(|e| WriteError::Io(format!("rename dst: {e}")))?;
        return Ok(());
    }
    fs::rename(src, dst).map_err(|e| WriteError::Io(format!("rename: {e}")))?;
    Ok(())
}

pub fn rename_item(
    lib: &Path,
    iid: &str,
    new_name: &str,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::rename_item_managed(lib, None, iid, new_name, force);
    }
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable(&lib, force)?;
    let _write_lock = acquire_write_lock(&lib)?;
    let (mut raw, old, nn, old_file, new_file, _ext) = plan_rename(&lib, iid, new_name)?;
    let dir = lib.join("images").join(format!("{iid}.info"));
    let mp = dir.join("metadata.json");
    let t = now_ms();
    let jdir = journal_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| lib.parent().unwrap_or(&lib).join("m2-journal"));
    fs::create_dir_all(&jdir).map_err(|e| WriteError::Io(format!("mkdir journal: {e}")))?;
    let mut journal = Journal::new(jdir.join(format!("{}-rename.json", ts_name())));
    journal.backup(&mp, &lib)?;
    journal.backup(&mtime_path(&lib), &lib)?;
    if emulate_backup && lib.join("metadata.json").is_file() {
        journal.backup_with_restorable(&lib.join("metadata.json"), &lib, false)?;
    }

    let old_thumb = resolve_child(&dir, &format!("{old}_thumbnail.png"), None);
    let new_thumb = dir.join(format!("{nn}_thumbnail.png"));
    let mut planned = vec![
        rel_in_root(&new_file, &lib).unwrap_or_else(|_| format!("images/{iid}.info/{}", new_file.file_name().unwrap().to_string_lossy())),
        rel_in_root(&mp, &lib)?,
        "mtime.json".into(),
    ];
    if old_thumb.is_some() {
        planned.push(format!("images/{iid}.info/{nn}_thumbnail.png"));
    }
    journal.rename(&old_file, &new_file, &lib)?;
    if let Some(ref ot) = old_thumb {
        journal.rename(ot, &new_thumb, &lib)?;
    }
    journal.save_with_state(&lib, "rename", &planned, "pending")?;

    rename_file_atomic(&old_file, &new_file)?;
    if let Some(ref ot) = old_thumb {
        rename_file_atomic(ot, &new_thumb)?;
    }
    if let Some(obj) = raw.as_object_mut() {
        obj.insert("name".into(), json!(nn));
        obj.insert("modificationTime".into(), json!(t));
        obj.insert("lastModified".into(), json!(t));
    }
    atomic_write_json(&raw, &mp)?;
    let mut mtime = load_mtime(&lib);
    mtime.insert(iid.to_string(), json!(t));
    mtime.insert("all".into(), json!(t));
    atomic_write_json(&Value::Object(mtime), &mtime_path(&lib))?;
    let jp = journal.save(&lib, "rename", &planned)?;

    Ok(json!({
        "id": iid,
        "old": old,
        "new": nn,
        "journal": jp.to_string_lossy().into_owned(),
        "touched": planned,
    }))
}

pub fn rename_batch(
    lib: &Path,
    pairs: &[(String, String)],
    journal_dir: Option<&Path>,
    force: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::rename_batch_managed(lib, None, pairs, force);
    }
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable(&lib, force)?;
    let _write_lock = acquire_write_lock(&lib)?;
    if pairs.is_empty() {
        return Ok(json!({"renamed": 0, "failed": [], "touched": [], "items": [], "journal": Value::Null}));
    }
    let jdir = journal_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| lib.parent().unwrap_or(&lib).join("m2-journal"));
    fs::create_dir_all(&jdir).map_err(|e| WriteError::Io(format!("mkdir journal: {e}")))?;
    let t = now_ms();
    let mut journal = Journal::new(jdir.join(format!("{}-rename-batch.json", ts_name())));
    journal.backup(&mtime_path(&lib), &lib)?;

    let mut prepared = Vec::with_capacity(pairs.len());
    let mut failed = Vec::new();
    let mut seen_iids = HashSet::with_capacity(pairs.len());
    for (iid, nn_raw) in pairs {
        if !seen_iids.insert(iid.clone()) {
            failed.push(json!({"id": iid, "reason": "重复的条目 id"}));
            continue;
        }
        let nn = match clean_name(nn_raw) {
            Ok(v) => v,
            Err(e) => {
                failed.push(json!({"id": iid, "reason": e}));
                continue;
            }
        };
        if !valid_id(iid) {
            failed.push(json!({"id": iid, "reason": format!("条目不存在：{iid}")}));
            continue;
        }
        let dir = lib.join("images").join(format!("{iid}.info"));
        let mp = dir.join("metadata.json");
        let Ok(raw_bytes) = fs::read(&mp) else {
            failed.push(json!({"id": iid, "reason": format!("条目不存在：{iid}")}));
            continue;
        };
        let Ok(raw) = serde_json::from_slice::<Value>(&raw_bytes) else {
            failed.push(json!({"id": iid, "reason": format!("条目不存在：{iid}")}));
            continue;
        };
        let old = raw.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
        let ext = raw.get("ext").and_then(|v| v.as_str()).unwrap_or("").to_lowercase();
        if nn == old {
            failed.push(json!({"id": iid, "reason": "新旧名字相同，不需要改名"}));
            continue;
        }
        let old_orig = if ext.is_empty() {
            None
        } else {
            resolve_child(&dir, &format!("{old}.{ext}"), None)
        };
        let Some(old_file) = old_orig else {
            failed.push(json!({"id": iid, "reason": format!("条目在库里没有原文件（只有元数据时不能改名）：{iid}")}));
            continue;
        };
        let disk_ext = old_file
            .extension()
            .and_then(|s| s.to_str())
            .map(|s| format!(".{s}"))
            .unwrap_or_default();
        let new_file = dir.join(format!("{nn}{disk_ext}"));
        if new_file.exists() && !same_path(&new_file, &old_file) {
            failed.push(json!({"id": iid, "reason": format!("目标文件名已存在：{}", new_file.display())}));
            continue;
        }
        let dir_rel = rel_in_root(&dir, &lib)?;
        let old_fname = old_file.file_name().unwrap().to_string_lossy().into_owned();
        let new_fname = new_file.file_name().unwrap().to_string_lossy().into_owned();
        let old_thumb = resolve_child(&dir, &format!("{old}_thumbnail.png"), None);
        let new_thumb = dir.join(format!("{nn}_thumbnail.png"));
        journal.backup_bytes_rel(format!("{dir_rel}/metadata.json"), &raw_bytes, true);
        journal.rename_rel(format!("{dir_rel}/{old_fname}"), format!("{dir_rel}/{new_fname}"));
        if let Some(ref ot) = old_thumb {
            let ot_name = ot.file_name().unwrap().to_string_lossy().into_owned();
            journal.rename_rel(format!("{dir_rel}/{ot_name}"), format!("{dir_rel}/{nn}_thumbnail.png"));
        }
        prepared.push((iid.clone(), raw, old, nn, old_file, new_file, old_thumb, new_thumb, mp));
    }

    if prepared.is_empty() {
        return Ok(json!({"renamed": 0, "failed": failed, "touched": [], "items": [], "journal": Value::Null}));
    }

    let mut planned = vec!["mtime.json".to_string()];
    for (iid, _, _, nn, _, new_file, old_thumb, _, _) in &prepared {
        let nf_name = new_file.file_name().unwrap().to_string_lossy();
        planned.push(format!("images/{iid}.info/{nf_name}"));
        if old_thumb.is_some() {
            planned.push(format!("images/{iid}.info/{nn}_thumbnail.png"));
        }
        planned.push(format!("images/{iid}.info/metadata.json"));
    }
    journal.save_with_state(&lib, "rename-batch", &planned, "pending")?;

    let mut mtime = load_mtime(&lib);
    let mut touched = Vec::with_capacity(prepared.len() * 3);
    let mut items_out = Vec::with_capacity(prepared.len());
    let mut tasks: Vec<(PathBuf, PathBuf, Option<(PathBuf, PathBuf)>, Value, PathBuf)> =
        Vec::with_capacity(prepared.len());

    for (iid, mut raw, old, nn, old_file, new_file, old_thumb, new_thumb, mp) in prepared {
        if let Some(obj) = raw.as_object_mut() {
            obj.insert("name".into(), json!(nn));
            obj.insert("modificationTime".into(), json!(t));
            obj.insert("lastModified".into(), json!(t));
        }
        mtime.insert(iid.clone(), json!(t));
        touched.push(format!("images/{iid}.info/{}", new_file.file_name().unwrap().to_string_lossy()));
        if old_thumb.is_some() {
            touched.push(format!("images/{iid}.info/{nn}_thumbnail.png"));
        }
        touched.push(format!("images/{iid}.info/metadata.json"));
        items_out.push(json!({"id": iid, "old": old, "new": nn}));
        let thumb_pair = old_thumb.map(|ot| (ot, new_thumb));
        tasks.push((old_file, new_file, thumb_pair, raw, mp));
    }

    // Each `.info/` directory is disjoint (enforced by `seen_iids`): execute renames + atomic
    // metadata writes concurrently on small batches to overlap APFS `fsync` latency.
    let run_one = |(old_file, new_file, thumb_pair, raw, mp): &(PathBuf, PathBuf, Option<(PathBuf, PathBuf)>, Value, PathBuf)| -> WResult<()> {
        rename_file_atomic(old_file, new_file)?;
        if let Some((ref ot, ref nt)) = thumb_pair {
            rename_file_atomic(ot, nt)?;
        }
        atomic_write_json(raw, mp)
    };
    if tasks.len() >= 8 {
        let workers = 4usize.min(tasks.len());
        let chunk_sz = tasks.len().div_ceil(workers);
        std::thread::scope(|s| -> WResult<()> {
            let mut handles = Vec::with_capacity(workers);
            for chunk in tasks.chunks(chunk_sz) {
                handles.push(s.spawn(move || -> WResult<()> {
                    for task in chunk {
                        run_one(task)?;
                    }
                    Ok(())
                }));
            }
            for h in handles {
                h.join().map_err(|_| WriteError::Io("rename worker panicked".into()))??;
            }
            Ok(())
        })?;
    } else {
        for task in &tasks {
            run_one(task)?;
        }
    }
    mtime.insert("all".into(), json!(t));
    atomic_write_json(&Value::Object(mtime), &mtime_path(&lib))?;
    touched.push("mtime.json".into());
    let jp = journal.save(&lib, "rename-batch", &touched)?;

    Ok(json!({
        "renamed": items_out.len(),
        "failed": failed,
        "touched": touched,
        "items": items_out,
        "journal": jp.to_string_lossy().into_owned(),
    }))
}

pub fn list_trash(lib: &Path) -> Vec<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::list_trash_managed(lib, None);
    }
    let Ok(l) = Library::open(lib, None) else {
        return Vec::new();
    };
    let mut rows = Vec::new();
    let mut deleted_idxs: Vec<usize> = l.deleted_set_idx.iter().copied().collect();
    deleted_idxs.sort_unstable();
    for idx in deleted_idxs {
        let m = &l.records[idx];
        let mut del_time = 0i64;
        if let Some(raw) = load_item_raw(&l.path, &m.id) {
            del_time = raw.get("deletedTime").and_then(|v| v.as_i64()).unwrap_or(0);
        }
        rows.push(json!({
            "id": m.id,
            "name": m.name,
            "ext": m.ext,
            "size": m.size.unwrap_or(0),
            "deletedTime": del_time,
            "dir": m.dir.to_string_lossy().into_owned(),
        }));
    }
    rows
}

pub fn trash_empty(
    lib: &Path,
    ids: Option<&[String]>,
    journal_dir: Option<&Path>,
    force: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::trash_empty_managed_with_jdir(lib, None, ids, journal_dir, force);
    }
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable(&lib, force)?;
    let _write_lock = acquire_write_lock(&lib)?;
    let want_set: Option<HashSet<String>> = ids.map(|a| a.iter().cloned().collect());
    let rows = list_trash(&lib);
    let targets: Vec<Value> = rows
        .into_iter()
        .filter(|r| {
            let id = r.get("id").and_then(|v| v.as_str()).unwrap_or("");
            want_set.as_ref().is_none_or(|s| s.contains(id))
        })
        .collect();
    if targets.is_empty() {
        return Ok(json!({
            "removed": 0,
            "ids": [],
            "quarantine": Value::Null,
            "journal": Value::Null,
            "manifest": Value::Null,
            "notes": ["回收站里没有匹配的条目"],
        }));
    }

    let jdir = journal_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| lib.parent().unwrap_or(&lib).join("m2-journal"));
    fs::create_dir_all(&jdir).map_err(|e| WriteError::Io(format!("mkdir journal: {e}")))?;
    let stamp = ts_name();
    let qdir = quarantine_root(&lib).join(&stamp);
    fs::create_dir_all(&qdir).map_err(|e| WriteError::Io(format!("mkdir quarantine: {e}")))?;

    let mut journal = Journal::new(jdir.join(format!("{stamp}-trash-empty.json")));
    journal.backup(&mtime_path(&lib), &lib)?;
    let mut planned = Vec::new();
    for r in &targets {
        let iid = r["id"].as_str().unwrap();
        let src = lib.join("images").join(format!("{iid}.info"));
        let dst = qdir.join(format!("{iid}.info"));
        if src.exists() {
            journal.move_out(&src, &dst, &lib)?;
            planned.push(format!("images/{iid}.info"));
        }
    }
    planned.push("mtime.json".into());
    journal.save_with_state(&lib, "trash-empty", &planned, "pending")?;

    let mut mtime = load_mtime(&lib);
    let mut moved_ids = Vec::new();
    for r in &targets {
        let iid = r["id"].as_str().unwrap();
        let src = lib.join("images").join(format!("{iid}.info"));
        let dst = qdir.join(format!("{iid}.info"));
        if !src.exists() {
            continue;
        }
        let partial = qdir.join(format!(".{iid}.info.partial"));
        if fs::rename(&src, &partial).is_ok() {
            fs::rename(&partial, &dst)
                .map_err(|e| WriteError::Io(format!("rename quarantine: {e}")))?;
        } else {
            if let Err(e) = crate::journal::copy_dir_all(&src, &partial) {
                let _ = fs::remove_dir_all(&partial);
                return Err(e);
            }
            fs::rename(&partial, &dst).map_err(|e| WriteError::Io(format!("rename quarantine: {e}")))?;
            fs::remove_dir_all(&src).map_err(|e| WriteError::Io(format!("rmtree trashed: {e}")))?;
        }
        mtime.remove(iid);
        moved_ids.push(iid.to_string());
    }
    let t = now_ms();
    mtime.insert("all".into(), json!(t));
    atomic_write_json(&Value::Object(mtime), &mtime_path(&lib))?;

    let manifest_path = qdir.join("manifest.json");
    atomic_write_json(
        &json!({
            "time": stamp,
            "library": lib.to_string_lossy().into_owned(),
            "library_key": stable_library_key(&lib),
            "count": moved_ids.len(),
            "ids": moved_ids,
        }),
        &manifest_path,
    )?;
    let jp = journal.save(&lib, "trash-empty", &planned)?;

    Ok(json!({
        "removed": moved_ids.len(),
        "ids": moved_ids,
        "quarantine": qdir.to_string_lossy().into_owned(),
        "journal": jp.to_string_lossy().into_owned(),
        "manifest": manifest_path.to_string_lossy().into_owned(),
        "notes": [],
    }))
}

pub fn trash_purge(
    lib: &Path,
    days: i64,
    journal_dir: Option<&Path>,
    force: bool,
) -> WResult<Value> {
    if days < 1 {
        return Err(WriteError::BadRequest("days 必须 >= 1".into()));
    }
    let cutoff = now_ms() - days * 86_400_000;
    let rows = list_trash(lib);
    let mut target_ids = Vec::new();
    for r in &rows {
        let dt = r.get("deletedTime").and_then(|v| v.as_i64()).unwrap_or(0);
        if dt > 0 && dt <= cutoff {
            if let Some(id) = r.get("id").and_then(|v| v.as_str()) {
                target_ids.push(id.to_string());
            }
        }
    }
    if target_ids.is_empty() {
        return Ok(json!({
            "removed": 0,
            "ids": [],
            "quarantine": Value::Null,
            "journal": Value::Null,
            "manifest": Value::Null,
            "notes": [format!("没有超过 {days} 天的回收站条目")],
        }));
    }
    trash_empty(lib, Some(&target_ids), journal_dir, force)
}

#[allow(clippy::too_many_arguments)]
pub fn import_files_with_lib(
    lib: &Path,
    loaded_lib: Option<&Library>,
    paths: &[String],
    folder_id: Option<&str>,
    tags: Option<&[String]>,
    journal_dir: Option<&Path>,
    force: bool,
    move_src: bool,
    emulate_backup: bool,
    overrides: Option<&HashMap<String, Value>>,
) -> WResult<Value> {
    if crate::store_ops::is_store_backed(lib, loaded_lib) {
        return crate::store_ops::import_files_managed(
            lib, loaded_lib, paths, folder_id, tags, force, move_src, overrides,
        );
    }
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable(&lib, force)?;
    let _write_lock = acquire_write_lock(&lib)?;
    let owned_lib;
    let l: &Library = if let Some(existing) = loaded_lib {
        existing
    } else {
        owned_lib = Library::open(&lib, None).map_err(WriteError::Io)?;
        &owned_lib
    };
    if let Some(fid) = folder_id.filter(|s| !s.is_empty()) {
        if !l.folder_nodes.contains_key(fid) {
            return Err(WriteError::BadRequest(format!("文件夹不存在：{fid}")));
        }
    }
    let mut used: HashSet<String> = l.id_to_idx.keys().cloned().collect();
    import_files_inner(
        &lib,
        paths,
        folder_id,
        tags,
        journal_dir,
        move_src,
        emulate_backup,
        overrides,
        &mut used,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn import_files(
    lib: &Path,
    paths: &[String],
    folder_id: Option<&str>,
    tags: Option<&[String]>,
    journal_dir: Option<&Path>,
    force: bool,
    move_src: bool,
    emulate_backup: bool,
    overrides: Option<&HashMap<String, Value>>,
) -> WResult<Value> {
    import_files_with_lib(lib, None, paths, folder_id, tags, journal_dir, force, move_src, emulate_backup, overrides)
}

#[allow(clippy::too_many_arguments)]
fn import_files_inner(
    lib: &Path,
    paths: &[String],
    folder_id: Option<&str>,
    tags: Option<&[String]>,
    journal_dir: Option<&Path>,
    move_src: bool,
    emulate_backup: bool,
    overrides: Option<&HashMap<String, Value>>,
    used: &mut HashSet<String>,
) -> WResult<Value> {
    let clean_tags: Vec<String> = tags
        .unwrap_or(&[])
        .iter()
        .map(|t| t.trim().to_string())
        .filter(|t| !t.is_empty())
        .collect();
    let folders_vec: Vec<String> = folder_id
        .filter(|s| !s.is_empty())
        .map(|s| vec![s.to_string()])
        .unwrap_or_default();

    let jdir = journal_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| lib.parent().unwrap_or(lib).join("m2-journal"));
    fs::create_dir_all(&jdir).map_err(|e| WriteError::Io(format!("mkdir journal: {e}")))?;
    let t = now_ms();
    let mut journal = Journal::new(jdir.join(format!("{}-import.json", ts_name())));
    journal.backup(&mtime_path(lib), lib)?;
    if emulate_backup && lib.join("metadata.json").is_file() {
        journal.backup_with_restorable(&lib.join("metadata.json"), lib, false)?;
    }

    let mut mtime = load_mtime(lib);
    let mut imported = Vec::new();
    let mut skipped = Vec::new();
    let mut notes = Vec::new();
    let mut pending_move_removals: Vec<PathBuf> = Vec::new();

    for raw_src in paths {
        let src = PathBuf::from(raw_src);
        if !src.is_file() {
            skipped.push(json!({"path": raw_src, "reason": "文件不存在或不是文件"}));
            continue;
        }
        let iid = new_id(used);
        used.insert(iid.clone());
        let dir = lib.join("images").join(format!("{iid}.info"));
        if dir.exists() {
            skipped.push(json!({"path": raw_src, "reason": "目标目录已存在"}));
            continue;
        }
        let ext = src
            .extension()
            .and_then(|s| s.to_str())
            .map(str::to_lowercase)
            .unwrap_or_default();
        let raw_fname = src
            .file_name()
            .map(|s| s.to_string_lossy().into_owned())
            .unwrap_or_else(|| iid.clone());
        // Protect Eagle's `metadata.json` from being overwritten when importing a file literally named `metadata.json`.
        let (name, stored_fname) = if raw_fname.eq_ignore_ascii_case("metadata.json") {
            ("metadata_import".to_string(), "metadata_import.json".to_string())
        } else {
            let n = src
                .file_stem()
                .and_then(|s| s.to_str())
                .unwrap_or(&iid)
                .to_string();
            (n, raw_fname)
        };
        let snap = journal.snapshot();
        let step_res: WResult<bool> = (|| {
            journal.mkdir(&dir, lib)?;
            fs::create_dir_all(&dir).map_err(|e| WriteError::Io(format!("mkdir item: {e}")))?;
            let dst = dir.join(&stored_fname);
            copy_file_fast(&src, &dst)?;
            if move_src {
                journal.adopt(&dst, &src, lib)?;
            }
            let size = fs::metadata(&dst).map(|m| m.len()).unwrap_or(0);
            let (dims, palettes, video) = probe_asset_for_import(&dst, &ext);
            let mut obj = new_item_meta(
                &iid,
                &name,
                &ext,
                size,
                dims,
                palettes,
                &clean_tags,
                &folders_vec,
                t,
                video.as_ref(),
            );
            if let Some(ov) = overrides.and_then(|m| m.get(raw_src)).and_then(|v| v.as_object()) {
                if let Some(dst_obj) = obj.as_object_mut() {
                    for (k, v) in ov {
                        dst_obj.insert(k.clone(), v.clone());
                    }
                }
            }
            journal.backup(&dir.join("metadata.json"), lib)?;
            atomic_write_json(&obj, &dir.join("metadata.json"))?;
            Ok(true)
        })();
        match step_res {
            Ok(_) => {
                mtime.insert(iid.clone(), json!(t));
                imported.push(iid.clone());
                if move_src && !path_is_inside(&src, lib) {
                    pending_move_removals.push(src.clone());
                    notes.push(format!(
                        "{} 已移入（原文件从原位置移走）",
                        src.file_name().unwrap_or_default().to_string_lossy()
                    ));
                }
            }
            Err(e) => {
                let _ = fs::remove_dir_all(&dir);
                journal.restore_snapshot(snap);
                skipped.push(json!({"path": raw_src, "reason": e.to_string()}));
            }
        }
    }

    let touched: Vec<String> = imported.iter().map(|i| format!("images/{i}.info")).collect();
    // Write `pending` journal BEFORE removing external `move_src` originals or updating `mtime.json`.
    if !imported.is_empty() {
        journal.save_with_state(lib, "import", &touched, "pending")?;
        for src in pending_move_removals {
            if let Err(e) = fs::remove_file(&src) {
                notes.push(format!("移除源文件失败（已保留副本）：{} ({e})", src.display()));
            }
        }
        mtime.insert("all".into(), json!(t));
        atomic_write_json(&Value::Object(mtime), &mtime_path(lib))?;
    }
    let jp = journal.save(lib, "import", &touched)?;

    Ok(json!({
        "imported": imported.len(),
        "ids": imported,
        "skipped": skipped,
        "journal": jp.to_string_lossy().into_owned(),
        "folder": folder_id,
        "notes": notes,
    }))
}

#[allow(clippy::too_many_arguments)]
pub fn import_tree_with_lib(
    lib: &Path,
    loaded_lib: Option<&Library>,
    root: &Path,
    folder_id: Option<&str>,
    tags: Option<&[String]>,
    journal_dir: Option<&Path>,
    force: bool,
    move_src: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_store_backed(lib, loaded_lib) {
        return crate::store_ops::import_tree_managed(
            lib, loaded_lib, root, folder_id, tags, force, move_src,
        );
    }
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable(&lib, force)?;
    let _write_lock = acquire_write_lock(&lib)?;
    if !root.is_dir() {
        return Err(WriteError::BadRequest(format!("不是目录：{}", root.display())));
    }
    if path_is_inside(root, &lib) || path_is_inside(&lib, root) {
        return Err(WriteError::BadRequest(format!(
            "不能导入当前库自身或其祖先/子目录：{}",
            root.display()
        )));
    }
    let owned_lib;
    let l: &Library = if let Some(existing) = loaded_lib {
        existing
    } else {
        owned_lib = Library::open(&lib, None).map_err(WriteError::Io)?;
        &owned_lib
    };
    if let Some(fid) = folder_id.filter(|s| !s.is_empty()) {
        if !l.folder_nodes.contains_key(fid) {
            return Err(WriteError::BadRequest(format!("文件夹不存在：{fid}")));
        }
    }

    let mut buckets: BTreeMap<Vec<String>, Vec<String>> = BTreeMap::new();
    fn walk_src(
        base: &Path,
        lib: &Path,
        rel: Vec<String>,
        out: &mut BTreeMap<Vec<String>, Vec<String>>,
    ) {
        let mut dirs = Vec::new();
        let mut files = Vec::new();
        if let Ok(rd) = fs::read_dir(base) {
            for e in rd.flatten() {
                let nm = e.file_name().to_string_lossy().into_owned();
                if is_junk_name(&nm) {
                    continue;
                }
                let p = e.path();
                if path_is_inside(&p, lib) {
                    continue;
                }
                let Ok(ft) = e.file_type() else {
                    continue;
                };
                if ft.is_dir() {
                    dirs.push((nm, p));
                } else if ft.is_file() || (ft.is_symlink() && p.is_file()) {
                    files.push(p.to_string_lossy().into_owned());
                }
            }
        }
        dirs.sort_by(|a, b| a.0.cmp(&b.0));
        files.sort();
        out.insert(rel.clone(), files);
        for (nm, p) in dirs {
            let mut next = rel.clone();
            next.push(nm);
            walk_src(&p, lib, next, out);
        }
    }
    walk_src(root, &lib, Vec::new(), &mut buckets);

    let mut rels: Vec<Vec<String>> = buckets.keys().cloned().collect();
    rels.sort_by(|a, b| a.len().cmp(&b.len()).then_with(|| a.cmp(b)));

    let root_name = root
        .file_name()
        .and_then(|s| s.to_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("import")
        .to_string();
    let prefixed_rels: Vec<Vec<String>> = rels
        .iter()
        .map(|rel| {
            let mut v = Vec::with_capacity(rel.len() + 1);
            v.push(root_name.clone());
            v.extend(rel.iter().cloned());
            v
        })
        .collect();

    let meta_path = lib.join("metadata.json");
    if !meta_path.is_file() {
        return Err(WriteError::NotFound(format!(
            "库根缺少 metadata.json：{}",
            meta_path.display()
        )));
    }
    let mut meta = jload(&meta_path)?;
    let t = now_ms();
    let (made_prefixed, created, any_folder_created) =
        ensure_folder_paths_in_meta(&mut meta, folder_id, &prefixed_rels, t)?;

    let clean_tags: Vec<String> = tags
        .unwrap_or(&[])
        .iter()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();

    let jdir = journal_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| lib.parent().unwrap_or(&lib).join("m2-journal"));
    fs::create_dir_all(&jdir).map_err(|e| WriteError::Io(format!("mkdir journal: {e}")))?;

    let mut journal = Journal::new(jdir.join(format!("{}-import-tree.json", ts_name())));
    journal.backup(&mtime_path(&lib), &lib)?;
    if any_folder_created {
        journal.backup(&meta_path, &lib)?;
    } else if emulate_backup && meta_path.is_file() {
        journal.backup_with_restorable(&meta_path, &lib, false)?;
    }

    let mut used: HashSet<String> = l.id_to_idx.keys().cloned().collect();
    let mut mtime = load_mtime(&lib);
    let mut imported = Vec::new();
    let mut skipped = Vec::new();
    let mut notes = Vec::new();
    let mut pending_move_removals: Vec<PathBuf> = Vec::new();

    for (rel, pref) in rels.iter().zip(prefixed_rels.iter()) {
        let Some(files) = buckets.get(rel).filter(|f| !f.is_empty()) else {
            continue;
        };
        let folders_vec: Vec<String> = made_prefixed
            .get(pref)
            .cloned()
            .into_iter()
            .collect();
        for raw_src in files {
            let src = PathBuf::from(raw_src);
            if !src.is_file() {
                skipped.push(json!({"path": raw_src, "reason": "文件不存在或不是文件"}));
                continue;
            }
            let iid = new_id(&used);
            used.insert(iid.clone());
            let dir = lib.join("images").join(format!("{iid}.info"));
            if dir.exists() {
                skipped.push(json!({"path": raw_src, "reason": "目标目录已存在"}));
                continue;
            }
            let ext = src
                .extension()
                .and_then(|s| s.to_str())
                .map(str::to_lowercase)
                .unwrap_or_default();
            let raw_fname = src
                .file_name()
                .map(|s| s.to_string_lossy().into_owned())
                .unwrap_or_else(|| iid.clone());
            let (name, stored_fname) = if raw_fname.eq_ignore_ascii_case("metadata.json") {
                ("metadata_import".to_string(), "metadata_import.json".to_string())
            } else {
                let n = src
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .unwrap_or(&iid)
                    .to_string();
                (n, raw_fname)
            };
            let snap = journal.snapshot();
            let step_res: WResult<bool> = (|| {
                journal.mkdir(&dir, &lib)?;
                fs::create_dir_all(&dir).map_err(|e| WriteError::Io(format!("mkdir item: {e}")))?;
                let dst = dir.join(&stored_fname);
                copy_file_fast(&src, &dst)?;
                if move_src {
                    journal.adopt(&dst, &src, &lib)?;
                }
                let size = fs::metadata(&dst).map(|m| m.len()).unwrap_or(0);
                let (dims, palettes, video) = probe_asset_for_import(&dst, &ext);
                let obj = new_item_meta(
                    &iid,
                    &name,
                    &ext,
                    size,
                    dims,
                    palettes,
                    &clean_tags,
                    &folders_vec,
                    t,
                    video.as_ref(),
                );
                journal.backup(&dir.join("metadata.json"), &lib)?;
                atomic_write_json(&obj, &dir.join("metadata.json"))?;
                Ok(true)
            })();
            match step_res {
                Ok(_) => {
                    mtime.insert(iid.clone(), json!(t));
                    imported.push(iid);
                    if move_src && !path_is_inside(&src, &lib) {
                        pending_move_removals.push(src);
                        notes.push(format!(
                            "{} 已移入（原文件从原位置移走）",
                            Path::new(raw_src)
                                .file_name()
                                .unwrap_or_default()
                                .to_string_lossy()
                        ));
                    }
                }
                Err(e) => {
                    let _ = fs::remove_dir_all(&dir);
                    journal.restore_snapshot(snap);
                    skipped.push(json!({"path": raw_src, "reason": e.to_string()}));
                }
            }
        }
    }

    let mut touched: Vec<String> = imported.iter().map(|i| format!("images/{i}.info")).collect();
    if any_folder_created {
        touched.push("metadata.json".into());
    }
    if !imported.is_empty() || any_folder_created {
        journal.save_with_state(&lib, "import-tree", &touched, "pending")?;
        if any_folder_created {
            atomic_write_json(&meta, &meta_path)?;
        }
        if !imported.is_empty() {
            for src in pending_move_removals {
                if let Err(e) = fs::remove_file(&src) {
                    notes.push(format!(
                        "移除源文件失败（已保留副本）：{} ({e})",
                        src.display()
                    ));
                }
            }
            mtime.insert("all".into(), json!(t));
            atomic_write_json(&Value::Object(mtime), &mtime_path(&lib))?;
        }
    }
    let jp = journal.save(&lib, "import-tree", &touched)?;

    Ok(json!({
        "imported": imported.len(),
        "ids": imported,
        "skipped": skipped,
        "folders": created,
        "dirs": rels.len(),
        "tree": true,
        "folder": folder_id,
        "journal": jp.to_string_lossy().into_owned(),
        "notes": notes,
    }))
}

#[allow(clippy::too_many_arguments)]
pub fn import_tree(
    lib: &Path,
    root: &Path,
    folder_id: Option<&str>,
    tags: Option<&[String]>,
    journal_dir: Option<&Path>,
    force: bool,
    move_src: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    import_tree_with_lib(
        lib,
        None,
        root,
        folder_id,
        tags,
        journal_dir,
        force,
        move_src,
        emulate_backup,
    )
}

pub fn merge_plan(lib: &Path, keep: &str, ids: &[String]) -> WResult<Value> {
    merge_plan_ex(lib, keep, ids, true, true)
}

pub fn merge_plan_ex(
    lib: &Path,
    keep: &str,
    ids: &[String],
    merge_tags: bool,
    merge_folders: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::merge_plan_managed_ex(
            lib,
            None,
            keep,
            ids,
            merge_tags,
            merge_folders,
        );
    }
    let keep_m = load_item_raw(lib, keep)
        .ok_or_else(|| WriteError::BadRequest(format!("保留条目不存在：{keep}")))?;
    let mut extras_meta = Vec::new();
    let mut extra_ids = Vec::new();
    let mut notes = Vec::new();
    let mut seen = HashSet::new();
    seen.insert(keep.to_string());
    for eid in ids {
        if !seen.insert(eid.clone()) {
            continue;
        }
        if let Some(em) = load_item_raw(lib, eid) {
            extra_ids.push(eid.clone());
            extras_meta.push((eid.clone(), em));
        } else {
            notes.push(format!("条目不存在，跳过：{eid}"));
        }
    }
    if extra_ids.is_empty() {
        return Err(WriteError::BadRequest("至少需要一条与保留项不同的有效重复条目".into()));
    }

    let str_arr = |v: &Value, k: &str| -> Vec<String> {
        v.get(k)
            .and_then(|x| x.as_array())
            .map(|a| a.iter().filter_map(|s| s.as_str().map(str::to_string)).collect())
            .unwrap_or_default()
    };

    let mut merged_tags = str_arr(&keep_m, "tags");
    let mut merged_folders = str_arr(&keep_m, "folders");
    let mut best_star = keep_m.get("star").and_then(|v| v.as_i64()).unwrap_or(0);
    let mut best_ann = keep_m.get("annotation").and_then(|v| v.as_str()).unwrap_or("").to_string();
    let mut best_url = keep_m.get("url").and_then(|v| v.as_str()).unwrap_or("").to_string();

    let mut extras_summary = Vec::new();
    let mut specs = Vec::new();

    for (eid, em) in &extras_meta {
        let mut add_tags = Vec::new();
        if merge_tags {
            for t in str_arr(em, "tags") {
                let tl = t.trim().to_lowercase();
                if !tl.is_empty() && !merged_tags.iter().any(|x| x.trim().to_lowercase() == tl) {
                    merged_tags.push(t.clone());
                    add_tags.push(t);
                }
            }
        }
        let mut add_folders = Vec::new();
        if merge_folders {
            for f in str_arr(em, "folders") {
                if !merged_folders.contains(&f) {
                    merged_folders.push(f.clone());
                    add_folders.push(f);
                }
            }
        }
        let est = em.get("star").and_then(|v| v.as_i64()).unwrap_or(0);
        if est > best_star {
            best_star = est;
        }
        if best_ann.is_empty() {
            if let Some(a) = em.get("annotation").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                best_ann = a.to_string();
            }
        }
        if best_url.is_empty() {
            if let Some(u) = em.get("url").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                best_url = u.to_string();
            }
        }
        let already_deleted = em.get("isDeleted").and_then(|v| v.as_bool()).unwrap_or(false);
        extras_summary.push(json!({
            "id": eid,
            "name": em.get("name").cloned().unwrap_or(json!("")),
            "addTags": add_tags,
            "addFolders": add_folders,
            "star": est,
            "alreadyDeleted": already_deleted,
        }));
        if !already_deleted {
            specs.push(json!([eid, {"isDeleted": true}]));
        }
    }

    let mut keep_spec = Map::new();
    if merge_tags && merged_tags != str_arr(&keep_m, "tags") {
        keep_spec.insert("tags".into(), json!(merged_tags));
    }
    if merge_folders {
        let kf = str_arr(&keep_m, "folders");
        let add_f: Vec<String> = merged_folders.iter().filter(|f| !kf.contains(f)).cloned().collect();
        if !add_f.is_empty() {
            keep_spec.insert("addFolders".into(), json!(add_f));
        }
    }
    if best_star > keep_m.get("star").and_then(|v| v.as_i64()).unwrap_or(0) {
        keep_spec.insert("star".into(), json!(best_star));
    }
    if !best_ann.is_empty() && keep_m.get("annotation").and_then(|v| v.as_str()).unwrap_or("").is_empty() {
        keep_spec.insert("annotation".into(), json!(best_ann));
    }
    if !best_url.is_empty() && keep_m.get("url").and_then(|v| v.as_str()).unwrap_or("").is_empty() {
        keep_spec.insert("url".into(), json!(best_url));
    }
    if !keep_spec.is_empty() {
        specs.insert(0, json!([keep, keep_spec]));
    }

    Ok(json!({
        "keep": keep,
        "keepName": keep_m.get("name").cloned().unwrap_or(json!("")),
        "ids": extra_ids,
        "extras": extras_summary,
        "tags": merged_tags,
        "folders": merged_folders,
        "specs": specs,
        "notes": notes,
    }))
}

pub fn merge_duplicates(
    lib: &Path,
    keep: &str,
    ids: &[String],
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    merge_duplicates_ex(lib, keep, ids, true, true, journal_dir, force, emulate_backup)
}

#[allow(clippy::too_many_arguments)]
pub fn merge_duplicates_ex(
    lib: &Path,
    keep: &str,
    ids: &[String],
    merge_tags: bool,
    merge_folders: bool,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::merge_duplicates_managed_ex(
            lib,
            None,
            keep,
            ids,
            merge_tags,
            merge_folders,
            force,
        );
    }
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable(&lib, force)?;
    let _write_lock = acquire_write_lock(&lib)?;
    let plan = merge_plan_ex(&lib, keep, ids, merge_tags, merge_folders)?;
    let extras = plan["extras"].as_array().cloned().unwrap_or_default();
    let result = json!({
        "keep": plan["keep"],
        "keepName": plan["keepName"],
        "merged": extras.iter().filter_map(|r| r.get("id").cloned()).collect::<Vec<_>>(),
        "tags": plan["tags"],
        "folders": plan["folders"],
        "trashed": extras.iter().filter(|r| !r["alreadyDeleted"].as_bool().unwrap_or(false)).filter_map(|r| r.get("id").cloned()).collect::<Vec<_>>(),
    });
    let mut planned = Vec::new();
    if let Some(specs) = plan.get("specs").and_then(|v| v.as_array()) {
        for pair in specs {
            let Some(arr) = pair.as_array() else { continue };
            let Some(iid) = arr.first().and_then(|v| v.as_str()) else { continue };
            let Some(spec) = arr.get(1).and_then(|v| v.as_object()) else { continue };
            let Some(m) = load_item_raw(&lib, iid) else { continue };
            let (ch, _) = build_changes(&m, spec)?;
            if !ch.is_empty() {
                planned.push((iid.to_string(), ch));
            }
        }
    }
    let mut notes: Vec<String> = plan["notes"]
        .as_array()
        .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
        .unwrap_or_default();
    if planned.is_empty() {
        notes.push("没有需要写盘的改动".into());
        return Ok(json!({
            "updated": 0,
            "journal": Value::Null,
            "touched": [],
            "skipped": 0,
            "ids": [],
            "notes": notes,
            "result": result,
        }));
    }
    let r = apply_items(&lib, &planned, "dup-merge", journal_dir, force, emulate_backup)?;
    Ok(json!({
        "updated": r["updated"],
        "journal": r["journal"],
        "touched": r["touched"],
        "skipped": r["skipped"],
        "ids": r["ids"],
        "notes": notes,
        "result": result,
    }))
}
