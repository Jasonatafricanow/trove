//! Condition tree validation, leaf counting, unsupported property inspection, and human description.

use serde_json::Value;
use std::collections::HashSet;

use crate::spec::{
    canon_prop, is_no_value_method, method_label, option_label, prop_def, MAX_ABS_NUMBER,
    MAX_CONDITIONS, MAX_RULES,
};

#[inline]
pub(crate) fn conditions_roots(conditions: &Value) -> &[Value] {
    match conditions {
        Value::Object(_) => std::slice::from_ref(conditions),
        Value::Array(a) => a.as_slice(),
        _ => &[],
    }
}

pub fn validate_rule(rule: &Value) -> Result<(), String> {
    let Some(obj) = rule.as_object() else {
        return Err("规则必须是对象".into());
    };
    let Some(prop_str) = obj.get("property").and_then(|v| v.as_str()) else {
        return Err(format!("不认识的属性：{}", obj.get("property").unwrap_or(&Value::Null)));
    };
    let Some(d) = prop_def(prop_str) else {
        return Err(format!("不认识的属性：{prop_str}"));
    };
    let method = obj.get("method").and_then(|v| v.as_str()).unwrap_or("");
    if !d.methods.contains(&method) {
        return Err(format!("{} 不支持方法 {method}", d.label));
    }
    if is_no_value_method(method) || d.value_type.is_none() {
        return Ok(());
    }
    let Some(v) = obj.get("value").filter(|x| !x.is_null()) else {
        return Err(format!("{} 需要一个值", d.label));
    };
    match d.value_type.unwrap() {
        "string" => {
            if !v.is_string() {
                return Err(format!("{} 的值必须是字符串", d.label));
            }
        }
        "number_pair" => {
            let nums: Vec<f64> = if let Some(n) = v.as_f64() {
                vec![n]
            } else if let Some(arr) = v.as_array() {
                if arr.is_empty() {
                    return Err(format!("{} 的值必须是数字数组", d.label));
                }
                let mut tmp = Vec::with_capacity(arr.len());
                for x in arr {
                    let Some(f) = (!x.is_boolean()).then(|| x.as_f64()).flatten() else {
                        return Err(format!("{} 的值里出现非数字：{x}", d.label));
                    };
                    tmp.push(f);
                }
                tmp
            } else {
                return Err(format!("{} 的值必须是数字数组", d.label));
            };
            if method == "between" && nums.len() < 2 {
                return Err(format!("{} 的 between 需要两个数字", d.label));
            }
            for f in nums {
                if !f.is_finite() || !(-MAX_ABS_NUMBER..=MAX_ABS_NUMBER).contains(&f) {
                    return Err(format!("{} 的值超出范围：{f}", d.label));
                }
            }
        }
        "string_array" => {
            if !v.as_array().is_some_and(|arr| arr.iter().all(Value::is_string)) {
                return Err(format!("{} 的值必须是字符串数组", d.label));
            }
        }
        _ => {}
    }
    if !d.unit.is_empty() {
        let u = obj
            .get("unit")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .or(d.unit_default)
            .unwrap_or(d.unit[0]);
        if !d.unit.contains(&u) {
            return Err(format!("{} 的单位只能是 {}", d.label, d.unit.join("/")));
        }
    }
    if d.has_custom_extra && v.as_str() == Some("custom") {
        for fname in ["width", "height"] {
            let Some(fv) = obj.get(fname) else {
                return Err("自定义形状需要宽高".into());
            };
            if fv.is_boolean() || fv.as_f64().is_none() {
                return Err(format!("{fname} 必须是数字"));
            }
        }
    }
    Ok(())
}

