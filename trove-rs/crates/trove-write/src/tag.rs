//! Tag operations (`tag_set`, `tag_rename`, `tag_merge`, `tag_delete`, `library_tags`, `tag_usage`)
//! aligned with `src/eagle_tag.py` and `src/eagle_item_write.py`.

use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::path::Path;
use trove_core::{load_item_raw, Library};

use crate::atomic::{jload, WResult, WriteError};
use crate::journal::apply as apply_items;
use crate::meta_tx::{
    meta_apply, normalize_result, TxContext, OP_TAG_DELETE, OP_TAG_MERGE, OP_TAG_RENAME, OP_TAG_SET,
};

fn key(name: &str) -> String {
    name.trim().to_lowercase()
}

pub fn tag_set(
    lib: &Path,
    iid: &str,
    tags: &[String],
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::tag_set_managed(lib, None, iid, tags, force);
    }
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for t in tags {
        let s = t.trim();
        let k = s.to_lowercase();
        if !s.is_empty() && seen.insert(k) {
            out.push(s.to_string());
        }
    }
    let mut changes = Map::new();
    changes.insert("tags".into(), json!(out));
    let r = apply_items(lib, &[(iid.to_string(), changes)], OP_TAG_SET, journal_dir, force, emulate_backup)?;
    Ok(normalize_result(r, json!({"id": iid, "tags": out})))
}

fn rewrite_tags_list(tags: &[String], old_k: &str, replacement: Option<&str>) -> Option<Vec<String>> {
    let mut out = Vec::with_capacity(tags.len());
    let mut seen = HashSet::new();
    let mut hit = false;
    for t in tags {
        if key(t) == old_k {
            hit = true;
            if let Some(rep) = replacement {
                let rk = key(rep);
                if seen.insert(rk) {
                    out.push(rep.to_string());
                }
            }
        } else {
            let tk = key(t);
            if seen.insert(tk) {
                out.push(t.clone());
            }
        }
    }
    if hit { Some(out) } else { None }
}

fn sync_history(ctx: &mut TxContext<'_>, old_k: &str, replacement: Option<&str>) {
    let Some(obj) = ctx.tags_obj.as_object_mut() else {
        return;
    };
    let hist: Vec<String> = obj
        .get("historyTags")
        .and_then(|v| v.as_array())
        .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect())
        .unwrap_or_default();
    let mut new_hist: Vec<String> = hist
        .iter()
        .filter(|t| key(t) != old_k)
        .cloned()
        .collect();
    if let Some(rep) = replacement {
        let rk = key(rep);
        if !new_hist.iter().any(|t| key(t) == rk) {
            new_hist.push(rep.to_string());
        }
    }
    if new_hist != hist {
        obj.insert("historyTags".into(), json!(new_hist));
        ctx.tags_dirty = true;
    }
}

