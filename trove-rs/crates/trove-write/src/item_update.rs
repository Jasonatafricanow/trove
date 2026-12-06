//! Item metadata diff builder (`build_changes`), `mtime.json` & backup helpers, and `apply`.

use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};
use trove_core::asset::clean_name;
use trove_core::library::resolve_child;
use trove_core::platform::same_path;
use trove_core::valid_id;

use crate::atomic::{atomic_write_bytes, atomic_write_json, jload, now_ms, ts_name, WResult, WriteError};
use crate::files::rename_file_atomic;
use crate::guard::{acquire_write_lock, ensure_writable, rel_in_root};
use crate::journal::Journal;

pub(crate) fn as_str_list(v: Option<&Value>) -> Vec<String> {
    match v {
        None | Some(Value::Null) => Vec::new(),
        Some(Value::String(s)) => {
            let t = s.trim();
            if t.is_empty() {
                Vec::new()
            } else {
                vec![t.to_string()]
            }
        }
        Some(Value::Array(arr)) => arr
            .iter()
            .filter_map(|x| x.as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_string))
            .collect(),
        _ => Vec::new(),
    }
}

pub(crate) fn merged_str_list(spec: &Map<String, Value>, k1: &str, k2: &str) -> Vec<String> {
    let mut out = as_str_list(spec.get(k1));
    out.extend(as_str_list(spec.get(k2)));
    out
}

fn has_non_null_key(spec: &Map<String, Value>, k1: &str, k2: &str) -> bool {
    spec.get(k1).is_some_and(|v| !v.is_null()) || spec.get(k2).is_some_and(|v| !v.is_null())
}

pub(crate) fn want_bool(v: &Value) -> bool {
    match v {
        Value::Bool(b) => *b,
        Value::String(s) => !matches!(
            s.trim().to_ascii_lowercase().as_str(),
            "" | "false" | "0" | "no" | "off" | "null" | "none"
        ),
        Value::Number(n) => n.as_f64().unwrap_or(0.0) != 0.0,
        Value::Null => false,
        _ => true,
    }
}