pub fn validate_conditions(conditions: &Value) -> Result<(), String> {
    let arr = conditions_roots(conditions);
    if arr.is_empty() {
        return Err("条件不能为空".into());
    }
    if arr.len() > MAX_CONDITIONS {
        return Err(format!("条件最多 {MAX_CONDITIONS} 组"));
    }

    fn walk(cond: &Value, depth: usize) -> Result<(), String> {
        if depth > 8 {
            return Err("嵌套层级太深（最多 8 层）".into());
        }
        let Some(obj) = cond.as_object() else {
            return Err("条件必须是对象".into());
        };
        let Some(rules) = obj.get("rules").and_then(|v| v.as_array()) else {
            return Err("条件里至少要有一条规则".into());
        };
        if rules.is_empty() {
            return Err("条件里至少要有一条规则".into());
        }
        if rules.len() > MAX_RULES {
            return Err(format!("每组最多 {MAX_RULES} 条规则"));
        }
        if !matches!(obj.get("match").and_then(|v| v.as_str()), Some("AND" | "OR")) {
            return Err("match 只能是 \"AND\" 或 \"OR\"".into());
        }
        if let Some(bv) = obj.get("boolean") {
            if !matches!(bv.as_str(), Some("TRUE" | "FALSE")) {
                return Err("boolean 只能是 \"TRUE\" 或 \"FALSE\"".into());
            }
        }
        for r in rules {
            if r.as_object().is_some_and(|o| o.contains_key("rules")) {
                walk(r, depth + 1)?;
            } else {
                validate_rule(r)?;
            }
        }
        Ok(())
    }

    arr.iter().try_for_each(|c| walk(c, 0))
}

pub fn count_rules(conditions: &Value) -> usize {
    fn count_node(node: &Value) -> usize {
        node.get("rules")
            .and_then(|v| v.as_array())
            .map_or(0, |rules| {
                rules
                    .iter()
                    .map(|r| if r.get("rules").is_some() { count_node(r) } else { 1 })
                    .sum()
            })
    }
    conditions_roots(conditions).iter().map(count_node).sum()
}

pub fn unsupported_properties(conditions: &Value) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    fn walk(node: &Value, seen: &mut HashSet<String>, out: &mut Vec<String>) {
        if let Some(rules) = node.get("rules").and_then(|v| v.as_array()) {
            for r in rules {
                if r.get("rules").is_some() {
                    walk(r, seen, out);
                } else if let Some(p) = r.get("property").and_then(|v| v.as_str()) {
                    let cp = canon_prop(p);
                    if prop_def(cp).is_some_and(|d| d.unsupported) && seen.insert(cp.to_string()) {
                        out.push(cp.to_string());
                    }
                }
            }
        }
    }
    for c in conditions_roots(conditions) {
        walk(c, &mut seen, &mut out);
    }
    out
}

pub fn describe_conditions(conditions: &Value) -> String {
    fn desc_rule(r: &Value) -> String {
        let prop = r.get("property").and_then(|v| v.as_str()).unwrap_or("");
        let method = r.get("method").and_then(|v| v.as_str()).unwrap_or("");
        let label = prop_def(prop).map_or(prop, |d| d.label);
        let m_lbl = method_label(method);
        let m_str = if m_lbl.is_empty() { method } else { m_lbl };
        if is_no_value_method(method) {
            return format!("{label} {m_str}");
        }
        let val_str = match r.get("value") {
            Some(Value::String(s)) => option_label(canon_prop(prop), s),
            Some(Value::Array(a)) => a
                .iter()
                .map(|x| x.to_string().trim_matches('"').to_string())
                .collect::<Vec<_>>()
                .join("~"),
            Some(v) => v.to_string(),
            None => String::new(),
        };
        let unit = r.get("unit").and_then(|v| v.as_str()).unwrap_or("");
        format!("{label} {m_str} {val_str}{unit}")
    }
    fn desc_cond(c: &Value) -> String {
        let Some(rules) = c.get("rules").and_then(|v| v.as_array()) else {
            return String::new();
        };
        let joiner = if c.get("match").and_then(|v| v.as_str()) == Some("OR") { " 或 " } else { " 且 " };
        let inner = rules
            .iter()
            .map(|r| if r.get("rules").is_some() { format!("({})", desc_cond(r)) } else { desc_rule(r) })
            .collect::<Vec<_>>()
            .join(joiner);
        if c.get("boolean").and_then(|v| v.as_str()) == Some("FALSE") {
            format!("非({inner})")
        } else {
            inner
        }
    }
    conditions_roots(conditions)
        .iter()
        .map(desc_cond)
        .collect::<Vec<_>>()
        .join(" 且 ")
}
