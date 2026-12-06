//! Grouping across 10 dimensions (`group_row_positions`, `group_items`, `group_counts`),
//! matching `src/eagle_group.py`.

use chrono::{Datelike, Duration, NaiveDate};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::{HashMap, HashSet};
use trove_types::{
    color_bucket_idx, color_bucket_label, day_start_ms, format_idx_lower, local_date_of, shape_idx,
    shape_label, today_local, AssetDomain, AssetRepresentation, AssetSubtype, ASSET_DOMAIN_ORDER,
    COLOR_BUCKETS, FORMAT_ORDER, FORMAT_ORDER_LEN, SHAPE_BUCKETS,
};

use crate::record::ItemRecord;

pub const GROUP_KEYS: &[(&str, &str, bool)] = &[
    ("folder", "文件夹", true),
    ("tag", "标签", true),
    ("person", "人物", true),
    ("rating", "评分", false),
    ("color", "颜色", false),
    ("format", "格式", false),
    ("shape", "形状", false),
    ("date", "添加日期", false),
    ("size", "文件大小", false),
    ("resolution", "分辨率", false),
    ("domain", "资产域", false),
    ("representation", "资产形态", false),
    ("subtype", "资产子类", false),
];

const MB: f64 = 1024.0 * 1024.0;
const MP: f64 = 1_000_000.0;

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct GroupBucket {
    pub key: String,
    pub label: String,
    pub count: usize,
    pub ids: Vec<String>,
}

pub fn describe_key(key: &str) -> &str {
    GROUP_KEYS
        .iter()
        .find(|&&(k, _, _)| k == key)
        .map(|&(_, label, _)| label)
        .unwrap_or(key)
}

pub fn group_keys_meta() -> Vec<Value> {
    GROUP_KEYS
        .iter()
        .map(|&(k, lab, multi)| {
            serde_json::json!({
                "key": k,
                "label": lab,
                "multi": multi,
            })
        })
        .collect()
}

#[inline]
fn rating_key(m: &ItemRecord) -> usize {
    m.star.unwrap_or(0).clamp(0, 5) as usize
}

#[inline]
fn size_idx(m: &ItemRecord) -> usize {
    let b = m.size.unwrap_or(0) as f64;
    if b <= 0.0 {
        return 0;
    }
    let mb = b / MB;
    if mb < 1.0 {
        1
    } else if mb < 5.0 {
        2
    } else if mb < 20.0 {
        3
    } else if mb < 100.0 {
        4
    } else {
        5
    }
}

#[inline]
fn res_idx(m: &ItemRecord) -> usize {
    let px = m.px;
    if px <= 0.0 {
        return 0;
    }
    let mp = px / MP;
    if mp < 1.0 {
        1
    } else if mp < 4.0 {
        2
    } else if mp < 12.0 {
        3
    } else if mp < 30.0 {
        4
    } else {
        5
    }
}

#[inline]
fn day_start_ms_f(d: NaiveDate) -> f64 {
    day_start_ms(d).unwrap_or(0) as f64
}

struct DateCutoffs {
    t0: f64,
    t1: f64,
    t6: f64,
    t29: f64,
    t89: f64,
    t364: f64,
}

impl DateCutoffs {
    fn now() -> Self {
        let r = today_local();
        Self {
            t0: day_start_ms_f(r),
            t1: day_start_ms_f(r - Duration::days(1)),
            t6: day_start_ms_f(r - Duration::days(6)),
            t29: day_start_ms_f(r - Duration::days(29)),
            t89: day_start_ms_f(r - Duration::days(89)),
            t364: day_start_ms_f(r - Duration::days(364)),
        }
    }

    #[inline]
    fn classify(&self, btime: Option<i64>) -> DateClass {
        let Some(raw) = btime else {
            return DateClass::Unknown;
        };
        let ms = raw as f64;
        if ms <= 0.0 {
            return DateClass::Unknown;
        }
        if ms >= self.t0 {
            DateClass::Fixed(0)
        } else if ms >= self.t1 {
            DateClass::Fixed(1)
        } else if ms >= self.t6 {
            DateClass::Fixed(2)
        } else if ms >= self.t29 {
            DateClass::Fixed(3)
        } else if ms >= self.t89 {
            DateClass::Fixed(4)
        } else if ms >= self.t364 {
            DateClass::Fixed(5)
        } else if let Some(d0) = local_date_of(ms) {
            DateClass::Year(d0.year())
        } else {
            DateClass::Unknown
        }
    }
}

