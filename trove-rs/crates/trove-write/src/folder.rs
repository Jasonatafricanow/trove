//! Folder CRUD, move, manual sort, auto orderBy, and descendant scoping — aligned with `src/eagle_folder.py`.

use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::path::Path;

use crate::atomic::{jload, new_id, WResult, WriteError};
use crate::meta_tx::{
    meta_apply, OP_FOLDER_CREATE, OP_FOLDER_DELETE, OP_FOLDER_MOVE, OP_FOLDER_ORDER_BY,
    OP_FOLDER_RENAME, OP_FOLDER_SORT,
};

pub const FOLDER_ORDER_BY: &[&str] = &["GLOBAL", "MANUAL", "NAME", "FILESIZE", "BTIME", "MTIME", "EXT"];

fn new_folder_obj(fid: &str, name: &str, t_ms: i64) -> Value {
    let mut obj = Map::new();
    obj.insert("id".into(), json!(fid));
    obj.insert("name".into(), json!(name));
    obj.insert("description".into(), json!(""));
    obj.insert("children".into(), json!([]));
    obj.insert("modificationTime".into(), json!(t_ms));
    obj.insert("tags".into(), json!([]));
    obj.insert("password".into(), json!(""));
    obj.insert("passwordTips".into(), json!(""));
    Value::Object(obj)
}

fn collect_ids(nodes: &[Value], out: &mut HashSet<String>) {
    for n in nodes {
        if let Some(id) = n.get("id").and_then(|v| v.as_str()) {
            out.insert(id.to_string());
        }
        if let Some(ch) = n.get("children").and_then(|v| v.as_array()) {
            collect_ids(ch, out);
        }
    }
}

fn collect_subtree_ids(node: &Value, out: &mut Vec<String>) {
    if let Some(id) = node.get("id").and_then(|v| v.as_str()) {
        out.push(id.to_string());
    }
    if let Some(ch) = node.get("children").and_then(|v| v.as_array()) {
        for c in ch {
            collect_subtree_ids(c, out);
        }
    }
}

fn find_mut<'a>(nodes: &'a mut Vec<Value>, fid: &str) -> Option<(&'a mut Vec<Value>, usize)> {
    if let Some(i) = nodes.iter().position(|n| n.get("id").and_then(|v| v.as_str()) == Some(fid)) {
        return Some((nodes, i));
    }
    for n in nodes.iter_mut() {
        if let Some(ch) = n.get_mut("children").and_then(|v| v.as_array_mut()) {
            if let Some(res) = find_mut(ch, fid) {
                return Some(res);
            }
        }
    }
    None
}

fn get_node_mut<'a>(nodes: &'a mut [Value], fid: &str) -> Option<&'a mut Value> {
    for n in nodes {
        if n.get("id").and_then(|v| v.as_str()) == Some(fid) {
            return Some(n);
        }
        if let Some(ch) = n.get_mut("children").and_then(|v| v.as_array_mut()) {
            if let Some(found) = get_node_mut(ch, fid) {
                return Some(found);
            }
        }
    }
    None
}

fn get_node_ref<'a>(nodes: &'a [Value], fid: &str) -> Option<&'a Value> {
    for n in nodes {
        if n.get("id").and_then(|v| v.as_str()) == Some(fid) {
            return Some(n);
        }
        if let Some(ch) = n.get("children").and_then(|v| v.as_array()) {
            if let Some(found) = get_node_ref(ch, fid) {
                return Some(found);
            }
        }
    }
    None
}

pub fn folder_scope_ids(lib: &Path, fid: &str, recursive: bool) -> WResult<Vec<String>> {
    if crate::store_ops::is_managed_v1(lib) {
        let l = trove_core::Library::open(lib, None).map_err(WriteError::Io)?;
        if !l.folder_nodes.contains_key(fid) {
            return Err(WriteError::BadRequest(format!("文件夹不存在：{fid}")));
        }
        if !recursive {
            return Ok(vec![fid.to_string()]);
        }
        let mut out: Vec<String> = l.descendants(fid).into_iter().collect();
        out.sort();
        return Ok(out);
    }
    let meta = jload(&lib.join("metadata.json"))?;
    let folders = meta
        .get("folders")
        .and_then(|v| v.as_array())
        .map(Vec::as_slice)
        .unwrap_or(&[]);
    let node = get_node_ref(folders, fid)
        .ok_or_else(|| WriteError::BadRequest(format!("文件夹不存在：{fid}")))?;
    if !recursive {
        return Ok(vec![fid.to_string()]);
    }
    let mut ids = Vec::new();
    collect_subtree_ids(node, &mut ids);
    Ok(ids)
}

