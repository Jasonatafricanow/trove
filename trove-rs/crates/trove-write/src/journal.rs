//! Byte-level undo journal (`Journal`, `latest_journal`, `undo`) — exact JSON parity
//! with `src/eagle_write.py`. Re-exports `guard::*` and `item_update::*` for compatibility.

use base64::{engine::general_purpose::STANDARD as B64, Engine as _};
use rand::Rng;
use serde_json::{json, Value};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use std::fs::{self, OpenOptions};
use std::path::{Path, PathBuf};
use trove_core::platform::{norm_path_str, same_path, stable_library_key};

use crate::atomic::{atomic_write_bytes, atomic_write_json, jload, ts_name, WResult, WriteError};
use crate::files::quarantine_roots;
pub use crate::guard::{
    acquire_write_lock, acquire_write_lock_timeout, eagle_open_library, ensure_writable, in_lib,
    rel_in_root, LibraryWriteLock,
};
pub use crate::item_update::{
    apply, build_changes, prepare_item_meta, reserve_emulate_backup, update_mtime_index,
    write_emulate_backup,
};

fn unique_journal_path(path: &Path) -> PathBuf {
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    let stem = path.file_stem().and_then(|s| s.to_str()).unwrap_or("journal");
    let ext = path.extension().and_then(|s| s.to_str()).unwrap_or("json");
    for i in 1..1000 {
        let cand = if i == 1 {
            path.to_path_buf()
        } else {
            parent.join(format!("{stem}-{i}.{ext}"))
        };
        match OpenOptions::new().write(true).create_new(true).open(&cand) {
            Ok(_) => return cand,
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(_) => return cand,
        }
    }
    parent.join(format!("{stem}-{}.{ext}", std::process::id()))
}

#[derive(Clone)]
pub struct JournalSnapshot {
    files_len: usize,
    created_len: usize,
    created_dirs_len: usize,
    adopts_len: usize,
    backed: HashSet<String>,
}

pub struct Journal {
    pub path: PathBuf,
    saved: bool,
    cached_lib_key: Option<(PathBuf, String)>,
    pub files: Vec<Value>,
    backed: HashSet<String>,
    pub created: Vec<String>,
    pub created_dirs: Vec<String>,
    pub renames: Vec<Value>,
    pub moves: Vec<Value>,
    pub adopts: Vec<Value>,
}

impl Journal {
    pub fn new(path: PathBuf) -> Self {
        Self {
            path,
            saved: false,
            cached_lib_key: None,
            files: Vec::new(),
            backed: HashSet::new(),
            created: Vec::new(),
            created_dirs: Vec::new(),
            renames: Vec::new(),
            moves: Vec::new(),
            adopts: Vec::new(),
        }
    }

    pub fn snapshot(&self) -> JournalSnapshot {
        JournalSnapshot {
            files_len: self.files.len(),
            created_len: self.created.len(),
            created_dirs_len: self.created_dirs.len(),
            adopts_len: self.adopts.len(),
            backed: self.backed.clone(),
        }
    }

    pub fn restore_snapshot(&mut self, snap: JournalSnapshot) {
        self.files.truncate(snap.files_len);
        self.created.truncate(snap.created_len);
        self.created_dirs.truncate(snap.created_dirs_len);
        self.adopts.truncate(snap.adopts_len);
        self.backed = snap.backed;
    }

    pub fn backup_bytes_rel(&mut self, rel: String, data: &[u8], restorable: bool) {
        if !self.backed.insert(rel.clone()) {
            return;
        }
        let sha = format!("{:x}", Sha256::digest(data));
        let b64 = B64.encode(data);
        self.files.push(json!({
            "rel": rel,
            "b64": b64,
            "sha256": sha,
            "restorable": restorable,
        }));
    }

    pub fn rename_rel(&mut self, from_rel: String, to_rel: String) {
        self.renames.push(json!({
            "from": from_rel,
            "to": to_rel,
        }));
    }

    pub fn backup_with_restorable(&mut self, p: &Path, root: &Path, restorable: bool) -> WResult<()> {
        let rel = rel_in_root(p, root)?;
        if !self.backed.insert(rel.clone()) {
            return Ok(());
        }
        if !p.exists() {
            self.created.push(rel);
            return Ok(());
        }
        let data = fs::read(p).map_err(|e| WriteError::Io(format!("read backup {}: {e}", p.display())))?;
        let sha = format!("{:x}", Sha256::digest(&data));
        let b64 = B64.encode(&data);
        self.files.push(json!({
            "rel": rel,
            "b64": b64,
            "sha256": sha,
            "restorable": restorable,
        }));
        Ok(())
    }