enum DateClass {
    Fixed(usize),
    Year(i32),
    Unknown,
}

const DATE_FIXED: &[(&str, &str)] = &[
    ("today", "今天"),
    ("yesterday", "昨天"),
    ("week", "最近 7 天"),
    ("month", "最近 30 天"),
    ("quarter", "最近 90 天"),
    ("year", "最近一年"),
];

const SIZE_ORDER: &[(&str, &str)] = &[
    ("s0", "空"),
    ("s1", "小于 1 MB"),
    ("s2", "1 – 5 MB"),
    ("s3", "5 – 20 MB"),
    ("s4", "20 – 100 MB"),
    ("s5", "100 MB 以上"),
];

const RES_ORDER: &[(&str, &str)] = &[
    ("r0", "未知"),
    ("r1", "小于 1 MP"),
    ("r2", "1 – 4 MP"),
    ("r3", "4 – 12 MP"),
    ("r4", "12 – 30 MP"),
    ("r5", "30 MP 以上"),
];

const RATING_ORDER: &[(&str, &str)] = &[
    ("0", "未评分"),
    ("1", "★1"),
    ("2", "★2"),
    ("3", "★3"),
    ("4", "★4"),
    ("5", "★5"),
];

trait BucketAcc: Default {
    fn push(&mut self, pos: usize);
    fn is_empty(&self) -> bool;
    fn take_acc(&mut self) -> Self;
}

impl BucketAcc for Vec<usize> {
    #[inline(always)]
    fn push(&mut self, pos: usize) {
        self.push(pos);
    }
    #[inline(always)]
    fn is_empty(&self) -> bool {
        Vec::is_empty(self)
    }
    #[inline(always)]
    fn take_acc(&mut self) -> Self {
        std::mem::take(self)
    }
}

impl BucketAcc for usize {
    #[inline(always)]
    fn push(&mut self, _pos: usize) {
        *self += 1;
    }
    #[inline(always)]
    fn is_empty(&self) -> bool {
        *self == 0
    }
    #[inline(always)]
    fn take_acc(&mut self) -> Self {
        std::mem::take(self)
    }
}

#[inline]
fn push_dedup_strs<'a, A: BucketAcc>(
    slice: &'a [String],
    pos: usize,
    skip_blank: bool,
    buckets: &mut HashMap<&'a str, A>,
    none_acc: &mut A,
) {
    let n = slice.len();
    if n == 0 {
        none_acc.push(pos);
        return;
    }
    if n == 1 {
        let s = slice[0].as_str();
        if skip_blank && s.trim().is_empty() {
            none_acc.push(pos);
        } else {
            buckets.entry(s).or_default().push(pos);
        }
        return;
    }
    if n <= 4 {
        let mut any = false;
        for i in 0..n {
            let s = slice[i].as_str();
            if (skip_blank && s.trim().is_empty()) || slice[..i].iter().any(|p| p.as_str() == s) {
                continue;
            }
            any = true;
            buckets.entry(s).or_default().push(pos);
        }
        if !any {
            none_acc.push(pos);
        }
        return;
    }
    let mut seen = HashSet::with_capacity(n);
    let mut any = false;
    for s in slice {
        let st = s.as_str();
        if (skip_blank && st.trim().is_empty()) || !seen.insert(st) {
            continue;
        }
        any = true;
        buckets.entry(st).or_default().push(pos);
    }
    if !any {
        none_acc.push(pos);
    }
}