fn tag_op(
    lib: &Path,
    op: &str,
    old_k: &str,
    replacement: Option<&str>,
    candidates: Option<&[String]>,
    result_payload: Value,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    let ids: Vec<String> = if let Some(c) = candidates {
        c.to_vec()
    } else {
        let l = Library::open(lib, None).map_err(WriteError::Io)?;
        l.tag_items
            .get(old_k)
            .map(|idxs| idxs.iter().map(|&i| l.records[i as usize].id.clone()).collect())
            .unwrap_or_default()
    };
    meta_apply(
        lib,
        op,
        |_meta, ctx| {
            let mut count = 0usize;
            for iid in &ids {
                let Some(raw) = load_item_raw(ctx.lib, iid) else { continue };
                let tags: Vec<String> = raw
                    .get("tags")
                    .and_then(|v| v.as_array())
                    .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect())
                    .unwrap_or_default();
                if let Some(new_tags) = rewrite_tags_list(&tags, old_k, replacement) {
                    let mut ch = Map::new();
                    ch.insert("tags".into(), json!(new_tags));
                    ctx.set_item(iid, ch);
                    count += 1;
                }
            }
            sync_history(ctx, old_k, replacement);
            let mut res = result_payload.as_object().cloned().unwrap_or_default();
            res.insert("items".into(), json!(count));
            ctx.result = Value::Object(res);
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn tag_rename(
    lib: &Path,
    old: &str,
    new: &str,
    candidates: Option<&[String]>,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::tag_rename_managed(lib, None, old, new, force);
    }
    let old_s = old.trim();
    let new_s = new.trim();
    if old_s.is_empty() || new_s.is_empty() {
        return Err(WriteError::BadRequest("标签名不能为空".into()));
    }
    if old_s == new_s {
        return Err(WriteError::BadRequest("新旧标签名相同".into()));
    }
    tag_op(
        lib,
        OP_TAG_RENAME,
        &key(old_s),
        Some(new_s),
        candidates,
        json!({"old": old_s, "new": new_s}),
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn tag_merge(
    lib: &Path,
    src: &str,
    dst: &str,
    candidates: Option<&[String]>,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    tag_merge_many(
        lib,
        &[src.to_string()],
        dst,
        candidates,
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn tag_merge_many(
    lib: &Path,
    sources: &[String],
    dst: &str,
    candidates: Option<&[String]>,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::tag_merge_many_managed(lib, None, sources, dst, force);
    }
    let dst_s = dst.trim();
    if dst_s.is_empty() {
        return Err(WriteError::BadRequest("标签名不能为空".into()));
    }
    let dst_k = key(dst_s);
    let mut clean_sources = Vec::new();
    let mut src_keys: HashSet<String> = HashSet::new();
    for raw in sources {
        let s = raw.trim();
        if s.is_empty() {
            continue;
        }
        let k = key(s);
        if k == dst_k {
            if sources.len() == 1 {
                return Err(WriteError::BadRequest("两个标签相同".into()));
            }
            continue;
        }
        if src_keys.insert(k) {
            clean_sources.push(s.to_string());
        }
    }
    if clean_sources.is_empty() {
        return Err(WriteError::BadRequest("标签名不能为空".into()));
    }
    if clean_sources.len() == 1 {
        let src_s = &clean_sources[0];
        return tag_op(
            lib,
            OP_TAG_MERGE,
            &key(src_s),
            Some(dst_s),
            candidates,
            json!({"src": src_s, "sources": clean_sources, "dst": dst_s}),
            journal_dir,
            force,
            emulate_backup,
        );
    }

    let ids: Vec<String> = if let Some(c) = candidates {
        c.to_vec()
    } else {
        let l = Library::open(lib, None).map_err(WriteError::Io)?;
        let mut idx_set: HashSet<usize> = HashSet::new();
        for sk in &src_keys {
            if let Some(idxs) = l.tag_items.get(sk) {
                idx_set.extend(idxs.iter().map(|&i| i as usize));
            }
        }
        let mut sorted: Vec<usize> = idx_set.into_iter().collect();
        sorted.sort_unstable();
        sorted.into_iter().map(|i| l.records[i].id.clone()).collect()
    };
    let first_src = clean_sources[0].clone();
    meta_apply(
        lib,
        OP_TAG_MERGE,
        |_meta, ctx| {
            let mut count = 0usize;
            for iid in &ids {
                let Some(raw) = load_item_raw(ctx.lib, iid) else {
                    continue;
                };
                let tags: Vec<String> = raw
                    .get("tags")
                    .and_then(|v| v.as_array())
                    .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect())
                    .unwrap_or_default();
                let mut out = Vec::with_capacity(tags.len());
                let mut seen = HashSet::new();
                let mut hit = false;
                for t in &tags {
                    let tk = key(t);
                    if src_keys.contains(&tk) {
                        hit = true;
                        if seen.insert(dst_k.clone()) {
                            out.push(dst_s.to_string());
                        }
                    } else if seen.insert(tk) {
                        out.push(t.clone());
                    }
                }
                if hit {
                    let mut ch = Map::new();
                    ch.insert("tags".into(), json!(out));
                    ctx.set_item(iid, ch);
                    count += 1;
                }
            }
            for sk in &src_keys {
                sync_history(ctx, sk, Some(dst_s));
            }
            ctx.result = json!({
                "src": first_src,
                "sources": clean_sources,
                "dst": dst_s,
                "items": count,
            });
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn tag_delete(
    lib: &Path,
    name: &str,
    candidates: Option<&[String]>,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::tag_delete_managed(lib, None, name, force);
    }
    let nm = name.trim();
    if nm.is_empty() {
        return Err(WriteError::BadRequest("标签名不能为空".into()));
    }
    tag_op(
        lib,
        OP_TAG_DELETE,
        &key(nm),
        None,
        candidates,
        json!({"name": nm}),
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn library_tags(lib: &Path) -> WResult<Vec<Value>> {
    let l = Library::open(lib, None).map_err(WriteError::Io)?;
    Ok(l.tags_summary())
}

pub fn tag_usage(lib: &Path) -> WResult<HashMap<String, Vec<String>>> {
    let l = Library::open(lib, None).map_err(WriteError::Io)?;
    let mut out = HashMap::new();
    for (k, idxs) in &l.tag_items {
        let name = l.tag_names.get(k).cloned().unwrap_or_else(|| k.clone());
        let mut ids: Vec<String> = idxs.iter().map(|&i| l.records[i as usize].id.clone()).collect();
        ids.sort();
        out.insert(name, ids);
    }
    for ht in &l.tag_history {
        if !ht.is_empty() {
            out.entry(ht.clone()).or_default();
        }
    }
    if l.mode == trove_core::LibraryMode::EagleLegacy {
        let tp = lib.join("tags.json");
        if let Ok(Value::Object(obj)) = jload(&tp) {
            if let Some(arr) = obj.get("historyTags").and_then(|v| v.as_array()) {
                for ht in arr {
                    if let Some(s) = ht.as_str().filter(|x| !x.is_empty()) {
                        out.entry(s.to_string()).or_default();
                    }
                }
            }
        }
    }
    Ok(out)
}