    pub fn backup(&mut self, p: &Path, root: &Path) -> WResult<()> {
        self.backup_with_restorable(p, root, true)
    }

    pub fn mkdir(&mut self, p: &Path, root: &Path) -> WResult<()> {
        self.created_dirs.push(rel_in_root(p, root)?);
        Ok(())
    }

    pub fn rename(&mut self, src: &Path, dst: &Path, root: &Path) -> WResult<()> {
        self.renames.push(json!({
            "from": rel_in_root(src, root)?,
            "to": rel_in_root(dst, root)?,
        }));
        Ok(())
    }

    pub fn move_out(&mut self, src: &Path, dst_abs: &Path, root: &Path) -> WResult<()> {
        self.moves.push(json!({
            "from": rel_in_root(src, root)?,
            "to": dst_abs.to_string_lossy().into_owned(),
        }));
        Ok(())
    }

    pub fn adopt(&mut self, dst: &Path, src_abs: &Path, root: &Path) -> WResult<()> {
        self.adopts.push(json!({
            "from": rel_in_root(dst, root)?,
            "to": src_abs.to_string_lossy().into_owned(),
        }));
        Ok(())
    }

    pub fn save_with_state(&mut self, root: &Path, op: &str, touched: &[String], state: &str) -> WResult<PathBuf> {
        if let Some(parent) = self.path.parent() {
            fs::create_dir_all(parent).map_err(|e| WriteError::Io(format!("mkdir journal: {e}")))?;
        }
        if !self.saved {
            self.path = unique_journal_path(&self.path);
            self.saved = true;
        }
        let lib_key = match self.cached_lib_key.as_ref() {
            Some((p, k)) if p == root => k.clone(),
            _ => {
                let k = stable_library_key(root);
                self.cached_lib_key = Some((root.to_path_buf(), k.clone()));
                k
            }
        };
        let payload = json!({
            "time": ts_name(),
            "op": op,
            "library": root.to_string_lossy().into_owned(),
            "library_key": lib_key,
            "consumed": false,
            "state": state,
            "touched": touched,
            "created": self.created,
            "files": self.files,
            "created_dirs": self.created_dirs,
            "renames": self.renames,
            "moves": self.moves,
            "adopts": self.adopts,
        });
        let bytes = serde_json::to_vec(&payload)
            .map_err(|e| WriteError::Io(format!("serialize journal: {e}")))?;
        atomic_write_bytes(&bytes, &self.path)?;
        Ok(self.path.clone())
    }

    pub fn save(&mut self, root: &Path, op: &str, touched: &[String]) -> WResult<PathBuf> {
        self.save_with_state(root, op, touched, "committed")
    }
}

fn journal_matches_library(obj: &serde_json::Map<String, Value>, want_norm: &str, want_key: Option<&str>) -> bool {
    if want_norm.is_empty() {
        return true;
    }
    if let Some(jkey) = obj.get("library_key").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
        if let Some(wk) = want_key {
            if jkey == wk {
                return true;
            }
        }
    }
    if let Some(jlib) = obj.get("library").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
        return norm_path_str(Path::new(jlib)) == want_norm;
    }
    true
}

/// Resolve a quarantined move source path for undo: checks the recorded `to_abs` directly
/// (covering both new `STATE_DIR/m2-journal/trash/<lib_key>/` and legacy `<libname>.trash/`),
/// and falls back to locating `<stamp>/<item.info>` under any known quarantine root for `lib`.
fn resolve_move_source(lib: &Path, to_abs: &str) -> Option<PathBuf> {
    if to_abs.is_empty() {
        return None;
    }
    let direct = PathBuf::from(to_abs);
    if direct.exists() {
        return Some(direct);
    }
    let item_name = direct.file_name()?;
    let stamp = direct.parent()?.file_name()?;
    for root in quarantine_roots(lib) {
        let cand = root.join(stamp).join(item_name);
        if cand.exists() {
            return Some(cand);
        }
    }
    None
}

