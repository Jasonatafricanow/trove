//! Smart folder CRUD with pre-write conditions DSL validation — aligned with `src/eagle_smartfolder.py`.

use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::Path;
use trove_conditions::validate_conditions;

use crate::atomic::{new_id, WResult, WriteError};
use crate::meta_tx::{
    meta_apply, OP_SMARTFOLDER_CREATE, OP_SMARTFOLDER_DELETE, OP_SMARTFOLDER_UPDATE,
};

pub fn validate_conditions_or_err(conditions: &Value, label: &str) -> WResult<()> {
    validate_conditions(conditions).map_err(|e| WriteError::BadRequest(format!("{label}条件非法：{e}")))
}

fn clean_name(name: &str) -> WResult<String> {
    let n = name.trim();
    if n.is_empty() {
        return Err(WriteError::BadRequest("智能文件夹名不能为空".into()));
    }
    if n.chars().count() > 60 {
        return Err(WriteError::BadRequest("智能文件夹名不能超过 60 字".into()));
    }
    Ok(n.to_string())
}

pub fn smartfolder_create(
    lib: &Path,
    name: &str,
    conditions: &Value,
    icon: &str,
    icon_color: &str,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::smartfolder_create_managed(
            lib, None, name, conditions, icon, icon_color, force,
        );
    }
    let nm = clean_name(name)?;
    let empty_arr = conditions.as_array().is_some_and(|a| a.is_empty()) || conditions.is_null();
    if empty_arr {
        return Err(WriteError::BadRequest("至少要有一个条件".into()));
    }
    validate_conditions_or_err(conditions, "智能文件夹")?;
    let cond_arr = if conditions.is_object() {
        json!([conditions])
    } else {
        conditions.clone()
    };
    let count = cond_arr.as_array().map(|a| a.len()).unwrap_or(0);

    meta_apply(
        lib,
        OP_SMARTFOLDER_CREATE,
        |meta, ctx| {
            let root = meta
                .as_object_mut()
                .ok_or_else(|| WriteError::BadRequest("metadata.json 不是对象".into()))?;
            if !root.get("smartFolders").is_some_and(|v| v.is_array()) {
                root.insert("smartFolders".into(), json!([]));
            }
            let arr = root.get_mut("smartFolders").unwrap().as_array_mut().unwrap();
            let used: HashSet<String> = arr
                .iter()
                .filter_map(|s| s.get("id").and_then(|v| v.as_str()).map(str::to_string))
                .collect();
            let sid = new_id(&used);
            arr.push(json!({
                "id": sid,
                "icon": icon,
                "iconColor": icon_color,
                "name": nm,
                "description": "",
                "modificationTime": ctx.time,
                "conditions": cond_arr,
                "children": [],
            }));
            ctx.result = json!({"id": sid, "name": nm, "count": count});
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn smartfolder_update(
    lib: &Path,
    sfid: &str,
    patch: &Value,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::smartfolder_update_managed(lib, None, sfid, patch, force);
    }
    let mut p = patch.as_object().cloned().unwrap_or_default();
    if !p.contains_key("iconColor") {
        if let Some(v) = p.get("icon_color").cloned() {
            p.insert("iconColor".into(), v);
        }
    }
    if let Some(nv) = p.get("name").and_then(|v| v.as_str()) {
        p.insert("name".into(), json!(clean_name(nv)?));
    }
    if let Some(cv) = p.get("conditions").filter(|v| !v.is_null()).cloned() {
        validate_conditions_or_err(&cv, "智能文件夹")?;
        if cv.is_object() {
            p.insert("conditions".into(), json!([cv]));
        }
    }

    meta_apply(
        lib,
        OP_SMARTFOLDER_UPDATE,
        |meta, ctx| {
            let arr = meta
                .as_object_mut()
                .and_then(|o| o.get_mut("smartFolders"))
                .and_then(|v| v.as_array_mut())
                .ok_or_else(|| WriteError::BadRequest(format!("智能文件夹不存在：{sfid}")))?;
            let node = arr
                .iter_mut()
                .find(|s| s.get("id").and_then(|v| v.as_str()) == Some(sfid))
                .ok_or_else(|| WriteError::BadRequest(format!("智能文件夹不存在：{sfid}")))?;
            let obj = node.as_object_mut().unwrap();
            let mut changed = false;
            for k in ["name", "icon", "iconColor", "description", "conditions"] {
                if let Some(v) = p.get(k).filter(|v| !v.is_null()) {
                    if obj.get(k) != Some(v) {
                        obj.insert(k.into(), v.clone());
                        changed = true;
                    }
                }
            }
            if changed {
                obj.insert("modificationTime".into(), json!(ctx.time));
            }
            ctx.result = json!({
                "id": sfid,
                "name": obj.get("name").cloned().unwrap_or(Value::Null),
            });
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}

pub fn smartfolder_delete(
    lib: &Path,
    sfid: &str,
    journal_dir: Option<&Path>,
    force: bool,
    emulate_backup: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::smartfolder_delete_managed(lib, None, sfid, force);
    }
    meta_apply(
        lib,
        OP_SMARTFOLDER_DELETE,
        |meta, ctx| {
            let arr = meta
                .as_object_mut()
                .and_then(|o| o.get_mut("smartFolders"))
                .and_then(|v| v.as_array_mut())
                .ok_or_else(|| WriteError::BadRequest(format!("智能文件夹不存在：{sfid}")))?;
            let pos = arr
                .iter()
                .position(|s| s.get("id").and_then(|v| v.as_str()) == Some(sfid))
                .ok_or_else(|| WriteError::BadRequest(format!("智能文件夹不存在：{sfid}")))?;
            let node = arr.remove(pos);
            ctx.result = json!({
                "id": sfid,
                "name": node.get("name").cloned().unwrap_or(Value::Null),
            });
            Ok(())
        },
        journal_dir,
        force,
        emulate_backup,
    )
}