pub fn build_changes(m: &Value, spec: &Map<String, Value>) -> WResult<(Map<String, Value>, Vec<String>)> {
    let mut changes = Map::new();
    let mut notes = Vec::new();
    let cur_tags: Vec<String> = as_str_list(m.get("tags"));

    if let Some(nv) = spec.get("name").filter(|v| !v.is_null()) {
        let raw_s = nv
            .as_str()
            .ok_or_else(|| WriteError::BadRequest("name 必须是字符串".into()))?;
        let nn = clean_name(raw_s).map_err(WriteError::BadRequest)?;
        let cur_name = m.get("name").and_then(|x| x.as_str()).unwrap_or("");
        if cur_name != nn {
            changes.insert("name".into(), json!(nn));
            notes.push("改名".into());
        }
    }

    if let Some(tv) = spec.get("tags").filter(|v| !v.is_null()) {
        let mut seen = HashSet::new();
        let mut new_tags = Vec::new();
        for t in as_str_list(Some(tv)) {
            if seen.insert(t.to_lowercase()) {
                new_tags.push(t);
            }
        }
        if new_tags != cur_tags {
            notes.push(format!("tags→{}", new_tags.len()));
            changes.insert("tags".into(), json!(new_tags));
        }
    } else if has_non_null_key(spec, "addTags", "tags_add")
        || has_non_null_key(spec, "removeTags", "tags_remove")
    {
        let mut new_tags = cur_tags.clone();
        for t in merged_str_list(spec, "removeTags", "tags_remove") {
            let t_low = t.to_lowercase();
            let before = new_tags.len();
            new_tags.retain(|x| x.trim().to_lowercase() != t_low);
            if new_tags.len() < before {
                notes.push(format!("-{t}"));
            }
        }
        for t in merged_str_list(spec, "addTags", "tags_add") {
            let t_low = t.to_lowercase();
            if !new_tags.iter().any(|x| x.trim().to_lowercase() == t_low) {
                new_tags.push(t.clone());
                notes.push(format!("+{t}"));
            }
        }
        if new_tags != cur_tags {
            changes.insert("tags".into(), json!(new_tags));
        }
    }

    if let Some(sv) = spec.get("star").filter(|v| !v.is_null()) {
        let v = sv
            .as_i64()
            .or_else(|| sv.as_str().and_then(|s| s.trim().parse::<i64>().ok()))
            .ok_or_else(|| WriteError::BadRequest("star 必须是整数 0..5".into()))?;
        if !(0..=5).contains(&v) {
            return Err(WriteError::BadRequest("star 必须在 0..5".into()));
        }
        if m.get("star").and_then(|x| x.as_i64()) != Some(v) {
            changes.insert("star".into(), json!(v));
            notes.push(format!("★{v}"));
        }
    }

    if let Some(av) = spec.get("annotation") {
        let s = if av.is_null() {
            ""
        } else {
            av.as_str()
                .ok_or_else(|| WriteError::BadRequest("annotation 只能是字符串或 null".into()))?
        };
        if m.get("annotation").and_then(|x| x.as_str()).unwrap_or("") != s {
            changes.insert(
                "annotation".into(),
                if s.is_empty() { Value::Null } else { json!(s) },
            );
            notes.push("备注".into());
        }
    }

    if let Some(uv) = spec.get("url") {
        let s = if uv.is_null() {
            ""
        } else {
            uv.as_str()
                .ok_or_else(|| WriteError::BadRequest("url 只能是字符串或 null".into()))?
        };
        if m.get("url").and_then(|x| x.as_str()).unwrap_or("") != s {
            changes.insert("url".into(), if s.is_empty() { Value::Null } else { json!(s) });
            notes.push("URL".into());
        }
    }

    if let Some(fv) = spec.get("folders").filter(|v| !v.is_null()) {
        let cur_f = as_str_list(m.get("folders"));
        let mut seen = HashSet::new();
        let mut new_f = Vec::new();
        for f in as_str_list(Some(fv)) {
            if seen.insert(f.clone()) {
                new_f.push(f);
            }
        }
        if new_f != cur_f {
            changes.insert("folders".into(), json!(new_f));
            notes.push(format!("folders→{}", new_f.len()));
        }
    } else if has_non_null_key(spec, "addFolders", "folders_add")
        || has_non_null_key(spec, "removeFolders", "folders_remove")
    {
        let cur_f = as_str_list(m.get("folders"));
        let mut new_f = cur_f.clone();
        for f in merged_str_list(spec, "removeFolders", "folders_remove") {
            let before = new_f.len();
            new_f.retain(|x| x != &f);
            if new_f.len() < before {
                notes.push("−文件夹".into());
            }
        }
        for f in merged_str_list(spec, "addFolders", "folders_add") {
            if !new_f.contains(&f) {
                new_f.push(f);
                notes.push("+文件夹".into());
            }
        }
        if new_f != cur_f {
            changes.insert("folders".into(), json!(new_f));
        }
    }

    if let Some(dv) = spec
        .get("isDeleted")
        .or_else(|| spec.get("is_deleted"))
        .filter(|v| !v.is_null())
    {
        let want = want_bool(dv);
        let cur_del = m.get("isDeleted").and_then(|v| v.as_bool()).unwrap_or(false);
        if cur_del != want {
            changes.insert("isDeleted".into(), json!(want));
            changes.insert(
                "deletedTime".into(),
                if want { json!(now_ms()) } else { Value::Null },
            );
            notes.push(if want { "回收站".into() } else { "恢复".into() });
        }
    }

    Ok((changes, notes))
}

pub fn prepare_item_meta(raw: &Value, changes: &Map<String, Value>, t_ms: i64) -> Value {
    let mut obj = raw.as_object().cloned().unwrap_or_default();
    for (k, v) in changes {
        if v.is_null() {
            obj.remove(k);
        } else {
            obj.insert(k.clone(), v.clone());
        }
    }
    obj.insert("modificationTime".into(), json!(t_ms));
    obj.insert("lastModified".into(), json!(t_ms));
    Value::Object(obj)
}