pub fn latest_journal(journal_dir: &Path, lib: Option<&Path>) -> Option<PathBuf> {
    if !journal_dir.is_dir() {
        return None;
    }
    let want = lib.map(norm_path_str).unwrap_or_default();
    let want_key = lib.map(stable_library_key);
    let mut candidates: Vec<(std::time::SystemTime, String, PathBuf)> = Vec::new();
    let rd = fs::read_dir(journal_dir).ok()?;
    for entry in rd.flatten() {
        let p = entry.path();
        if p.extension().and_then(|s| s.to_str()) != Some("json") {
            continue;
        }
        let Ok(raw) = fs::read_to_string(&p) else { continue };
        let Ok(d) = serde_json::from_str::<Value>(&raw) else { continue };
        let Some(obj) = d.as_object() else { continue };
        if !obj.contains_key("op") || (!obj.contains_key("files") && !obj.contains_key("touched")) {
            continue;
        }
        if obj.get("consumed").and_then(|v| v.as_bool()).unwrap_or(false) {
            continue;
        }
        if !journal_matches_library(obj, &want, want_key.as_deref()) {
            continue;
        }
        let mtime = entry
            .metadata()
            .and_then(|m| m.modified())
            .unwrap_or(std::time::UNIX_EPOCH);
        let name = entry.file_name().to_string_lossy().into_owned();
        candidates.push((mtime, name, p));
    }
    candidates.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| b.1.cmp(&a.1)));
    candidates.into_iter().next().map(|x| x.2)
}

fn verify_journal(payload: &Value, lib: &Path) -> WResult<Vec<(PathBuf, Vec<u8>)>> {
    let mut problems: Vec<String> = Vec::new();
    let mut decoded = Vec::new();
    let is_pending = payload.get("state").and_then(|v| v.as_str()) == Some("pending");

    if let Some(files) = payload.get("files").and_then(|v| v.as_array()) {
        for f in files {
            let rel = f.get("rel").and_then(|v| v.as_str()).unwrap_or("");
            let dst = match in_lib(lib, rel) {
                Ok(p) => p,
                Err(e) => {
                    problems.push(e.to_string());
                    continue;
                }
            };
            if f.get("restorable").and_then(|v| v.as_bool()) == Some(false) {
                continue;
            }
            let b64s = f.get("b64").and_then(|v| v.as_str()).unwrap_or("");
            let Ok(data) = B64.decode(b64s) else {
                problems.push(format!("files {rel}：b64 不是合法 base64"));
                continue;
            };
            if let Some(want) = f.get("sha256").and_then(|v| v.as_str()) {
                let got = format!("{:x}", Sha256::digest(&data));
                if got != want {
                    problems.push(format!("files {rel}：字节摘要与日志记录不符"));
                    continue;
                }
            }
            decoded.push((dst, data));
        }
    }
    for key in ["created", "created_dirs"] {
        if let Some(arr) = payload.get(key).and_then(|v| v.as_array()) {
            for r in arr {
                let rel = r.as_str().unwrap_or("");
                if let Err(e) = in_lib(lib, rel) {
                    problems.push(e.to_string());
                }
            }
        }
    }
    if let Some(arr) = payload.get("renames").and_then(|v| v.as_array()) {
        for rn in arr {
            for k in ["from", "to"] {
                let rel = rn.get(k).and_then(|v| v.as_str()).unwrap_or("");
                if let Err(e) = in_lib(lib, rel) {
                    problems.push(e.to_string());
                }
            }
        }
    }
    if let Some(arr) = payload.get("moves").and_then(|v| v.as_array()) {
        for mv in arr {
            let rel = mv.get("from").and_then(|v| v.as_str()).unwrap_or("");
            if rel.is_empty() {
                problems.push("moves 记录缺少 from".into());
                continue;
            }
            let Ok(orig) = in_lib(lib, rel) else {
                problems.push(format!("moves 越界：{rel}"));
                continue;
            };
            let to = mv.get("to").and_then(|v| v.as_str()).unwrap_or("");
            if resolve_move_source(lib, to).is_none() {
                if is_pending && orig.exists() {
                    continue;
                }
                problems.push(format!("moves 源不在：{}（本应搬回 {rel}）", if to.is_empty() { "(空)" } else { to }));
            }
        }
    }
    if let Some(arr) = payload.get("adopts").and_then(|v| v.as_array()) {
        for ad in arr {
            let rel = ad.get("from").and_then(|v| v.as_str()).unwrap_or("");
            if rel.is_empty() {
                problems.push("adopts 记录缺少 from".into());
                continue;
            }
            match in_lib(lib, rel) {
                Ok(src) if !src.exists() => {
                    problems.push(format!("adopts 源不在：{rel}"));
                }
                Err(e) => problems.push(e.to_string()),
                _ => {}
            }
        }
    }
    if !problems.is_empty() {
        let head: Vec<String> = problems.iter().take(5).cloned().collect();
        let more = if problems.len() > 5 {
            format!("（还有 {} 处）", problems.len() - 5)
        } else {
            String::new()
        };
        return Err(WriteError::UndoRefused(format!(
            "撤销日志与当前状态不一致，已拒绝撤销：{}{}",
            head.join("；"),
            more
        )));
    }
    Ok(decoded)
}