/// Ensure all relative folder paths (each a non-empty path of folder names relative to
/// `parent_id`, or library root when `parent_id` is `None`/empty) exist in `meta["folders"]`
/// in a single in-memory pass. Reuses existing sibling folders with matching trimmed names.
/// Returns `(rel_path -> folder_id, folder_summary_entries, any_created)`.
pub fn ensure_folder_paths_in_meta(
    meta: &mut Value,
    parent_id: Option<&str>,
    rel_paths: &[Vec<String>],
    t_ms: i64,
) -> WResult<(HashMap<Vec<String>, String>, Vec<Value>, bool)> {
    let root_obj = meta
        .as_object_mut()
        .ok_or_else(|| WriteError::BadRequest("metadata.json 不是对象".into()))?;
    if !root_obj.get("folders").is_some_and(|v| v.is_array()) {
        root_obj.insert("folders".into(), json!([]));
    }
    let folders = root_obj.get_mut("folders").unwrap().as_array_mut().unwrap();
    let root_pid = parent_id.map(str::trim).filter(|s| !s.is_empty());
    if let Some(pid) = root_pid {
        if get_node_ref(folders, pid).is_none() {
            return Err(WriteError::BadRequest(format!("父文件夹不存在：{pid}")));
        }
    }

    let mut used = HashSet::new();
    collect_ids(folders, &mut used);

    // Collect all prefixes so parents are guaranteed to be created before children.
    let mut uniq_set: HashSet<Vec<String>> = HashSet::new();
    for rel in rel_paths {
        for depth in 1..=rel.len() {
            let prefix: Vec<String> = rel[..depth]
                .iter()
                .map(|s| s.trim().to_string())
                .collect();
            if prefix.iter().all(|s| !s.is_empty()) {
                uniq_set.insert(prefix);
            }
        }
    }
    let mut sorted: Vec<Vec<String>> = uniq_set.into_iter().collect();
    sorted.sort_by(|a, b| a.len().cmp(&b.len()).then_with(|| a.cmp(b)));

    let mut made: HashMap<Vec<String>, String> = HashMap::new();
    let mut created = Vec::new();
    let mut any_created = false;

    for rel in sorted {
        let nm = rel.last().unwrap().clone();
        let pid_opt: Option<String> = if rel.len() == 1 {
            root_pid.map(str::to_string)
        } else {
            made.get(&rel[..rel.len() - 1]).cloned()
        };

        let existing = if let Some(ref pid) = pid_opt {
            get_node_ref(folders, pid)
                .and_then(|n| n.get("children"))
                .and_then(|v| v.as_array())
                .and_then(|ch| {
                    ch.iter().find_map(|c| {
                        if c.get("name").and_then(|v| v.as_str()).map(str::trim) == Some(nm.as_str()) {
                            c.get("id").and_then(|v| v.as_str()).map(str::to_string)
                        } else {
                            None
                        }
                    })
                })
        } else {
            folders.iter().find_map(|c| {
                if c.get("name").and_then(|v| v.as_str()).map(str::trim) == Some(nm.as_str()) {
                    c.get("id").and_then(|v| v.as_str()).map(str::to_string)
                } else {
                    None
                }
            })
        };

        if let Some(eid) = existing {
            made.insert(rel, eid.clone());
            created.push(json!({"id": eid, "name": nm, "reused": true}));
        } else {
            let nid = new_id(&used);
            used.insert(nid.clone());
            let node = new_folder_obj(&nid, &nm, t_ms);
            if let Some(ref pid) = pid_opt {
                let pnode = get_node_mut(folders, pid)
                    .ok_or_else(|| WriteError::BadRequest(format!("父文件夹不存在：{pid}")))?;
                let pobj = pnode.as_object_mut().unwrap();
                if !pobj.get("children").is_some_and(|v| v.is_array()) {
                    pobj.insert("children".into(), json!([]));
                }
                pobj.get_mut("children").unwrap().as_array_mut().unwrap().push(node);
            } else {
                folders.push(node);
            }
            any_created = true;
            made.insert(rel, nid.clone());
            created.push(json!({"id": nid, "name": nm, "reused": false}));
        }
    }

    if any_created {
        root_obj.insert("modificationTime".into(), json!(t_ms));
    }
    Ok((made, created, any_created))
}