fn group_multi_str<A: BucketAcc>(
    items: &[&ItemRecord],
    none_label: &str,
    extract: impl Fn(&ItemRecord) -> &[String],
) -> Vec<(String, String, A)> {
    let mut buckets: HashMap<&str, A> = HashMap::new();
    let mut none_acc = A::default();
    for (pos, &m) in items.iter().enumerate() {
        push_dedup_strs(extract(m), pos, true, &mut buckets, &mut none_acc);
    }
    let mut pairs: Vec<(&str, A)> = buckets.into_iter().collect();
    pairs.sort_by(|a, b| a.0.cmp(b.0));
    let mut out: Vec<(String, String, A)> = pairs
        .into_iter()
        .map(|(s, acc)| {
            let gk = if s == "__none__" { "__none__#2".into() } else { s.into() };
            (gk, s.to_string(), acc)
        })
        .collect();
    if !none_acc.is_empty() {
        out.push(("__none__".into(), none_label.into(), none_acc));
    }
    out
}

fn group_fixed<const N: usize, A: BucketAcc>(
    items: &[&ItemRecord],
    classify: impl Fn(&ItemRecord) -> usize,
    meta: impl IntoIterator<Item = (&'static str, &'static str)>,
) -> Vec<(String, String, A)> {
    let mut b: [A; N] = std::array::from_fn(|_| A::default());
    for (pos, &m) in items.iter().enumerate() {
        b[classify(m)].push(pos);
    }
    meta.into_iter()
        .zip(b)
        .filter(|(_, acc)| !acc.is_empty())
        .map(|((k, l), acc)| (k.into(), l.into(), acc))
        .collect()
}

fn group_by_dim<A: BucketAcc>(
    items: &[&ItemRecord],
    key: &str,
    folder_names: &HashMap<String, String>,
) -> Result<Vec<(String, String, A)>, String> {
    let out: Vec<(String, String, A)> = match key {
        "folder" => {
            let mut buckets: HashMap<&str, A> = HashMap::new();
            let mut none_acc = A::default();
            for (pos, &m) in items.iter().enumerate() {
                push_dedup_strs(&m.folders, pos, false, &mut buckets, &mut none_acc);
            }
            let mut pairs: Vec<(String, String, A)> = buckets
                .into_iter()
                .map(|(fid, acc)| {
                    let lbl = folder_names.get(fid).map(String::as_str).unwrap_or(fid).to_string();
                    (fid.to_string(), lbl, acc)
                })
                .collect();
            pairs.sort_by(|a, b| a.1.cmp(&b.1).then_with(|| a.0.cmp(&b.0)));
            if !none_acc.is_empty() {
                pairs.push(("__none__".into(), "未分类".into(), none_acc));
            }
            pairs
        }
        "tag" => group_multi_str(items, "未标签", |m| &m.tags),
        "person" => group_multi_str(items, "未识别", |m| &m.people),
        "rating" => group_fixed::<6, A>(items, rating_key, RATING_ORDER.iter().copied()),
        "color" => group_fixed::<12, A>(
            items,
            |m| color_bucket_idx(m.first_palette_color),
            COLOR_BUCKETS.iter().map(|&k| (k, color_bucket_label(k))),
        ),
        "format" => group_fixed::<FORMAT_ORDER_LEN, A>(
            items,
            |m| format_idx_lower(&m.ext_lower),
            FORMAT_ORDER.iter().copied(),
        ),
        "shape" => group_fixed::<6, A>(
            items,
            |m| shape_idx(m.width.unwrap_or(0.0), m.height.unwrap_or(0.0)),
            SHAPE_BUCKETS.iter().map(|&k| (k, shape_label(k))),
        ),
        "size" => group_fixed::<6, A>(items, size_idx, SIZE_ORDER.iter().copied()),
        "resolution" => group_fixed::<6, A>(items, res_idx, RES_ORDER.iter().copied()),
        "date" => {
            let cutoffs = DateCutoffs::now();
            let mut fixed: [A; 6] = std::array::from_fn(|_| A::default());
            let mut years: HashMap<i32, A> = HashMap::new();
            let mut unknown = A::default();
            for (pos, &m) in items.iter().enumerate() {
                match cutoffs.classify(m.btime) {
                    DateClass::Fixed(idx) => fixed[idx].push(pos),
                    DateClass::Year(y) => years.entry(y).or_default().push(pos),
                    DateClass::Unknown => unknown.push(pos),
                }
            }
            let mut res: Vec<(String, String, A)> = DATE_FIXED
                .iter()
                .zip(fixed)
                .filter(|(_, acc)| !acc.is_empty())
                .map(|(&(k, l), acc)| (k.into(), l.into(), acc))
                .collect();
            let mut ykeys: Vec<i32> = years.keys().copied().collect();
            ykeys.sort_unstable_by(|a, b| b.cmp(a));
            for y in ykeys {
                if let Some(acc) = years.remove(&y) {
                    if !acc.is_empty() {
                        res.push((format!("y{y}"), format!("{y} 年"), acc));
                    }
                }
            }
            if !unknown.is_empty() {
                res.push(("unknown".into(), "未知".into(), unknown));
            }
            res
        }
        "domain" => {
            let mut b: [A; 9] = std::array::from_fn(|_| A::default());
            for (pos, &m) in items.iter().enumerate() {
                b[(m.effective_domain() as usize).min(8)].push(pos);
            }
            let mut res = Vec::with_capacity(9);
            for dom in ASSET_DOMAIN_ORDER.iter().skip(1).chain(std::iter::once(&AssetDomain::Unknown)) {
                let acc = b[*dom as usize].take_acc();
                if !acc.is_empty() {
                    res.push((dom.key().into(), dom.label_zh().into(), acc));
                }
            }
            res
        }
        "representation" => group_fixed::<4, A>(
            items,
            |m| (m.effective_representation() as usize).min(3),
            [
                AssetRepresentation::Atomic,
                AssetRepresentation::Compound,
                AssetRepresentation::Virtual,
                AssetRepresentation::Reference,
            ]
            .into_iter()
            .map(|r| (r.key(), r.label_zh())),
        ),
        "subtype" => {
            let mut by_st: HashMap<u8, A> = HashMap::new();
            for (pos, &m) in items.iter().enumerate() {
                by_st.entry(m.effective_subtype() as u8).or_default().push(pos);
            }
            let mut keys: Vec<u8> = by_st.keys().copied().collect();
            keys.sort_unstable();
            keys.into_iter()
                .filter_map(|code| {
                    let acc = by_st.remove(&code)?;
                    if acc.is_empty() {
                        return None;
                    }
                    let st = AssetSubtype::from_u8(code);
                    Some((st.key().into(), st.key().into(), acc))
                })
                .collect()
        }
        _ => return Err(format!("不认识的分组方式：{key}")),
    };
    Ok(out)
}