fn move_path_or_dir(src: &Path, dst: &Path) -> WResult<()> {
    if let Some(parent) = dst.parent() {
        fs::create_dir_all(parent).map_err(|e| WriteError::Io(format!("mkdir {}: {e}", parent.display())))?;
    }
    if dst.exists() {
        if dst.is_dir() {
            fs::remove_dir_all(dst).map_err(|e| WriteError::Io(format!("rmtree {}: {e}", dst.display())))?;
        } else {
            fs::remove_file(dst).map_err(|e| WriteError::Io(format!("unlink {}: {e}", dst.display())))?;
        }
    }
    match fs::rename(src, dst) {
        Ok(()) => Ok(()),
        Err(_) => {
            if src.is_dir() {
                copy_dir_all(src, dst)?;
                fs::remove_dir_all(src).map_err(|e| WriteError::Io(format!("rmtree {}: {e}", src.display())))?;
            } else {
                fs::copy(src, dst).map_err(|e| WriteError::Io(format!("copy {}: {e}", src.display())))?;
                fs::remove_file(src).map_err(|e| WriteError::Io(format!("unlink {}: {e}", src.display())))?;
            }
            Ok(())
        }
    }
}

pub fn copy_dir_all(src: &Path, dst: &Path) -> WResult<()> {
    trove_store::copy_dir_recursive(src, dst)
        .map_err(|e| WriteError::Io(format!("copy dir {} -> {}: {e}", src.display(), dst.display())))
}

