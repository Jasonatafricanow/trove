//! Saved filters (`saved-filters.json`) aligned with `src/eagle_savedfilter.py`.

use serde_json::{json, Value};
use std::collections::HashSet;
use std::path::{Path, PathBuf};
use trove_conditions::validate_conditions;

use crate::atomic::{atomic_write_json, jload, new_id, ts_name, WResult, WriteError};
use crate::journal::{acquire_write_lock, ensure_writable, Journal};
use crate::meta_tx::{
    op_result, OP_SAVEDFILTER_CREATE, OP_SAVEDFILTER_DELETE, OP_SAVEDFILTER_UPDATE,
};

pub const SAVED_FILE: &str = "saved-filters.json";
pub const MAX_FILTERS: usize = 200;
pub const MAX_NAME: usize = 60;
pub const MAX_LIST_VALUES: usize = 50;

#[inline]
fn is_yyyy_mm_dd(s: &str) -> bool {
    let b = s.as_bytes();
    b.len() == 10
        && b[0..4].iter().all(u8::is_ascii_digit)
        && b[4] == b'-'
        && b[5..7].iter().all(u8::is_ascii_digit)
        && b[7] == b'-'
        && b[8..10].iter().all(u8::is_ascii_digit)
}

pub fn savedfilter_path(lib: &Path) -> PathBuf {
    lib.join(SAVED_FILE)
}

fn empty_ex() -> Value {
    json!({
        "tag": Value::Null,
        "folder": Value::Null,
        "ext": Value::Null,
        "star": Value::Null,
        "colors": [],
        "shapes": [],
        "people": [],
    })
}

fn empty_rule() -> Value {
    json!({
        "q": "",
        "f": { "colors": [], "shapes": [], "star": Value::Null, "adv": {} },
        "ex": empty_ex(),
        "conditions": Value::Null,
    })
}

fn clean_list(v: &Value, what: &str, strict: bool) -> WResult<Vec<Value>> {
    let Some(arr) = v.as_array() else {
        return Ok(Vec::new());
    };
    let mut vals: Vec<Value> = arr
        .iter()
        .filter_map(|x| {
            if x.is_boolean() {
                None
            } else if let Some(s) = x.as_str() {
                Some(Value::String(s.to_string()))
            } else if x.is_number() {
                Some(Value::String(x.to_string()))
            } else {
                None
            }
        })
        .collect();
    if vals.len() > MAX_LIST_VALUES {
        if strict {
            return Err(WriteError::BadRequest(format!("{what} 最多 {MAX_LIST_VALUES} 项")));
        }
        vals.truncate(MAX_LIST_VALUES);
    }
    Ok(vals)
}

