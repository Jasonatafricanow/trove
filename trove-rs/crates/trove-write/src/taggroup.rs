//! Tag groups (`tagsGroups` in root `metadata.json`) aligned with `src/eagle_taggroup.py`.

use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::path::Path;
use trove_core::library::normalize_tag_groups;

use crate::atomic::{jload, new_id, WResult, WriteError};
use crate::meta_tx::{
    meta_apply, OP_TAGGROUP_CREATE, OP_TAGGROUP_DELETE, OP_TAGGROUP_UPDATE,
};

const MAX_NAME: usize = 60;
const MAX_TAGS: usize = 200;

pub(crate) fn clean_name(name: &str) -> WResult<String> {
    let n = name.trim();
    if n.is_empty() {
        return Err(WriteError::BadRequest("分组名不能为空".into()));
    }
    if n.chars().count() > MAX_NAME {
        return Err(WriteError::BadRequest(format!("分组名太长（最多 {MAX_NAME} 字）")));
    }
    Ok(n.to_string())
}

pub(crate) fn clean_tags(tags: Option<&Value>) -> WResult<Vec<String>> {
    let Some(tval) = tags.filter(|v| !v.is_null()) else {
        return Ok(Vec::new());
    };
    let arr: Vec<String> = match tval {
        Value::String(s) => vec![s.clone()],
        Value::Array(a) => a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect(),
        _ => return Err(WriteError::BadRequest("tags 必须是标签名数组".into())),
    };
    let mut out = Vec::new();
    let mut seen = HashSet::new();
    for t in arr {
        let s = t.trim();
        if s.is_empty() {
            continue;
        }
        if seen.insert(s.to_lowercase()) {
            out.push(s.to_string());
        }
    }
    if out.len() > MAX_TAGS {
        return Err(WriteError::BadRequest(format!("一个分组最多 {MAX_TAGS} 个标签")));
    }
    Ok(out)
}

pub fn taggroup_list(lib: &Path) -> Vec<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::taggroup_list_managed(lib);
    }
    let Ok(meta) = jload(&lib.join("metadata.json")) else {
        return Vec::new();
    };
    normalize_tag_groups(meta.get("tagsGroups"))
}

pub fn taggroup_create(
    lib: &Path,
    name: &str,
    tags: Option<&Value>,
    color: Option<&str>,
    description: Option<&str>,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    let nm = clean_name(name)?;
    let tnames = clean_tags(tags)?;
    let col = color.unwrap_or("").trim().to_string();
    let desc = description.unwrap_or("").trim().to_string();
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::taggroup_create_managed(
            lib,
            None,
            &nm,
            &tnames,
            (!col.is_empty()).then_some(col.as_str()),
            (!desc.is_empty()).then_some(desc.as_str()),
            force,
        );
    }

    meta_apply(
        lib,
        OP_TAGGROUP_CREATE,
        |meta, ctx| {
            let root = meta
                .as_object_mut()
                .ok_or_else(|| WriteError::BadRequest("metadata.json 不是对象".into()))?;
            if !root.get("tagsGroups").is_some_and(|v| v.is_array()) {
                root.insert("tagsGroups".into(), json!([]));
            }
            let arr = root.get_mut("tagsGroups").unwrap().as_array_mut().unwrap();
            let used: HashSet<String> = arr
                .iter()
                .filter_map(|g| g.get("id").and_then(|v| v.as_str()).map(str::to_string))
                .collect();
            let gid = new_id(&used);
            let mut node = Map::new();
            node.insert("id".into(), json!(gid));
            node.insert("name".into(), json!(nm));
            node.insert("tags".into(), json!(tnames));
            if !col.is_empty() {
                node.insert("color".into(), json!(col));
            }
            if !desc.is_empty() {
                node.insert("description".into(), json!(desc));
            }
            arr.push(Value::Object(node));
            ctx.result = json!({
                "id": gid,
                "name": nm,
                "color": col,
                "description": desc,
                "tags": tnames.len(),
                "tagNames": tnames,
            });
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn taggroup_update(
    lib: &Path,
    gid: &str,
    patch: &Value,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    let gid = gid.trim();
    if gid.is_empty() {
        return Err(WriteError::BadRequest("缺少分组 id".into()));
    }
    let pobj = patch.as_object().cloned().unwrap_or_default();
    let new_name = match pobj.get("name").filter(|v| !v.is_null()) {
        Some(v) => Some(clean_name(v.as_str().unwrap_or(""))?),
        None => None,
    };
    let new_tags = match pobj.get("tags").filter(|v| !v.is_null()) {
        Some(v) => Some(clean_tags(Some(v))?),
        None => None,
    };
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::taggroup_update_managed(
            lib, None, gid, new_name, new_tags, &pobj, force,
        );
    }

    meta_apply(
        lib,
        OP_TAGGROUP_UPDATE,
        |meta, ctx| {
            let arr = meta
                .as_object_mut()
                .and_then(|o| o.get_mut("tagsGroups"))
                .and_then(|v| v.as_array_mut())
                .ok_or_else(|| WriteError::BadRequest(format!("分组不存在：{gid}")))?;
            let node = arr
                .iter_mut()
                .find(|g| g.get("id").and_then(|v| v.as_str()) == Some(gid))
                .ok_or_else(|| WriteError::BadRequest(format!("分组不存在：{gid}")))?;
            let obj = node.as_object_mut().unwrap();
            if let Some(ref nn) = new_name {
                obj.insert("name".into(), json!(nn));
            }
            if let Some(ref nt) = new_tags {
                obj.insert("tags".into(), json!(nt));
            }
            for k in ["color", "description"] {
                if let Some(val) = pobj.get(k).filter(|v| !v.is_null()) {
                    let s = val.as_str().unwrap_or("").trim();
                    if s.is_empty() {
                        obj.remove(k);
                    } else {
                        obj.insert(k.into(), json!(s));
                    }
                }
            }
            let tag_names: Vec<String> = obj
                .get("tags")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|t| t.as_str().map(str::to_string)).collect())
                .unwrap_or_default();
            ctx.result = json!({
                "id": gid,
                "name": obj.get("name").cloned().unwrap_or(Value::Null),
                "color": obj.get("color").and_then(|v| v.as_str()).unwrap_or(""),
                "description": obj.get("description").and_then(|v| v.as_str()).unwrap_or(""),
                "tags": tag_names.len(),
                "tagNames": tag_names,
            });
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn taggroup_delete(
    lib: &Path,
    gid: &str,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    let gid = gid.trim();
    if gid.is_empty() {
        return Err(WriteError::BadRequest("缺少分组 id".into()));
    }
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::taggroup_delete_managed(lib, None, gid, force);
    }
    meta_apply(
        lib,
        OP_TAGGROUP_DELETE,
        |meta, ctx| {
            let arr = meta
                .as_object_mut()
                .and_then(|o| o.get_mut("tagsGroups"))
                .and_then(|v| v.as_array_mut())
                .ok_or_else(|| WriteError::BadRequest(format!("分组不存在：{gid}")))?;
            let pos = arr
                .iter()
                .position(|g| g.get("id").and_then(|v| v.as_str()) == Some(gid))
                .ok_or_else(|| WriteError::BadRequest(format!("分组不存在：{gid}")))?;
            let node = arr.remove(pos);
            let tags: Vec<String> = node
                .get("tags")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter_map(|t| t.as_str().map(str::to_string)).collect())
                .unwrap_or_default();
            ctx.result = json!({
                "id": gid,
                "name": node.get("name").cloned().unwrap_or(Value::Null),
                "tags": tags,
            });
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}