pub fn undo(
    lib: &Path,
    journal_path: Option<&Path>,
    journal_dir: Option<&Path>,
    force: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::undo_managed(lib, None, force).map(|(_, v)| v);
    }
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable(&lib, force)?;
    let _write_lock = acquire_write_lock(&lib)?;
    let default_jdir = lib.parent().unwrap_or(&lib).join("m2-journal");
    let jdir = journal_dir.unwrap_or(&default_jdir);
    let jp = match journal_path {
        Some(p) => p.to_path_buf(),
        None => latest_journal(jdir, Some(&lib))
            .ok_or_else(|| WriteError::NotFound("找不到可撤销的日志".into()))?,
    };
    if !jp.exists() {
        return Err(WriteError::NotFound("找不到可撤销的日志".into()));
    }
    let mut payload = jload(&jp)?;
    let want_norm = norm_path_str(&lib);
    let want_key = stable_library_key(&lib);
    if let Some(obj) = payload.as_object() {
        if !journal_matches_library(obj, &want_norm, Some(&want_key)) {
            let owner = obj.get("library").and_then(|v| v.as_str()).unwrap_or("");
            return Err(WriteError::UndoRefused(format!(
                "这份日志属于另一个库：{owner}（当前库 {want_norm}）"
            )));
        }
    }
    if journal_path.is_some() && payload.get("consumed").and_then(|v| v.as_bool()).unwrap_or(false) {
        return Err(WriteError::UndoRefused(format!(
            "这份日志已经被撤销过了：{}",
            jp.file_name().and_then(|s| s.to_str()).unwrap_or("")
        )));
    }
    let decoded_files = verify_journal(&payload, &lib)?;
    let is_pending = payload.get("state").and_then(|v| v.as_str()) == Some("pending");

    let mut moved_back = Vec::new();
    if let Some(moves) = payload.get("moves").and_then(|v| v.as_array()) {
        for mv in moves.iter().rev() {
            let from_rel = mv.get("from").and_then(|v| v.as_str()).unwrap_or("");
            let to_abs = mv.get("to").and_then(|v| v.as_str()).unwrap_or("");
            let dst = in_lib(&lib, from_rel)?;
            let Some(src) = resolve_move_source(&lib, to_abs) else {
                if is_pending && dst.exists() {
                    continue;
                }
                return Err(WriteError::UndoRefused(format!("隔离区里的源已经不在了：{to_abs}")));
            };
            move_path_or_dir(&src, &dst)?;
            moved_back.push(from_rel.to_string());
        }
    }

    let mut unadopted = Vec::new();
    if let Some(adopts) = payload.get("adopts").and_then(|v| v.as_array()) {
        for ad in adopts.iter().rev() {
            let from_rel = ad.get("from").and_then(|v| v.as_str()).unwrap_or("");
            let to_abs = ad.get("to").and_then(|v| v.as_str()).unwrap_or("");
            let src = in_lib(&lib, from_rel)?;
            let dst = Path::new(to_abs);
            if !src.exists() {
                return Err(WriteError::UndoRefused(format!("收编进库的文件已经不在了：{from_rel}")));
            }
            move_path_or_dir(&src, dst)?;
            unadopted.push(to_abs.to_string());
        }
    }

    let mut unrenamed = Vec::new();
    if let Some(renames) = payload.get("renames").and_then(|v| v.as_array()) {
        for rn in renames.iter().rev() {
            let src = in_lib(&lib, rn.get("from").and_then(|v| v.as_str()).unwrap_or(""))?;
            let dst = in_lib(&lib, rn.get("to").and_then(|v| v.as_str()).unwrap_or(""))?;
            if !dst.exists() {
                continue;
            }
            let case_only = src.exists() && dst != src && same_path(&dst, &src);
            if case_only {
                let rnd: u32 = rand::thread_rng().gen();
                let sname = src.file_name().and_then(|s| s.to_str()).unwrap_or("file");
                let tmp = src.with_file_name(format!(".undo-{}-{rnd:08x}-{sname}", std::process::id()));
                fs::rename(&dst, &tmp).map_err(|e| WriteError::Io(format!("rename tmp: {e}")))?;
                fs::rename(&tmp, &src).map_err(|e| WriteError::Io(format!("rename back: {e}")))?;
                unrenamed.push(dst.to_string_lossy().into_owned());
            } else if !src.exists() {
                if let Some(p) = src.parent() {
                    fs::create_dir_all(p).map_err(|e| WriteError::Io(format!("mkdir: {e}")))?;
                }
                fs::rename(&dst, &src).map_err(|e| WriteError::Io(format!("rename back: {e}")))?;
                unrenamed.push(dst.to_string_lossy().into_owned());
            }
        }
    }

    let mut restored = 0usize;
    for (dst_path, raw_bytes) in decoded_files {
        atomic_write_bytes(&raw_bytes, &dst_path)?;
        restored += 1;
    }

    let mut removed = Vec::new();
    if let Some(created) = payload.get("created").and_then(|v| v.as_array()) {
        for r in created {
            let rel = r.as_str().unwrap_or("");
            let p = in_lib(&lib, rel)?;
            if p.exists() {
                fs::remove_file(&p).map_err(|e| WriteError::Io(format!("unlink {}: {e}", p.display())))?;
                removed.push(rel.to_string());
            }
        }
    }

    let mut rmdirs = Vec::new();
    if let Some(cdirs) = payload.get("created_dirs").and_then(|v| v.as_array()) {
        let mut rels: Vec<String> = cdirs
            .iter()
            .filter_map(|v| v.as_str().map(str::to_string))
            .collect();
        rels.sort_by(|a, b| {
            let da = a.split('/').count();
            let db = b.split('/').count();
            db.cmp(&da)
        });
        for rel in rels {
            let p = in_lib(&lib, &rel)?;
            if p.is_dir() {
                let _ = fs::remove_dir_all(&p);
                rmdirs.push(rel);
            }
        }
    }

    if let Some(obj) = payload.as_object_mut() {
        obj.insert("consumed".into(), json!(true));
        obj.insert("undoneAt".into(), json!(ts_name()));
    }
    atomic_write_json(&payload, &jp)?;

    Ok(json!({
        "journal": jp.to_string_lossy().into_owned(),
        "restored": restored,
        "removed": removed,
        "moved_back": moved_back,
        "unadopted": unadopted,
        "unrenamed": unrenamed,
        "rmdirs": rmdirs,
        "op": payload.get("op").cloned().unwrap_or(Value::Null),
        "time": payload.get("time").cloned().unwrap_or(Value::Null),
    }))
}