fn coerce_rule(rule: &Value, strict: bool) -> WResult<Option<Value>> {
    let Some(robj) = rule.as_object() else {
        if strict {
            return Err(WriteError::BadRequest("已存筛选的 rule 必须是对象".into()));
        }
        return Ok(None);
    };
    let mut out = empty_rule();
    let q = robj
        .get("q")
        .and_then(|v| v.as_str())
        .or_else(|| robj.get("keyword").and_then(|v| v.as_str()))
        .unwrap_or("")
        .trim()
        .to_string();
    out["q"] = Value::String(q);

    if let Some(f) = robj.get("f").and_then(|v| v.as_object()) {
        for k in ["colors", "shapes"] {
            if let Some(v) = f.get(k) {
                out["f"][k] = Value::Array(clean_list(v, &format!("f.{k}"), strict)?);
            }
        }
        if let Some(st) = f.get("star").filter(|v| !v.is_boolean()).and_then(|v| v.as_f64()) {
            if (0.0..=5.0).contains(&st) {
                out["f"]["star"] = json!(st as i64);
            }
        }
        if let Some(adv) = f.get("adv").and_then(|v| v.as_object()) {
            for k in ["wMin", "hMin", "pxMin", "sizeMin", "sizeMax"] {
                if let Some(n) = adv.get(k).filter(|v| !v.is_boolean()).and_then(|v| v.as_f64()) {
                    if n > 0.0 && n.is_finite() {
                        out["f"]["adv"][k] = json!(n);
                    }
                }
            }
            for k in ["dateFrom", "dateTo"] {
                if let Some(s) = adv.get(k).and_then(|v| v.as_str()) {
                    let st = s.trim();
                    if is_yyyy_mm_dd(st) {
                        out["f"]["adv"][k] = Value::String(st.to_string());
                    }
                }
            }
        }
    }

    if let Some(ex) = robj.get("ex").and_then(|v| v.as_object()) {
        for k in ["tag", "folder", "ext"] {
            if let Some(s) = ex.get(k).and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                out["ex"][k] = Value::String(s.to_string());
            }
        }
        if let Some(st) = ex.get("star").filter(|v| !v.is_boolean()).and_then(|v| v.as_f64()) {
            if (0.0..=5.0).contains(&st) {
                out["ex"]["star"] = json!(st as i64);
            }
        }
        for k in ["colors", "shapes", "people"] {
            if let Some(v) = ex.get(k) {
                out["ex"][k] = Value::Array(clean_list(v, &format!("ex.{k}"), strict)?);
            }
        }
    }

    if let Some(conds) = robj.get("conditions").filter(|v| !v.is_null()) {
        let arr_conds = if conds.is_object() {
            json!([conds])
        } else {
            conds.clone()
        };
        if !arr_conds.as_array().is_some_and(|a| a.is_empty()) {
            match validate_conditions(&arr_conds) {
                Ok(()) => out["conditions"] = arr_conds,
                Err(e) if strict => {
                    return Err(WriteError::BadRequest(format!("已存筛选条件非法：{e}")));
                }
                Err(_) => {}
            }
        }
    }
    Ok(Some(out))
}

fn rule_is_empty(rule: &Value) -> bool {
    let q_ok = rule.get("q").and_then(|v| v.as_str()).is_some_and(|s| !s.is_empty());
    let c_ok = rule.get("conditions").is_some_and(|v| !v.is_null());
    let f = rule.get("f");
    let f_colors = f.and_then(|x| x.get("colors")).and_then(|v| v.as_array()).is_some_and(|a| !a.is_empty());
    let f_shapes = f.and_then(|x| x.get("shapes")).and_then(|v| v.as_array()).is_some_and(|a| !a.is_empty());
    let f_star = f.and_then(|x| x.get("star")).is_some_and(|v| !v.is_null());
    let f_adv = f.and_then(|x| x.get("adv")).and_then(|v| v.as_object()).is_some_and(|o| !o.is_empty());
    let ex = rule.get("ex");
    let ex_text = ["tag", "folder", "ext"]
        .iter()
        .any(|k| ex.and_then(|x| x.get(*k)).is_some_and(|v| !v.is_null()));
    let ex_star = ex.and_then(|x| x.get("star")).is_some_and(|v| !v.is_null());
    let ex_lists = ["colors", "shapes", "people"]
        .iter()
        .any(|k| ex.and_then(|x| x.get(*k)).and_then(|v| v.as_array()).is_some_and(|a| !a.is_empty()));
    !(q_ok || c_ok || f_colors || f_shapes || f_star || f_adv || ex_text || ex_star || ex_lists)
}

fn read_raw(lib: &Path, for_write: bool) -> WResult<(Vec<Value>, Vec<(usize, String, String, Value)>)> {
    let p = savedfilter_path(lib);
    if !p.is_file() {
        return Ok((Vec::new(), Vec::new()));
    }
    let data = match jload(&p) {
        Ok(d) => d,
        Err(e) if for_write => {
            return Err(WriteError::BadRequest(format!("{SAVED_FILE} 不是合法 JSON（{e}）；先修好它再保存，本次不写盘")));
        }
        Err(_) => return Ok((Vec::new(), Vec::new())),
    };
    let Some(arr) = data.as_array() else {
        return Ok((Vec::new(), Vec::new()));
    };
    let raw = arr.clone();
    let mut items = Vec::new();
    for (i, e) in raw.iter().enumerate() {
        let Some(obj) = e.as_object() else { continue };
        let fid = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("legacy-{i}"));
        let name = obj
            .get("name")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().to_string())
            .unwrap_or_default();
        let rule = obj
            .get("rule")
            .filter(|v| v.is_object())
            .cloned()
            .unwrap_or_else(|| json!({}));
        items.push((i, fid, name, rule));
    }
    Ok((raw, items))
}