pub fn update_mtime_index(lib: &Path, ids: &[String], t_ms: i64, touched: &mut Vec<String>) -> WResult<()> {
    let mp = lib.join("mtime.json");
    if !mp.is_file() || ids.is_empty() {
        return Ok(());
    }
    let mut mt = match jload(&mp) {
        Ok(Value::Object(o)) => o,
        _ => Map::new(),
    };
    for iid in ids {
        mt.insert(iid.clone(), json!(t_ms));
    }
    mt.insert("all".into(), json!(t_ms));
    atomic_write_json(&Value::Object(mt), &mp)?;
    touched.push("mtime.json".into());
    Ok(())
}

pub fn reserve_emulate_backup(lib: &Path, journal: &mut Journal) -> WResult<Option<String>> {
    let mp = lib.join("metadata.json");
    if !mp.is_file() {
        return Ok(None);
    }
    let bdir = lib.join("backup");
    if !bdir.exists() {
        journal.mkdir(&bdir, lib)?;
    }
    let rel = format!("backup/backup-{}.json", now_ms());
    journal.backup(&lib.join(&rel), lib)?;
    Ok(Some(rel))
}

pub fn write_emulate_backup(lib: &Path, backup_rel: &str, touched: &mut Vec<String>) -> WResult<()> {
    let mp = lib.join("metadata.json");
    if !mp.is_file() {
        return Ok(());
    }
    let raw = fs::read(&mp).map_err(|e| WriteError::Io(format!("read metadata backup: {e}")))?;
    atomic_write_bytes(&raw, &lib.join(backup_rel))?;
    touched.push(backup_rel.to_string());
    Ok(())
}