/// Zero-String-allocation grouping returning `(group_key, group_label, row_positions)` over `items`.
pub fn group_row_positions(
    items: &[&ItemRecord],
    key: &str,
    folder_names: &HashMap<String, String>,
) -> Result<Vec<(String, String, Vec<usize>)>, String> {
    group_by_dim::<Vec<usize>>(items, key, folder_names)
}

/// Group items by `key`, materializing item ID lists for HTTP/CLI callers.
pub fn group_items(
    items: &[&ItemRecord],
    key: &str,
    folder_names: &HashMap<String, String>,
) -> Result<Vec<GroupBucket>, String> {
    let grouped = group_row_positions(items, key, folder_names)?;
    Ok(grouped
        .into_iter()
        .map(|(k, l, rows)| {
            let mut ids = Vec::with_capacity(rows.len());
            for pos in rows {
                ids.push(items[pos].id.clone());
            }
            let count = ids.len();
            GroupBucket { key: k, label: l, count, ids }
        })
        .collect())
}

/// Zero-list-allocation group counts in canonical order (returned as ordered key-value pairs).
pub fn group_counts(
    items: &[&ItemRecord],
    key: &str,
    folder_names: &HashMap<String, String>,
) -> Result<Vec<(String, usize)>, String> {
    Ok(group_by_dim::<usize>(items, key, folder_names)?
        .into_iter()
        .map(|(k, _, cnt)| (k, cnt))
        .collect())
}