pub fn list_saved_filters(lib: &Path) -> Vec<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::savedfilter_list_managed(lib);
    }
    let Ok((_, items)) = read_raw(lib, false) else {
        return Vec::new();
    };
    items
        .into_iter()
        .map(|(_, fid, name, rule)| {
            let coerced = coerce_rule(&rule, false).ok().flatten().unwrap_or_else(empty_rule);
            let legacy = fid.starts_with("legacy-");
            json!({
                "id": fid,
                "name": name,
                "rule": coerced,
                "legacy": legacy,
            })
        })
        .collect()
}

fn check_name(name: &str) -> WResult<String> {
    let n = name.trim();
    if n.is_empty() {
        return Err(WriteError::BadRequest("已存筛选名不能为空".into()));
    }
    if n.chars().count() > MAX_NAME {
        return Err(WriteError::BadRequest(format!("已存筛选名最多 {MAX_NAME} 个字符")));
    }
    Ok(n.to_string())
}

fn commit(lib: &Path, raw: &[Value], op: &str, journal_dir: Option<&Path>) -> WResult<(Vec<String>, String)> {
    let p = savedfilter_path(lib);
    let jdir = journal_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| lib.parent().unwrap_or(lib).join("m2-journal"));
    std::fs::create_dir_all(&jdir).map_err(|e| WriteError::Io(format!("mkdir journal: {e}")))?;
    let mut journal = Journal::new(jdir.join(format!("{}-{op}.json", ts_name())));
    journal.backup(&p, lib)?;
    let touched = vec![SAVED_FILE.to_string()];
    journal.save_with_state(lib, op, &touched, "pending")?;
    atomic_write_json(&Value::Array(raw.to_vec()), &p)?;
    let jp = journal.save(lib, op, &touched)?;
    Ok((touched, jp.to_string_lossy().into_owned()))
}

pub fn savedfilter_create(
    lib: &Path,
    name: &str,
    rule: &Value,
    journal_dir: Option<&Path>,
    force: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        let nm = check_name(name)?;
        let norm = coerce_rule(rule, true)?.unwrap_or_else(empty_rule);
        if rule_is_empty(&norm) {
            return Err(WriteError::BadRequest(
                "当前没有可保存的筛选（关键词 / 筛选 chip / 条件树至少要有一个）".into(),
            ));
        }
        return crate::store_ops::savedfilter_create_managed(lib, None, &nm, &norm, force);
    }
    let lib = std::fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable(&lib, force)?;
    let _write_lock = acquire_write_lock(&lib)?;
    let nm = check_name(name)?;
    let norm = coerce_rule(rule, true)?.unwrap_or_else(empty_rule);
    if rule_is_empty(&norm) {
        return Err(WriteError::BadRequest("当前没有可保存的筛选（关键词 / 筛选 chip / 条件树至少要有一个）".into()));
    }
    let (mut raw, items) = read_raw(&lib, true)?;
    if items.len() >= MAX_FILTERS {
        return Err(WriteError::BadRequest(format!("已存筛选最多 {MAX_FILTERS} 条")));
    }
    let used: HashSet<String> = items.iter().map(|x| x.1.clone()).collect();
    let fid = new_id(&used);
    raw.push(json!({"id": fid, "name": nm, "rule": norm}));
    let (touched, jp) = commit(&lib, &raw, OP_SAVEDFILTER_CREATE, journal_dir)?;
    Ok(op_result(
        1,
        Some(jp),
        touched,
        vec![],
        vec![fid.clone()],
        json!({"id": fid, "name": nm, "count": raw.len()}),
    ))
}