pub fn folder_create(
    lib: &Path,
    name: &str,
    parent_id: Option<&str>,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::folder_create_managed(lib, None, name, parent_id, force);
    }
    let nm = name.trim().to_string();
    if nm.is_empty() {
        return Err(WriteError::BadRequest("文件夹名不能为空".into()));
    }
    meta_apply(
        lib,
        OP_FOLDER_CREATE,
        |meta, ctx| {
            let root_obj = meta
                .as_object_mut()
                .ok_or_else(|| WriteError::BadRequest("metadata.json 不是对象".into()))?;
            if !root_obj.get("folders").is_some_and(|v| v.is_array()) {
                root_obj.insert("folders".into(), json!([]));
            }
            let folders = root_obj.get_mut("folders").unwrap().as_array_mut().unwrap();
            let mut used = HashSet::new();
            collect_ids(folders, &mut used);
            let nid = new_id(&used);
            let node = new_folder_obj(&nid, &nm, ctx.time);
            if let Some(pid) = parent_id.filter(|s| !s.is_empty()) {
                let pnode = get_node_mut(folders, pid)
                    .ok_or_else(|| WriteError::BadRequest(format!("父文件夹不存在：{pid}")))?;
                let pobj = pnode.as_object_mut().unwrap();
                if !pobj.get("children").is_some_and(|v| v.is_array()) {
                    pobj.insert("children".into(), json!([]));
                }
                pobj.get_mut("children").unwrap().as_array_mut().unwrap().push(node);
            } else {
                folders.push(node);
            }
            ctx.result = json!({"id": nid, "name": nm, "parent": parent_id});
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn folder_rename(
    lib: &Path,
    fid: &str,
    name: &str,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::folder_rename_managed(lib, None, fid, name, force);
    }
    let nm = name.trim().to_string();
    if nm.is_empty() {
        return Err(WriteError::BadRequest("文件夹名不能为空".into()));
    }
    meta_apply(
        lib,
        OP_FOLDER_RENAME,
        |meta, ctx| {
            let folders = meta
                .as_object_mut()
                .and_then(|o| o.get_mut("folders"))
                .and_then(|v| v.as_array_mut())
                .ok_or_else(|| WriteError::BadRequest(format!("文件夹不存在：{fid}")))?;
            let node = get_node_mut(folders, fid)
                .ok_or_else(|| WriteError::BadRequest(format!("文件夹不存在：{fid}")))?;
            let obj = node.as_object_mut().unwrap();
            let old = obj.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
            obj.insert("name".into(), json!(nm));
            obj.insert("modificationTime".into(), json!(ctx.time));
            ctx.result = json!({"id": fid, "old": old, "name": nm});
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn folder_delete(
    lib: &Path,
    fid: &str,
    recursive: bool,
    strip_ids: Option<&[String]>,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::folder_delete_managed(lib, None, fid, recursive, force);
    }
    meta_apply(
        lib,
        OP_FOLDER_DELETE,
        |meta, ctx| {
            let folders = meta
                .as_object_mut()
                .and_then(|o| o.get_mut("folders"))
                .and_then(|v| v.as_array_mut())
                .ok_or_else(|| WriteError::BadRequest(format!("文件夹不存在：{fid}")))?;
            let (sibs, idx) = find_mut(folders, fid)
                .ok_or_else(|| WriteError::BadRequest(format!("文件夹不存在：{fid}")))?;
            let node = sibs.remove(idx);
            let name = node.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
            let gone = if recursive {
                let mut ids = Vec::new();
                collect_subtree_ids(&node, &mut ids);
                ids
            } else {
                if let Some(ch) = node.get("children").and_then(|v| v.as_array()) {
                    for (off, c) in ch.iter().enumerate() {
                        sibs.insert(idx + off, c.clone());
                    }
                }
                vec![fid.to_string()]
            };
            let gone_set: HashSet<String> = gone.into_iter().collect();
            let stripped = ctx.strip_folders(&gone_set, strip_ids);
            ctx.result = json!({"id": fid, "name": name, "items_unfiled": stripped});
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn folder_move(
    lib: &Path,
    fid: &str,
    parent_id: Option<&str>,
    index: Option<i64>,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::folder_move_managed(lib, None, fid, parent_id, index, force);
    }
    meta_apply(
        lib,
        OP_FOLDER_MOVE,
        |meta, ctx| {
            let folders = meta
                .as_object_mut()
                .and_then(|o| o.get_mut("folders"))
                .and_then(|v| v.as_array_mut())
                .ok_or_else(|| WriteError::BadRequest(format!("文件夹不存在：{fid}")))?;
            let node_ref = get_node_ref(folders, fid)
                .ok_or_else(|| WriteError::BadRequest(format!("文件夹不存在：{fid}")))?;
            let mut sub = Vec::new();
            collect_subtree_ids(node_ref, &mut sub);
            if let Some(pid) = parent_id.filter(|s| !s.is_empty()) {
                if sub.iter().any(|x| x == pid) {
                    return Err(WriteError::BadRequest("不能把文件夹移动到它自己或它的子文件夹里".into()));
                }
                if get_node_ref(folders, pid).is_none() {
                    return Err(WriteError::BadRequest(format!("目标文件夹不存在：{pid}")));
                }
            }
            let (sibs, idx) = find_mut(folders, fid).unwrap();
            let node = sibs.remove(idx);
            let target_len;
            if let Some(pid) = parent_id.filter(|s| !s.is_empty()) {
                let pnode = get_node_mut(folders, pid).unwrap();
                let pobj = pnode.as_object_mut().unwrap();
                if !pobj.get("children").is_some_and(|v| v.is_array()) {
                    pobj.insert("children".into(), json!([]));
                }
                let ch = pobj.get_mut("children").unwrap().as_array_mut().unwrap();
                let pos = match index {
                    Some(i) if i >= 0 => (i as usize).min(ch.len()),
                    _ => ch.len(),
                };
                ch.insert(pos, node);
                target_len = pos;
            } else {
                let pos = match index {
                    Some(i) if i >= 0 => (i as usize).min(folders.len()),
                    _ => folders.len(),
                };
                folders.insert(pos, node);
                target_len = pos;
            }
            ctx.result = json!({"id": fid, "parent": parent_id, "index": target_len});
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn folder_sort(
    lib: &Path,
    parent_id: Option<&str>,
    order: &[String],
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::folder_sort_managed(lib, None, parent_id, order, force);
    }
    meta_apply(
        lib,
        OP_FOLDER_SORT,
        |meta, ctx| {
            let root_obj = meta
                .as_object_mut()
                .ok_or_else(|| WriteError::BadRequest("metadata.json 不是对象".into()))?;
            if !root_obj.get("folders").is_some_and(|v| v.is_array()) {
                root_obj.insert("folders".into(), json!([]));
            }
            let folders = root_obj.get_mut("folders").unwrap().as_array_mut().unwrap();
            let sibs: &mut Vec<Value> = if let Some(pid) = parent_id.filter(|s| !s.is_empty()) {
                let pnode = get_node_mut(folders, pid)
                    .ok_or_else(|| WriteError::BadRequest(format!("父文件夹不存在：{pid}")))?;
                let pobj = pnode.as_object_mut().unwrap();
                if !pobj.get("children").is_some_and(|v| v.is_array()) {
                    pobj.insert("children".into(), json!([]));
                }
                pobj.get_mut("children").unwrap().as_array_mut().unwrap()
            } else {
                folders
            };
            let before: Vec<String> = sibs
                .iter()
                .filter_map(|n| n.get("id").and_then(|v| v.as_str()).map(str::to_string))
                .collect();
            let rank: HashMap<&str, usize> = order.iter().enumerate().map(|(i, s)| (s.as_str(), i)).collect();
            let fallback = rank.len();
            sibs.sort_by_key(|n| {
                n.get("id")
                    .and_then(|v| v.as_str())
                    .and_then(|id| rank.get(id).copied())
                    .unwrap_or(fallback)
            });
            let after: Vec<String> = sibs
                .iter()
                .filter_map(|n| n.get("id").and_then(|v| v.as_str()).map(str::to_string))
                .collect();
            ctx.result = json!({"before": before, "after": after});
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn folder_set_order_by(
    lib: &Path,
    fid: &str,
    order_by: &str,
    sort_increase: bool,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::folder_set_order_by_managed(lib, None, fid, order_by, sort_increase, force);
    }
    if !FOLDER_ORDER_BY.contains(&order_by) {
        return Err(WriteError::BadRequest(format!("orderBy 只能是 {:?}", FOLDER_ORDER_BY)));
    }
    meta_apply(
        lib,
        OP_FOLDER_ORDER_BY,
        |meta, ctx| {
            let folders = meta
                .as_object_mut()
                .and_then(|o| o.get_mut("folders"))
                .and_then(|v| v.as_array_mut())
                .ok_or_else(|| WriteError::BadRequest(format!("文件夹不存在：{fid}")))?;
            let node = get_node_mut(folders, fid)
                .ok_or_else(|| WriteError::BadRequest(format!("文件夹不存在：{fid}")))?;
            let obj = node.as_object_mut().unwrap();
            obj.insert("orderBy".into(), json!(order_by));
            obj.insert("sortIncrease".into(), json!(sort_increase));
            obj.insert("modificationTime".into(), json!(ctx.time));
            ctx.result = json!({"id": fid, "orderBy": order_by, "sortIncrease": sort_increase});
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}