/// Write pre-built `(iid, changes_map)` specifications atomically to item directories + `mtime.json` + Journal.
pub fn apply(
    lib: &Path,
    items_specs: &[(String, Map<String, Value>)],
    op: &str,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::apply_managed(lib, None, items_specs, op, force);
    }
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable(&lib, force)?;
    let _write_lock = acquire_write_lock(&lib)?;
    let jdir = journal_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| lib.parent().unwrap_or(&lib).join("m2-journal"));
    fs::create_dir_all(&jdir).map_err(|e| WriteError::Io(format!("mkdir journal: {e}")))?;
    let mut journal = Journal::new(jdir.join(format!("{}-{op}.json", ts_name())));
    let t = now_ms();

    let mut writes: Vec<(
        String,
        String,
        PathBuf,
        Value,
        Option<(PathBuf, PathBuf, String)>,
        Option<(PathBuf, PathBuf, String)>,
    )> = Vec::with_capacity(items_specs.len());
    let mut skipped = 0usize;
    for (iid, changes) in items_specs {
        if !valid_id(iid) {
            skipped += 1;
            continue;
        }
        let dir = lib.join("images").join(format!("{iid}.info"));
        let mp = dir.join("metadata.json");
        let Ok(raw_bytes) = fs::read(&mp) else {
            skipped += 1;
            continue;
        };
        let Ok(raw) = serde_json::from_slice::<Value>(&raw_bytes) else {
            skipped += 1;
            continue;
        };
        let rel = rel_in_root(&mp, &lib)?;

        let mut orig_rename: Option<(PathBuf, PathBuf, String)> = None;
        let mut thumb_rename: Option<(PathBuf, PathBuf, String)> = None;
        if let Some(nn) = changes.get("name").and_then(|v| v.as_str()) {
            let old = raw.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let ext = raw.get("ext").and_then(|v| v.as_str()).unwrap_or("").to_lowercase();
            if !nn.is_empty() && nn != old {
                let dir_rel = rel_in_root(&dir, &lib)?;
                if !ext.is_empty() {
                    if let Some(old_file) = resolve_child(&dir, &format!("{old}.{ext}"), None) {
                        let disk_ext = old_file
                            .extension()
                            .and_then(|s| s.to_str())
                            .map(|s| format!(".{s}"))
                            .unwrap_or_default();
                        let new_file = dir.join(format!("{nn}{disk_ext}"));
                        if new_file.exists() && !same_path(&new_file, &old_file) {
                            return Err(WriteError::BadRequest(format!(
                                "目标文件名已存在：{}",
                                new_file.display()
                            )));
                        }
                        let old_fname = old_file
                            .file_name()
                            .unwrap()
                            .to_string_lossy()
                            .into_owned();
                        let new_fname = new_file
                            .file_name()
                            .unwrap()
                            .to_string_lossy()
                            .into_owned();
                        let new_rel = format!("{dir_rel}/{new_fname}");
                        journal.rename_rel(format!("{dir_rel}/{old_fname}"), new_rel.clone());
                        orig_rename = Some((old_file, new_file, new_rel));
                    }
                }
                if let Some(ot) = resolve_child(&dir, &format!("{old}_thumbnail.png"), None) {
                    let nt = dir.join(format!("{nn}_thumbnail.png"));
                    if !nt.exists() || same_path(&nt, &ot) {
                        let ot_name = ot.file_name().unwrap().to_string_lossy().into_owned();
                        let nt_rel = format!("{dir_rel}/{nn}_thumbnail.png");
                        journal.rename_rel(format!("{dir_rel}/{ot_name}"), nt_rel.clone());
                        thumb_rename = Some((ot, nt, nt_rel));
                    }
                }
            }
        }

        journal.backup_bytes_rel(rel.clone(), &raw_bytes, true);
        writes.push((
            iid.clone(),
            rel,
            mp,
            prepare_item_meta(&raw, changes, t),
            orig_rename,
            thumb_rename,
        ));
    }

    if writes.is_empty() {
        return Ok(json!({
            "updated": 0,
            "journal": Value::Null,
            "touched": [],
            "skipped": skipped,
            "ids": [],
        }));
    }

    let mt_path = lib.join("mtime.json");
    let has_mtime = mt_path.is_file();
    if has_mtime {
        journal.backup(&mt_path, &lib)?;
    }
    if emulate_backup {
        let meta_root = lib.join("metadata.json");
        if meta_root.is_file() {
            journal.backup_with_restorable(&meta_root, &lib, false)?;
        }
    }
    let backup_rel = if emulate_backup {
        reserve_emulate_backup(&lib, &mut journal)?
    } else {
        None
    };

    let mut planned: Vec<String> = Vec::with_capacity(writes.len() * 2 + 2);
    for (_, rel, _, _, orig_rn, thumb_rn) in &writes {
        if let Some((_, _, r)) = orig_rn {
            planned.push(r.clone());
        }
        if let Some((_, _, r)) = thumb_rn {
            planned.push(r.clone());
        }
        planned.push(rel.clone());
    }
    if has_mtime {
        planned.push("mtime.json".into());
    }
    if let Some(ref br) = backup_rel {
        planned.push(br.clone());
    }
    journal.save_with_state(&lib, op, &planned, "pending")?;

    let mut touched = Vec::with_capacity(planned.len());
    let mut ids = Vec::with_capacity(writes.len());
    for (iid, rel, mp, obj, orig_rn, thumb_rn) in writes {
        if let Some((of, nf, nr)) = orig_rn {
            rename_file_atomic(&of, &nf)?;
            touched.push(nr);
        }
        if let Some((ot, nt, tr)) = thumb_rn {
            rename_file_atomic(&ot, &nt)?;
            touched.push(tr);
        }
        atomic_write_json(&obj, &mp)?;
        touched.push(rel);
        ids.push(iid);
    }
    update_mtime_index(&lib, &ids, t, &mut touched)?;
    if let Some(ref br) = backup_rel {
        write_emulate_backup(&lib, br, &mut touched)?;
    }
    let jp = journal.save(&lib, op, &touched)?;
    Ok(json!({
        "updated": ids.len(),
        "journal": jp.to_string_lossy().into_owned(),
        "touched": touched,
        "skipped": skipped,
        "ids": ids,
    }))
}