pub fn savedfilter_update(
    lib: &Path,
    fid: &str,
    patch: &Value,
    journal_dir: Option<&Path>,
    force: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        let Some(pobj) = patch.as_object() else {
            return Err(WriteError::BadRequest("patch 必须是对象".into()));
        };
        let fid = fid.trim();
        let new_name = match pobj.get("name").and_then(|v| v.as_str()) {
            Some(nm) => Some(check_name(nm)?),
            None => None,
        };
        let new_rule = match pobj.get("rule").filter(|v| !v.is_null()) {
            Some(rv) => {
                let norm = coerce_rule(rv, true)?.unwrap_or_else(empty_rule);
                if rule_is_empty(&norm) {
                    return Err(WriteError::BadRequest(
                        "当前没有可保存的筛选（关键词 / 筛选 chip / 条件树至少要有一个）".into(),
                    ));
                }
                Some(norm)
            }
            None => None,
        };
        return crate::store_ops::savedfilter_update_managed(
            lib, None, fid, new_name, new_rule, force,
        );
    }
    let lib = std::fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable(&lib, force)?;
    let _write_lock = acquire_write_lock(&lib)?;
    let Some(pobj) = patch.as_object() else {
        return Err(WriteError::BadRequest("patch 必须是对象".into()));
    };
    let fid = fid.trim();
    let (mut raw, items) = read_raw(&lib, true)?;
    let Some(&(idx, _, ref cur_name, ref cur_rule)) = items.iter().find(|x| x.1 == fid) else {
        return Err(WriteError::BadRequest(format!("已存筛选不存在：{fid}")));
    };
    let mut final_name = cur_name.clone();
    let mut changed = false;
    if let Some(nm) = pobj.get("name").and_then(|v| v.as_str()) {
        let checked = check_name(nm)?;
        if &checked != cur_name {
            raw[idx]["name"] = Value::String(checked.clone());
            final_name = checked;
            changed = true;
        }
    }
    if let Some(rv) = pobj.get("rule").filter(|v| !v.is_null()) {
        let norm = coerce_rule(rv, true)?.unwrap_or_else(empty_rule);
        if rule_is_empty(&norm) {
            return Err(WriteError::BadRequest("当前没有可保存的筛选（关键词 / 筛选 chip / 条件树至少要有一个）".into()));
        }
        if &norm != cur_rule {
            raw[idx]["rule"] = norm;
            changed = true;
        }
    }
    if raw[idx].get("id").and_then(|v| v.as_str()).map(str::trim).unwrap_or("") != fid {
        raw[idx]["id"] = Value::String(fid.to_string());
        changed = true;
    }
    if !changed {
        return Ok(op_result(
            0,
            None,
            vec![],
            vec!["没有字段变化，未写盘".into()],
            vec![fid.to_string()],
            json!({"id": fid, "name": final_name}),
        ));
    }
    let (touched, jp) = commit(&lib, &raw, OP_SAVEDFILTER_UPDATE, journal_dir)?;
    Ok(op_result(
        1,
        Some(jp),
        touched,
        vec![],
        vec![fid.to_string()],
        json!({"id": fid, "name": final_name}),
    ))
}

pub fn savedfilter_delete(
    lib: &Path,
    fid: &str,
    journal_dir: Option<&Path>,
    force: bool,
) -> WResult<Value> {
    if crate::store_ops::is_managed_v1(lib) {
        return crate::store_ops::savedfilter_delete_managed(lib, None, fid.trim(), force);
    }
    let lib = std::fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable(&lib, force)?;
    let _write_lock = acquire_write_lock(&lib)?;
    let fid = fid.trim();
    let (mut raw, items) = read_raw(&lib, true)?;
    let Some(&(idx, _, ref cur_name, _)) = items.iter().find(|x| x.1 == fid) else {
        return Err(WriteError::BadRequest(format!("已存筛选不存在：{fid}")));
    };
    let nm = cur_name.clone();
    raw.remove(idx);
    let (touched, jp) = commit(&lib, &raw, OP_SAVEDFILTER_DELETE, journal_dir)?;
    Ok(op_result(
        1,
        Some(jp),
        touched,
        vec![],
        vec![fid.to_string()],
        json!({"id": fid, "name": nm}),
    ))
}
