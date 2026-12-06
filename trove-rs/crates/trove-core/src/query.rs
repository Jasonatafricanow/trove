//! Query syntax parser (`split_query`, `parse_date_value`), inverted index candidate
//! selection, single-pass multi-field sorting, and `query_ex` / `query_v2_ranked`.

use chrono::{Datelike, Duration, Local, NaiveDate};
use rand::seq::SliceRandom;
use rand::SeedableRng;
use regex::Regex;
use std::collections::{HashMap, HashSet};
use std::sync::LazyLock;
use trove_conditions::{
    aspect_ratio_matches_compiled, compile_aspect_ratio, compile_conditions,
    expand_tag_ontology_term, link_kind_bit, normalize_c2pa_source, normalize_key_to_camelot,
    pbr_slot_name_to_mask, resolution_tier_name_to_rank, resolution_tier_rank, with_alnum_lower,
    AspectTarget, CompiledConditions, EvalContext, EvalItem,
};
use trove_types::{
    color_bucket_of_rgb, day_start_ms as types_day_start_ms, hex_to_rgb, oklab_dist_sq,
    rgb_to_oklab, trait_bit_from_name, trait_bits, type_set, AssetDomain, AssetRepresentation,
    AssetSubtype, CompoundKind, DAY_MS,
};

use crate::library::Library;
use crate::record::{contains_ignore_case, ItemRecord};

static FILTER_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)^(-)?(tag|ext|type|domain|rep|representation|subtype|trait|has|compound|members|font|license|cjk|fontstyle|lang|bpm|key|lufs|ucs|tris|triangles|pbr|arch|pages|site|fps|codec|ratio|res|bitrate|hasaudio|silent|mute|log|markers|bookmarks|unwatched|watched|playcount|lastviewed|aesthetic|sharp|sharpness|blur|is|vlm|caption|style|lighting|mood|link|revs|revisions|c2pa|comments|name|url|annotation|folder|person|prompt|model|generator|lora|seed|sampler|steps|cfg|triage|camera|lens|taken|iso|aperture|shutter|focal|focalLength|duration|color|star|w|h|px|size|btime|mtime|createTime|timestamp)\s*(>=|<=|!=|>|<|=|:)\s*(.+)$")
        .unwrap()
});

static REL_DATE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)^(?:(?:last|past)[_-]?)?(\d{1,4})\s*([dwmy])$").unwrap()
});

static ZH_REL_DATE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^(?:最近|近|过去)\s*(\d{1,4})\s*(天|日|周|个月|月|年)$").unwrap()
});

static ABS_DATE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^(\d{4})(?:-(\d{1,2})(?:-(\d{1,2}))?)?$").unwrap()
});

/// Split a search query into tokens, honoring quoted phrases and separating standalone
/// parentheses `(` / `)` (and `-(`) outside quotes for boolean expression parsing.
pub fn split_query(q: &str) -> Vec<String> {
    let mut out = Vec::new();
    let mut buf = String::new();
    let mut quoted = false;
    let chars: Vec<char> = q.chars().collect();
    let mut i = 0usize;
    while i < chars.len() {
        let ch = chars[i];
        if ch == '"' {
            quoted = !quoted;
            i += 1;
        } else if !quoted && ch.is_whitespace() {
            if !buf.is_empty() {
                out.push(std::mem::take(&mut buf));
            }
            i += 1;
        } else if !quoted && ch == '(' {
            if buf == "-" {
                buf.clear();
                out.push("-(".to_string());
            } else {
                if !buf.is_empty() {
                    out.push(std::mem::take(&mut buf));
                }
                out.push("(".to_string());
            }
            i += 1;
        } else if !quoted && ch == ')' {
            if !buf.is_empty() {
                out.push(std::mem::take(&mut buf));
            }
            out.push(")".to_string());
            i += 1;
        } else {
            buf.push(ch);
            i += 1;
        }
    }
    if !buf.is_empty() {
        out.push(buf);
    }
    out
}

#[inline]
fn day_start_ms(d: NaiveDate) -> i64 {
    types_day_start_ms(d).unwrap_or(0)
}

fn shift_months(d: NaiveDate, n: i32) -> NaiveDate {
    let total_m = (d.year() * 12 + (d.month() as i32 - 1)) + n;
    let y = total_m.div_euclid(12);
    let m0 = total_m.rem_euclid(12) as u32 + 1;
    let next_first = if m0 == 12 {
        NaiveDate::from_ymd_opt(y + 1, 1, 1)
    } else {
        NaiveDate::from_ymd_opt(y, m0 + 1, 1)
    }
    .unwrap();
    let last_day = (next_first - Duration::days(1)).day();
    NaiveDate::from_ymd_opt(y, m0, d.day().min(last_day)).unwrap()
}

fn shift_years(d: NaiveDate, n: i32) -> NaiveDate {
    let y = d.year() + n;
    NaiveDate::from_ymd_opt(y, d.month(), d.day())
        .unwrap_or_else(|| NaiveDate::from_ymd_opt(y, 2, 28).unwrap())
}

pub fn parse_date_value(raw: &str) -> Option<(i64, i64)> {
    let s = raw.trim();
    if s.is_empty() {
        return None;
    }
    let d0 = Local::now().date_naive();
    if let Some(c) = REL_DATE_RE.captures(s) {
        let n: i64 = c[1].parse().ok()?;
        if n <= 0 {
            return None;
        }
        let start = match c[2].to_ascii_lowercase().as_str() {
            "d" => d0 - Duration::days(n - 1),
            "w" => d0 - Duration::days(n * 7 - 1),
            "m" => shift_months(d0, -(n as i32)) + Duration::days(1),
            _ => shift_years(d0, -(n as i32)) + Duration::days(1),
        };
        return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
    }
    if let Some(c) = ZH_REL_DATE_RE.captures(s) {
        let n: i64 = c[1].parse().ok()?;
        if n <= 0 {
            return None;
        }
        let start = match &c[2] {
            "天" | "日" => d0 - Duration::days(n - 1),
            "周" => d0 - Duration::days(n * 7 - 1),
            "月" | "个月" => shift_months(d0, -(n as i32)) + Duration::days(1),
            _ => shift_years(d0, -(n as i32)) + Duration::days(1),
        };
        return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
    }
    let s_low = s.to_ascii_lowercase();
    match s_low.as_str() {
        "今天" | "今日" | "today" => {
            return Some((day_start_ms(d0), day_start_ms(d0 + Duration::days(1)) - 1));
        }
        "昨天" | "昨日" | "yesterday" => {
            let yday = d0 - Duration::days(1);
            return Some((day_start_ms(yday), day_start_ms(d0) - 1));
        }
        "本周" | "这周" | "thisweek" | "this_week" | "this-week" => {
            let start = d0 - Duration::days(d0.weekday().num_days_from_monday() as i64);
            return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
        }
        "本月" | "这个月" | "thismonth" | "this_month" | "this-month" => {
            let start = NaiveDate::from_ymd_opt(d0.year(), d0.month(), 1)?;
            return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
        }
        "今年" | "本年" | "thisyear" | "this_year" | "this-year" => {
            let start = NaiveDate::from_ymd_opt(d0.year(), 1, 1)?;
            return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
        }
        "最近一周" | "近一周" | "过去一周" => {
            let start = d0 - Duration::days(6);
            return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
        }
        "最近一月" | "近一月" | "最近一个月" | "近一个月" | "过去一个月" => {
            let start = d0 - Duration::days(29);
            return Some((day_start_ms(start), day_start_ms(d0 + Duration::days(1)) - 1));
        }
        _ => {}
    }
    let c = ABS_DATE_RE.captures(s)?;
    let y: i32 = c[1].parse().ok()?;
    if !(1970..=9999).contains(&y) {
        return None;
    }
    let mo: Option<u32> = c.get(2).and_then(|m| m.as_str().parse().ok());
    let dy: Option<u32> = c.get(3).and_then(|m| m.as_str().parse().ok());
    let (first, last) = match (mo, dy) {
        (Some(m), Some(d)) => {
            let dt = NaiveDate::from_ymd_opt(y, m, d)?;
            (dt, dt)
        }
        (Some(m), None) => {
            let f = NaiveDate::from_ymd_opt(y, m, 1)?;
            let l = shift_months(f, 1) - Duration::days(1);
            (f, l)
        }
        _ => (NaiveDate::from_ymd_opt(y, 1, 1)?, NaiveDate::from_ymd_opt(y, 12, 31)?),
    };
    Some((day_start_ms(first), day_start_ms(last + Duration::days(1)) - 1))
}

fn parse_num_filter(raw: &str) -> Option<f64> {
    let s = raw.trim().to_ascii_lowercase();
    let s = s.strip_prefix("f/").unwrap_or(&s);
    if let Some((num_s, den_s)) = s.split_once('/') {
        if let (Ok(n), Ok(d)) = (num_s.trim().parse::<f64>(), den_s.trim().parse::<f64>()) {
            if d.abs() > f64::EPSILON {
                return Some(n / d);
            }
        }
    }
    let units = [
        ("kb", 1024.0),
        ("mb", 1024.0 * 1024.0),
        ("gb", 1024.0 * 1024.0 * 1024.0),
        ("k", 1024.0),
        ("m", 1024.0 * 1024.0),
        ("g", 1024.0 * 1024.0 * 1024.0),
    ];
    for (u, mul) in units {
        if let Some(prefix) = s.strip_suffix(u) {
            if !prefix.is_empty() {
                if let Ok(v) = prefix.parse::<f64>() {
                    return Some(v * mul);
                }
            }
        }
    }
    s.parse::<f64>().ok()
}

fn parse_duration_filter(raw: &str) -> Option<f64> {
    let s = raw.trim().to_ascii_lowercase();
    if let Some(p) = s.strip_suffix("ms") {
        if let Ok(v) = p.parse::<f64>() {
            return Some(v / 1000.0);
        }
    }
    if let Some(p) = s.strip_suffix('s') {
        if let Ok(v) = p.parse::<f64>() {
            return Some(v);
        }
    }
    if let Some(p) = s.strip_suffix('m') {
        if let Ok(v) = p.parse::<f64>() {
            return Some(v * 60.0);
        }
    }
    if let Some(p) = s.strip_suffix('h') {
        if let Ok(v) = p.parse::<f64>() {
            return Some(v * 3600.0);
        }
    }
    s.parse::<f64>().ok()
}

fn parse_num_range(raw: &str, is_duration: bool) -> Option<(f64, f64)> {
    let s = raw.trim();
    let parse_one = |part: &str| -> Option<f64> {
        if is_duration {
            parse_duration_filter(part)
        } else {
            parse_num_filter(part)
        }
    };
    if let Some((a, b)) = s.split_once("..") {
        let lo = parse_one(a)?;
        let hi = parse_one(b)?;
        if lo.is_finite() && hi.is_finite() {
            return Some((lo.min(hi), lo.max(hi)));
        }
        return None;
    }
    if !s.starts_with('-') {
        if let Some((a, b)) = s.split_once('-') {
            if !a.trim().is_empty() && !b.trim().is_empty() && !b.trim().starts_with('-') {
                if let (Some(lo), Some(hi)) = (parse_one(a), parse_one(b)) {
                    if lo.is_finite() && hi.is_finite() {
                        return Some((lo.min(hi), lo.max(hi)));
                    }
                }
            }
        }
    }
    None
}

fn parse_triage_val(raw: &str) -> Option<u8> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "pick" | "picked" | "p" | "1" | "flag" | "flagged" | "精选" => Some(1),
        "reject" | "rejected" | "x" | "2" | "淘汰" => Some(2),
        "none" | "unflagged" | "unset" | "0" | "未标记" => Some(0),
        _ => None,
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum CmpOp {
    Eq,
    Ne,
    Gt,
    Ge,
    Lt,
    Le,
}

impl CmpOp {
    #[inline]
    fn parse(op: &str) -> Self {
        match op {
            ">" => Self::Gt,
            ">=" => Self::Ge,
            "<" => Self::Lt,
            "<=" => Self::Le,
            "!=" => Self::Ne,
            _ => Self::Eq,
        }
    }

    #[inline]
    fn cmp_f64(self, v: f64, target: f64) -> bool {
        match self {
            Self::Gt => v > target,
            Self::Ge => v >= target,
            Self::Lt => v < target,
            Self::Le => v <= target,
            Self::Ne => (v - target).abs() > 1e-6,
            Self::Eq => (v - target).abs() <= 1e-6,
        }
    }

    #[inline]
    fn cmp_u8(self, a: u8, b: u8) -> bool {
        match self {
            Self::Gt => a > b,
            Self::Ge => a >= b,
            Self::Lt => a < b,
            Self::Le => a <= b,
            Self::Ne => a != b,
            Self::Eq => a == b,
        }
    }
}

#[inline]
fn parse_bool_flag(raw: &str) -> Option<bool> {
    let s = raw.trim();
    if s.eq_ignore_ascii_case("1")
        || s.eq_ignore_ascii_case("true")
        || s.eq_ignore_ascii_case("yes")
        || s.eq_ignore_ascii_case("on")
    {
        Some(true)
    } else if s.eq_ignore_ascii_case("0")
        || s.eq_ignore_ascii_case("false")
        || s.eq_ignore_ascii_case("no")
        || s.eq_ignore_ascii_case("off")
    {
        Some(false)
    } else {
        None
    }
}

#[derive(Debug, Clone)]
enum TagMatcher {
    One(String),
    Small(Vec<String>),
    Large(HashSet<String>),
}

impl TagMatcher {
    fn from_expanded(expanded: Vec<String>) -> Self {
        match expanded.len() {
            1 => Self::One(expanded.into_iter().next().unwrap()),
            0..=2 => Self::Small(expanded),
            _ => Self::Large(expanded.into_iter().collect()),
        }
    }

    #[inline]
    fn matches(&self, tags: &[String]) -> bool {
        match self {
            Self::One(want) => tags.iter().any(|t| eq_lower(t, want)),
            Self::Small(wants) => tags.iter().any(|t| wants.iter().any(|w| eq_lower(t, w))),
            Self::Large(set) => tags.iter().any(|t| {
                if t.is_ascii() && t.bytes().all(|b| !b.is_ascii_uppercase()) {
                    set.contains(t.as_str())
                } else {
                    set.contains(t.to_lowercase().as_str())
                }
            }),
        }
    }
}

#[derive(Debug, Clone)]
enum ColorTarget {
    HexLab([f32; 3]),
    Bucket(String),
}

#[derive(Debug, Clone, Copy)]
enum DateField {
    Btime,
    Mtime,
    TakenAt,
}

#[derive(Debug, Clone, Copy)]
enum StrField {
    Name,
    Url,
    Annotation,
    Prompt,
    Model,
    Generator,
    Lora,
    Seed,
    Sampler,
    Camera,
    Lens,
    FontFamily,
    FontLicense,
    FontStyle,
    AigcArch,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum U8Field {
    Triage,
    Domain,
    Representation,
    Subtype,
    CompoundKind,
}

#[derive(Debug, Clone)]
enum TokenFilter {
    Tag { expanded: Vec<String>, matcher: TagMatcher, neg: bool },
    StrContains { field: StrField, val: String, neg: bool },
    U8Eq { field: U8Field, val: u8, neg: bool },
    Person { val: String, neg: bool },
    Color { target: ColorTarget, neg: bool },
    TypeGroup { group: String, neg: bool },
    Ext { val: String, neg: bool },
    Folder { raw: String, raw_low: String, scope: Option<HashSet<String>>, neg: bool },
    Date { field: DateField, op: CmpOp, lo: f64, hi: f64, neg: bool },
    Num { field: NumField, op: CmpOp, target: f64, neg: bool },
    NumRange { field: NumField, lo: f64, hi: f64, neg: bool },
    // === v0.9.0 DSL v3 Orthogonal Taxonomy, Compound & Domain Metadata filters ===
    Trait { bit: u64, neg: bool },
    FontCjk { mask: u8, neg: bool },
    CodeLang { val: String, neg: bool },
    AudioKey { val: String, camelot: Option<&'static str>, neg: bool },
    AudioUcs { val: String, neg: bool },
    PbrSlot { mask: u16, any: bool, neg: bool },
    Site { host: String, dot_host: String, neg: bool },
    // === v0.9.1 Video Management Mode DSL filters ===
    VideoCodec { val: String, neg: bool },
    AspectRatio { target: Option<AspectTarget>, neg: bool },
    ResolutionTier { rank: u8, op: CmpOp, neg: bool },
    HasAudio { want: bool, neg: bool },
    LogProfile { val: String, norm_val: String, any: bool, neg: bool },
    // === v0.8.5 Collector Watch Footprint DSL filters ===
    Watched { want: bool, neg: bool },
    PlayCount { op: CmpOp, target: f64, neg: bool },
    PlayCountRange { lo: f64, hi: f64, neg: bool },
    LastViewedDays { op: CmpOp, target_days: f64, neg: bool },
    LastViewedDaysRange { lo: f64, hi: f64, neg: bool },
    // === v0.9.5 Vision Quality, VLM, Lineage, Revisions, C2PA & Comments DSL v3 filters ===
    QualNum { field: QualNumField, op: CmpOp, target: f64, neg: bool },
    QualNumRange { field: QualNumField, lo: f64, hi: f64, neg: bool },
    QualFlag { flag: QualFlagKind, neg: bool },
    VlmText { field: VlmTextField, val: String, neg: bool },
    LinkKind { mask: u8, any: bool, none: bool, neg: bool },
    RevCount { op: CmpOp, target: f64, neg: bool },
    RevCountRange { lo: f64, hi: f64, neg: bool },
    C2pa { mode: C2paFilterMode, neg: bool },
    HasSparse { kind: SparsePresenceKind, neg: bool },
    Comments { val: String, neg: bool },
}

#[derive(Debug, Clone, Copy)]
enum QualNumField {
    Aesthetic,
    Sharp,
    Blur,
}

#[derive(Debug, Clone, Copy)]
enum QualFlagKind {
    Blur,
    EyesClosed,
    Utility,
    Missing,
}

#[derive(Debug, Clone, Copy)]
enum VlmTextField {
    Any,
    Caption,
    Style,
    Lighting,
    Mood,
}

#[derive(Debug, Clone)]
enum C2paFilterMode {
    Any,
    Source(&'static str),
    Issuer(String),
}

#[derive(Debug, Clone, Copy)]
enum SparsePresenceKind {
    Links,
    Revisions,
    Vlm,
    Quality,
    C2pa,
}

#[derive(Clone, Copy)]
struct QueryEvalCtx<'a> {
    lib: &'a Library,
    folder_names: &'a HashMap<String, String>,
    use_ocr: bool,
    now_ms: i64,
    cold_text_hits: Option<&'a HashMap<String, HashSet<String>>>,
}

#[derive(Debug, Clone, Copy)]
enum NumField {
    Star,
    Width,
    Height,
    Px,
    Size,
    Steps,
    Cfg,
    Iso,
    Aperture,
    Shutter,
    FocalLength,
    Duration,
    Members,
    Bpm,
    Lufs,
    MeshTriangles,
    PageCount,
    VideoFps,
    VideoBitrateKbps,
    VideoBookmarks,
}

#[inline]
fn extract_url_host_raw(raw_url: &str) -> Option<&str> {
    let s = raw_url.trim();
    if s.is_empty() {
        return None;
    }
    let after_scheme = s.find("://").map_or(s, |idx| &s[idx + 3..]);
    let authority = after_scheme.split(['/', '?', '#']).next()?;
    let host_port = authority.rsplit('@').next().unwrap_or(authority);
    let host = if host_port.starts_with('[') {
        host_port.split(']').next().unwrap_or(host_port).trim_start_matches('[')
    } else {
        host_port.split(':').next().unwrap_or(host_port)
    };
    let h = host.trim().trim_end_matches('.');
    (!h.is_empty()).then_some(h)
}

#[inline]
fn ends_with_ignore_ascii_case(haystack: &str, suffix_lower: &str) -> bool {
    let hb = haystack.as_bytes();
    let sb = suffix_lower.as_bytes();
    hb.len() >= sb.len() && hb[hb.len() - sb.len()..].eq_ignore_ascii_case(sb)
}

#[inline]
fn eq_lower(raw: &str, lower_target: &str) -> bool {
    if raw.is_ascii() && lower_target.is_ascii() {
        raw.eq_ignore_ascii_case(lower_target)
    } else {
        raw.to_lowercase() == lower_target
    }
}

#[inline]
fn num_field_value(m: &ItemRecord, field: NumField) -> Option<f64> {
    match field {
        NumField::Star => Some(m.star.unwrap_or(0) as f64),
        NumField::Width => Some(m.width.unwrap_or(0.0)),
        NumField::Height => Some(m.height.unwrap_or(0.0)),
        NumField::Px => Some(m.px),
        NumField::Size => Some(m.size.unwrap_or(0) as f64),
        NumField::Steps => m.ai_meta.as_deref().and_then(|a| a.steps).map(|v| v as f64),
        NumField::Cfg => m.ai_meta.as_deref().and_then(|a| a.cfg_scale),
        NumField::Iso => m.exif.as_deref().and_then(|e| e.iso),
        NumField::Aperture => m.exif.as_deref().and_then(|e| e.aperture),
        NumField::Shutter => m.exif.as_deref().and_then(|e| e.shutter_sec),
        NumField::FocalLength => m.exif.as_deref().and_then(|e| e.focal_length),
        NumField::Duration => m.duration.map(f64::from),
        NumField::Members => Some(m.compound_count as f64),
        NumField::Bpm => m.domain_meta.as_deref().and_then(|d| d.audio_bpm).map(f64::from),
        NumField::Lufs => m.domain_meta.as_deref().and_then(|d| d.audio_lufs).map(f64::from),
        NumField::MeshTriangles => m.domain_meta.as_deref().and_then(|d| d.mesh_triangles).map(f64::from),
        NumField::PageCount => m.domain_meta.as_deref().and_then(|d| d.page_count).map(f64::from),
        NumField::VideoFps => m.domain_meta.as_deref().and_then(|d| d.video_fps()),
        NumField::VideoBitrateKbps => m
            .domain_meta
            .as_deref()
            .and_then(|d| d.video_bitrate_kbps)
            .map(f64::from),
        NumField::VideoBookmarks => Some(
            m.domain_meta
                .as_deref()
                .map_or(0, |d| d.video_bookmark_count) as f64,
        ),
    }
}

impl TokenFilter {
    fn matches(&self, m: &ItemRecord, ctx: &QueryEvalCtx<'_>) -> bool {
        let folder_names = ctx.folder_names;
        let watch_stats = if ctx.lib.watch_stats_by_id.is_empty() {
            None
        } else {
            Some(&ctx.lib.watch_stats_by_id)
        };
        let now_ms = ctx.now_ms;
        let (hit, neg) = match self {
            TokenFilter::Tag { matcher, neg, .. } => (matcher.matches(&m.tags), *neg),
            TokenFilter::StrContains { field, val, neg } => {
                let hit = match field {
                    StrField::Name => m.name_lower().contains(val.as_str()),
                    StrField::Url => contains_ignore_case(m.url.as_str(), val),
                    StrField::Annotation => contains_ignore_case(m.annotation.as_str(), val),
                    StrField::Prompt => m.ai_meta.as_deref().is_some_and(|a| contains_ignore_case(&a.prompt, val)),
                    StrField::Model => m.ai_meta.as_deref().and_then(|a| a.model_name.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::Generator => m.ai_meta.as_deref().and_then(|a| a.generator.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::Lora => m.ai_meta.as_deref().is_some_and(|a| a.loras.iter().any(|l| contains_ignore_case(l, val))),
                    StrField::Seed => m.ai_meta.as_deref().and_then(|a| a.seed.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::Sampler => m.ai_meta.as_deref().and_then(|a| a.sampler.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::Camera => m.exif.as_deref().and_then(|e| e.camera.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::Lens => m.exif.as_deref().and_then(|e| e.lens.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::FontFamily => m.domain_meta.as_deref().and_then(|d| d.font_family.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::FontLicense => m.domain_meta.as_deref().and_then(|d| d.font_license.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::FontStyle => m.domain_meta.as_deref().and_then(|d| d.font_style_cls.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                    StrField::AigcArch => m.domain_meta.as_deref().and_then(|d| d.aigc_arch.as_deref()).is_some_and(|s| contains_ignore_case(s, val)),
                };
                (hit, *neg)
            }
            TokenFilter::U8Eq { field, val, neg } => {
                let actual = match field {
                    U8Field::Triage => m.triage,
                    U8Field::Domain => m.effective_domain() as u8,
                    U8Field::Representation => m.effective_representation() as u8,
                    U8Field::Subtype => m.effective_subtype() as u8,
                    U8Field::CompoundKind => m.effective_compound_kind() as u8,
                };
                (actual == *val, *neg)
            }
            TokenFilter::Person { val, neg } => (m.people.iter().any(|p| eq_lower(p, val)), *neg),
            TokenFilter::Color { target, neg } => {
                let hit = match target {
                    ColorTarget::HexLab(t_lab) => {
                        let thresh = 0.028f32;
                        if !m.palettes.is_empty() {
                            m.palettes.iter().take(4).any(|&(rgb, _)| {
                                oklab_dist_sq(rgb_to_oklab(rgb), *t_lab) <= thresh
                            })
                        } else if let Some(rgb) = m.first_palette_color {
                            oklab_dist_sq(rgb_to_oklab(rgb), *t_lab) <= thresh
                        } else {
                            false
                        }
                    }
                    ColorTarget::Bucket(bname) => {
                        let rgb = m.first_palette_color.or_else(|| m.palettes.first().map(|p| p.0));
                        rgb.is_some() && color_bucket_of_rgb(rgb) == bname.as_str()
                    }
                };
                (hit, *neg)
            }
            TokenFilter::TypeGroup { group, neg } => {
                let hit = type_set(group.as_str()).is_some_and(|set| set.contains(m.ext_lower.as_str()));
                (hit, *neg)
            }
            TokenFilter::Ext { val, neg } => (m.ext_lower.as_str() == val.as_str(), *neg),
            TokenFilter::Folder { raw, raw_low, scope, neg } => {
                let hit = if let Some(sc) = scope {
                    m.folders.iter().any(|fid| sc.contains(fid))
                } else {
                    m.folders.iter().any(|fid| {
                        fid == raw || folder_names.get(fid).is_some_and(|n| eq_lower(n, raw_low))
                    })
                };
                (hit, *neg)
            }
            TokenFilter::Date { field, op, lo, hi, neg } => {
                let v_opt = match field {
                    DateField::Btime => m.btime,
                    DateField::Mtime => m.mtime_opt(),
                    DateField::TakenAt => m.exif.as_deref().and_then(|e| e.taken_at_ms),
                };
                let v = v_opt.unwrap_or(0) as f64;
                let ok = if v <= 0.0 {
                    false
                } else {
                    match op {
                        CmpOp::Gt => v > *hi,
                        CmpOp::Ge => v >= *lo,
                        CmpOp::Lt => v < *lo,
                        CmpOp::Le => v <= *hi,
                        CmpOp::Eq | CmpOp::Ne => v >= *lo && v <= *hi,
                    }
                };
                (ok, *neg)
            }
            TokenFilter::Num { field, op, target, neg } => {
                let ok = num_field_value(m, *field).is_some_and(|v| {
                    if matches!(field, NumField::VideoFps) && matches!(op, CmpOp::Eq | CmpOp::Ne) {
                        let near = (v - *target).abs() <= 0.15;
                        if *op == CmpOp::Ne { !near } else { near }
                    } else {
                        op.cmp_f64(v, *target)
                    }
                });
                (ok, *neg)
            }
            TokenFilter::NumRange { field, lo, hi, neg } => {
                (num_field_value(m, *field).is_some_and(|v| v >= *lo && v <= *hi), *neg)
            }
            TokenFilter::Trait { bit, neg } => ((m.effective_traits() & *bit) != 0, *neg),
            TokenFilter::FontCjk { mask, neg } => {
                let cjk = m.domain_meta.as_deref().map_or(0, |d| d.font_cjk_mask);
                let hit = if *mask == 0xFF { cjk != 0 } else { (cjk & *mask) != 0 };
                (hit, *neg)
            }
            TokenFilter::CodeLang { val, neg } => {
                let hit = m
                    .domain_meta
                    .as_deref()
                    .and_then(|d| d.code_lang.as_deref())
                    .is_some_and(|s| eq_lower(s, val))
                    || m.ext_lower.as_str() == val.as_str();
                (hit, *neg)
            }
            TokenFilter::AudioKey { val, camelot, neg } => {
                let hit = m
                    .domain_meta
                    .as_deref()
                    .and_then(|d| d.audio_key.as_deref())
                    .is_some_and(|s| {
                        if let Some(target_cam) = camelot {
                            s.eq_ignore_ascii_case(target_cam)
                                || normalize_key_to_camelot(s) == Some(*target_cam)
                        } else {
                            contains_ignore_case(s, val)
                        }
                    });
                (hit, *neg)
            }
            TokenFilter::AudioUcs { val, neg } => {
                let hit = m
                    .domain_meta
                    .as_deref()
                    .and_then(|d| d.audio_ucs_cat.as_deref())
                    .is_some_and(|s| {
                        contains_ignore_case(s, val)
                            || crate::meta_probe::ucs_v82_category_label(s)
                                .is_some_and(|cat| contains_ignore_case(cat, val))
                    });
                (hit, *neg)
            }
            TokenFilter::PbrSlot { mask, any, neg } => {
                let pm = m.domain_meta.as_deref().map_or(0, |d| d.pbr_slots_mask);
                let hit = if *any { pm != 0 } else { *mask != 0 && (pm & *mask) == *mask };
                (hit, *neg)
            }
            TokenFilter::Site { host, dot_host, neg } => {
                let hit = extract_url_host_raw(m.url.as_str()).is_some_and(|h| {
                    h.eq_ignore_ascii_case(host) || ends_with_ignore_ascii_case(h, dot_host)
                });
                (hit, *neg)
            }
            TokenFilter::VideoCodec { val, neg } => {
                let hit = m
                    .domain_meta
                    .as_deref()
                    .and_then(|d| d.video_codec.as_deref())
                    .is_some_and(|s| {
                        contains_ignore_case(s, val)
                            || (matches!(val.as_str(), "h265" | "h.265")
                                && contains_ignore_case(s, "hevc"))
                            || (val == "hevc" && contains_ignore_case(s, "265"))
                            || (matches!(val.as_str(), "avc" | "h.264")
                                && contains_ignore_case(s, "h264"))
                            || (val == "h264" && contains_ignore_case(s, "avc"))
                    });
                (hit, *neg)
            }
            TokenFilter::AspectRatio { target, neg } => {
                let hit = target.is_some_and(|t| {
                    aspect_ratio_matches_compiled(
                        m.width.unwrap_or(0.0),
                        m.height.unwrap_or(0.0),
                        t,
                    )
                });
                (hit, *neg)
            }
            TokenFilter::ResolutionTier { rank, op, neg } => {
                let hit = resolution_tier_rank(m.width.unwrap_or(0.0), m.height.unwrap_or(0.0))
                    .is_some_and(|(actual, _)| op.cmp_u8(actual, *rank));
                (hit, *neg)
            }
            TokenFilter::HasAudio { want, neg } => {
                let probed = m.domain_meta.as_deref().and_then(|d| d.video_has_audio());
                let hit = if *want {
                    probed.unwrap_or_else(|| (m.effective_traits() & trait_bits::HAS_AUDIO) != 0)
                } else {
                    match probed {
                        Some(has) => !has,
                        None => {
                            m.effective_domain() == AssetDomain::MotionVideo
                                && (m.effective_traits() & trait_bits::HAS_AUDIO) == 0
                        }
                    }
                };
                (hit, *neg)
            }
            TokenFilter::LogProfile { val, norm_val, any, neg } => {
                let lp = m.domain_meta.as_deref().and_then(|d| d.video_log_profile.as_deref());
                let hit = if *any {
                    lp.is_some() || (m.effective_traits() & trait_bits::LOG_COLOR_SPACE) != 0
                } else {
                    lp.is_some_and(|s| {
                        contains_ignore_case(s, val)
                            || (!norm_val.is_empty()
                                && with_alnum_lower(s, |ns| ns.contains(norm_val.as_str())))
                    })
                };
                (hit, *neg)
            }
            TokenFilter::Watched { want, neg } => {
                let pc = watch_stats.and_then(|ws| ws.get(&m.id)).map_or(0, |s| s.pc);
                ((pc > 0) == *want, *neg)
            }
            TokenFilter::PlayCount { op, target, neg } => {
                let pc = watch_stats.and_then(|ws| ws.get(&m.id)).map_or(0, |s| s.pc) as f64;
                (op.cmp_f64(pc, *target), *neg)
            }
            TokenFilter::PlayCountRange { lo, hi, neg } => {
                let pc = watch_stats.and_then(|ws| ws.get(&m.id)).map_or(0, |s| s.pc) as f64;
                (pc >= *lo && pc <= *hi, *neg)
            }
            TokenFilter::LastViewedDays { op, target_days, neg } => {
                let lv = watch_stats
                    .and_then(|ws| ws.get(&m.id))
                    .map(|s| s.lv)
                    .filter(|&v| v > 0);
                let ok = lv.is_some_and(|ts| {
                    let days = ((now_ms as f64 - ts as f64) / (DAY_MS as f64)).max(0.0);
                    if *op == CmpOp::Eq {
                        if target_days.fract() == 0.0 {
                            (days.floor() - *target_days).abs() <= 1e-6
                        } else {
                            (days - *target_days).abs() <= 1e-6
                        }
                    } else {
                        op.cmp_f64(days, *target_days)
                    }
                });
                (ok, *neg)
            }
            TokenFilter::LastViewedDaysRange { lo, hi, neg } => {
                let lv = watch_stats
                    .and_then(|ws| ws.get(&m.id))
                    .map(|s| s.lv)
                    .filter(|&v| v > 0);
                let ok = lv.is_some_and(|ts| {
                    let days = ((now_ms as f64 - ts as f64) / (DAY_MS as f64)).max(0.0);
                    days >= *lo && days <= *hi
                });
                (ok, *neg)
            }
            TokenFilter::QualNum { field, op, target, neg } => {
                let val_opt = if ctx.lib.quality_by_id.is_empty() {
                    None
                } else {
                    ctx.lib.quality_by_id.get(&m.id).and_then(|q| match field {
                        QualNumField::Aesthetic => q.aesthetic_score.map(f64::from),
                        QualNumField::Sharp => q.sharp_score.map(f64::from),
                        QualNumField::Blur => q.blur_score.map(f64::from),
                    })
                };
                let ok = val_opt.is_some_and(|v| {
                    if *op == CmpOp::Eq {
                        (v - *target).abs() <= 1e-4
                    } else if *op == CmpOp::Ne {
                        (v - *target).abs() > 1e-4
                    } else {
                        op.cmp_f64(v, *target)
                    }
                });
                (ok, *neg)
            }
            TokenFilter::QualNumRange { field, lo, hi, neg } => {
                let val_opt = if ctx.lib.quality_by_id.is_empty() {
                    None
                } else {
                    ctx.lib.quality_by_id.get(&m.id).and_then(|q| match field {
                        QualNumField::Aesthetic => q.aesthetic_score.map(f64::from),
                        QualNumField::Sharp => q.sharp_score.map(f64::from),
                        QualNumField::Blur => q.blur_score.map(f64::from),
                    })
                };
                (val_opt.is_some_and(|v| v >= *lo && v <= *hi), *neg)
            }
            TokenFilter::QualFlag { flag, neg } => {
                let ok = match flag {
                    QualFlagKind::Missing => m.original.is_none() && !m.is_virtual(),
                    QualFlagKind::Blur => {
                        !ctx.lib.quality_by_id.is_empty()
                            && ctx.lib.quality_by_id.get(&m.id).is_some_and(|q| {
                                q.blur_score.is_some_and(|b| b >= 0.5)
                                    || q.sharp_score.is_some_and(|s| s < 0.23)
                            })
                    }
                    QualFlagKind::EyesClosed => {
                        !ctx.lib.quality_by_id.is_empty()
                            && ctx
                                .lib
                                .quality_by_id
                                .get(&m.id)
                                .is_some_and(|q| q.eyes_closed)
                    }
                    QualFlagKind::Utility => {
                        !ctx.lib.quality_by_id.is_empty()
                            && ctx
                                .lib
                                .quality_by_id
                                .get(&m.id)
                                .is_some_and(|q| q.is_utility)
                    }
                };
                (ok, *neg)
            }
            TokenFilter::VlmText { field, val, neg } => {
                let ok = match field {
                    VlmTextField::Any => {
                        let hit_enr = !ctx.lib.ai_enrichment_by_id.is_empty()
                            && ctx.lib.ai_enrichment_by_id.get(&m.id).is_some_and(|ae| {
                                contains_ignore_case(&ae.caption, val)
                                    || contains_ignore_case(&ae.style, val)
                                    || contains_ignore_case(&ae.lighting, val)
                                    || contains_ignore_case(&ae.mood, val)
                            });
                        hit_enr
                            || (!ctx.lib.shadow_tags_by_id.is_empty()
                                && ctx.lib.shadow_tags_by_id.get(&m.id).is_some_and(|st| {
                                    st.iter().any(|t| contains_ignore_case(t, val))
                                }))
                    }
                    VlmTextField::Caption => {
                        !ctx.lib.ai_enrichment_by_id.is_empty()
                            && ctx
                                .lib
                                .ai_enrichment_by_id
                                .get(&m.id)
                                .is_some_and(|ae| contains_ignore_case(&ae.caption, val))
                    }
                    VlmTextField::Style => {
                        !ctx.lib.ai_enrichment_by_id.is_empty()
                            && ctx
                                .lib
                                .ai_enrichment_by_id
                                .get(&m.id)
                                .is_some_and(|ae| contains_ignore_case(&ae.style, val))
                    }
                    VlmTextField::Lighting => {
                        !ctx.lib.ai_enrichment_by_id.is_empty()
                            && ctx
                                .lib
                                .ai_enrichment_by_id
                                .get(&m.id)
                                .is_some_and(|ae| contains_ignore_case(&ae.lighting, val))
                    }
                    VlmTextField::Mood => {
                        !ctx.lib.ai_enrichment_by_id.is_empty()
                            && ctx
                                .lib
                                .ai_enrichment_by_id
                                .get(&m.id)
                                .is_some_and(|ae| contains_ignore_case(&ae.mood, val))
                    }
                };
                (ok, *neg)
            }
            TokenFilter::LinkKind { mask, any, none, neg } => {
                let s_opt = if ctx.lib.rev_links_by_id.is_empty() {
                    None
                } else {
                    ctx.lib.rev_links_by_id.get(&m.id)
                };
                let ok = if *any {
                    s_opt.is_some_and(|s| s.link_count > 0)
                } else if *none {
                    s_opt.is_none_or(|s| s.link_count == 0)
                } else {
                    s_opt.is_some_and(|s| *mask != 0 && (s.link_kinds_mask & *mask) == *mask)
                };
                (ok, *neg)
            }
            TokenFilter::RevCount { op, target, neg } => {
                let cnt = if ctx.lib.rev_links_by_id.is_empty() {
                    0.0
                } else {
                    ctx.lib
                        .rev_links_by_id
                        .get(&m.id)
                        .map_or(0, |s| s.rev_count) as f64
                };
                (op.cmp_f64(cnt, *target), *neg)
            }
            TokenFilter::RevCountRange { lo, hi, neg } => {
                let cnt = if ctx.lib.rev_links_by_id.is_empty() {
                    0.0
                } else {
                    ctx.lib
                        .rev_links_by_id
                        .get(&m.id)
                        .map_or(0, |s| s.rev_count) as f64
                };
                (cnt >= *lo && cnt <= *hi, *neg)
            }
            TokenFilter::C2pa { mode, neg } => {
                let summary = if ctx.lib.c2pa_by_id.is_empty() {
                    None
                } else {
                    ctx.lib.c2pa_by_id.get(&m.id)
                };
                let has_trait = (m.effective_traits() & trait_bits::HAS_C2PA) != 0;
                let ok = match mode {
                    C2paFilterMode::Any => summary.is_some() || has_trait,
                    C2paFilterMode::Source(want) => {
                        let actual = summary
                            .map(|c| c.digital_source_type.as_str())
                            .unwrap_or(if has_trait { "unknown" } else { "none" });
                        actual.eq_ignore_ascii_case(want)
                    }
                    C2paFilterMode::Issuer(sub) => summary
                        .and_then(|c| c.issuer.as_deref())
                        .is_some_and(|iss| contains_ignore_case(iss, sub)),
                };
                (ok, *neg)
            }
            TokenFilter::HasSparse { kind, neg } => {
                let ok = match kind {
                    SparsePresenceKind::Links => {
                        !ctx.lib.rev_links_by_id.is_empty()
                            && ctx
                                .lib
                                .rev_links_by_id
                                .get(&m.id)
                                .is_some_and(|s| s.link_count > 0)
                    }
                    SparsePresenceKind::Revisions => {
                        !ctx.lib.rev_links_by_id.is_empty()
                            && ctx
                                .lib
                                .rev_links_by_id
                                .get(&m.id)
                                .is_some_and(|s| s.rev_count > 0)
                    }
                    SparsePresenceKind::Vlm => {
                        !ctx.lib.ai_enrichment_by_id.is_empty()
                            && ctx.lib.ai_enrichment_by_id.contains_key(&m.id)
                    }
                    SparsePresenceKind::Quality => {
                        !ctx.lib.quality_by_id.is_empty()
                            && ctx.lib.quality_by_id.contains_key(&m.id)
                    }
                    SparsePresenceKind::C2pa => {
                        (!ctx.lib.c2pa_by_id.is_empty() && ctx.lib.c2pa_by_id.contains_key(&m.id))
                            || (m.effective_traits() & trait_bits::HAS_C2PA) != 0
                    }
                };
                (ok, *neg)
            }
            TokenFilter::Comments { val, neg } => {
                let ok = contains_ignore_case(m.annotation.as_str(), val)
                    || (!ctx.lib.video_bookmark_text_by_id.is_empty()
                        && ctx
                            .lib
                            .video_bookmark_text_by_id
                            .get(&m.id)
                            .is_some_and(|b| contains_ignore_case(b, val)));
                (ok, *neg)
            }
        };
        if neg { !hit } else { hit }
    }
}

#[derive(Debug, Clone)]
enum QueryExpr {
    And(Vec<QueryExpr>),
    Or(Vec<QueryExpr>),
    Not(Box<QueryExpr>),
    Filter(TokenFilter),
    Term(String),
}

impl QueryExpr {
    fn collect_all_terms<'a>(&'a self, out: &mut Vec<&'a str>) {
        match self {
            QueryExpr::And(xs) | QueryExpr::Or(xs) => {
                for x in xs {
                    x.collect_all_terms(out);
                }
            }
            QueryExpr::Not(e) => e.collect_all_terms(out),
            QueryExpr::Term(t) => out.push(t.as_str()),
            QueryExpr::Filter(_) => {}
        }
    }

    fn matches(&self, m: &ItemRecord, ctx: &QueryEvalCtx<'_>) -> bool {
        match self {
            QueryExpr::And(xs) => xs.iter().all(|e| e.matches(m, ctx)),
            QueryExpr::Or(xs) => xs.iter().any(|e| e.matches(m, ctx)),
            QueryExpr::Not(e) => !e.matches(m, ctx),
            QueryExpr::Filter(tf) => tf.matches(m, ctx),
            QueryExpr::Term(t) => {
                if m.matches_free_text_term(t) {
                    return true;
                }
                if ctx.use_ocr && !ctx.lib.ocr_by_id.is_empty() {
                    if let Some(ocr) = ctx.lib.ocr_by_id.get(&m.id) {
                        if contains_ignore_case(ocr, t) {
                            return true;
                        }
                    }
                }
                if !ctx.lib.payload_text_by_id.is_empty() {
                    if let Some(body) = ctx.lib.payload_text_by_id.get(&m.id) {
                        if contains_ignore_case(body, t) {
                            return true;
                        }
                    }
                }
                if !ctx.lib.video_bookmark_text_by_id.is_empty() {
                    if let Some(notes) = ctx.lib.video_bookmark_text_by_id.get(&m.id) {
                        if contains_ignore_case(notes, t) {
                            return true;
                        }
                    }
                }
                if !ctx.lib.nfo_text_by_id.is_empty() {
                    if let Some(ntxt) = ctx.lib.nfo_text_by_id.get(&m.id) {
                        if contains_ignore_case(ntxt, t) {
                            return true;
                        }
                    }
                }
                if !ctx.lib.ai_enrichment_by_id.is_empty() {
                    if let Some(ae) = ctx.lib.ai_enrichment_by_id.get(&m.id) {
                        if contains_ignore_case(&ae.caption, t)
                            || contains_ignore_case(&ae.style, t)
                            || contains_ignore_case(&ae.lighting, t)
                            || contains_ignore_case(&ae.mood, t)
                        {
                            return true;
                        }
                    }
                }
                if !ctx.lib.shadow_tags_by_id.is_empty() {
                    if let Some(stags) = ctx.lib.shadow_tags_by_id.get(&m.id) {
                        if stags.iter().any(|st| contains_ignore_case(st, t)) {
                            return true;
                        }
                    }
                }
                if let Some(ref dm) = m.domain_meta {
                    if dm.font_family.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.font_license.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.code_lang.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.audio_key.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.audio_ucs_cat.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.aigc_arch.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.video_codec.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                        || dm.video_log_profile.as_deref().is_some_and(|s| contains_ignore_case(s, t))
                    {
                        return true;
                    }
                }
                if let Some(cth) = ctx.cold_text_hits {
                    if let Some(ids) = cth.get(t.as_str()) {
                        if ids.contains(m.id.as_str()) {
                            return true;
                        }
                    }
                }
                false
            }
        }
    }

    /// Collect positive terms guaranteed required at top level (conjuncts only, never inside OR/NOT)
    /// so SQLite FTS5 can safely pre-filter candidates without losing OR recall.
    fn collect_required_terms<'a>(&'a self, out: &mut Vec<&'a str>) {
        match self {
            QueryExpr::And(xs) => {
                for x in xs {
                    x.collect_required_terms(out);
                }
            }
            QueryExpr::Term(t) => out.push(t.as_str()),
            QueryExpr::Or(_) | QueryExpr::Not(_) | QueryExpr::Filter(_) => {}
        }
    }

    /// Collect top-level positive `tag:` / `ext:` filters guaranteed required at root AND.
    fn collect_required_filters<'a>(&'a self, out: &mut Vec<&'a TokenFilter>) {
        match self {
            QueryExpr::And(xs) => {
                for x in xs {
                    x.collect_required_filters(out);
                }
            }
            QueryExpr::Filter(tf) => out.push(tf),
            QueryExpr::Or(_) | QueryExpr::Not(_) | QueryExpr::Term(_) => {}
        }
    }
}

fn compile_token_filter(
    lead_neg: bool,
    f: &str,
    op: &str,
    raw: &str,
    lib: &Library,
    mcp_context: bool,
) -> Option<TokenFilter> {
    let cmp_op = CmpOp::parse(op);
    let neg = lead_neg ^ (cmp_op == CmpOp::Ne);
    match f {
        "tag" => {
            let expanded: Vec<String> = expand_tag_ontology_term(
                &raw.to_lowercase(),
                Some(&lib.tag_synonyms),
                Some(&lib.tag_parents),
            )
            .into_iter()
            .collect();
            let matcher = TagMatcher::from_expanded(expanded.clone());
            Some(TokenFilter::Tag { expanded, matcher, neg })
        }
        "name" | "url" | "annotation" | "prompt" | "model" | "generator" | "lora" | "seed"
        | "sampler" | "camera" | "lens" | "font" | "license" | "fontstyle" | "arch" => {
            let field = match f {
                "name" => StrField::Name,
                "url" => StrField::Url,
                "annotation" => StrField::Annotation,
                "prompt" => StrField::Prompt,
                "model" => StrField::Model,
                "generator" => StrField::Generator,
                "lora" => StrField::Lora,
                "seed" => StrField::Seed,
                "sampler" => StrField::Sampler,
                "camera" => StrField::Camera,
                "lens" => StrField::Lens,
                "font" => StrField::FontFamily,
                "license" => StrField::FontLicense,
                "fontstyle" => StrField::FontStyle,
                _ => StrField::AigcArch,
            };
            Some(TokenFilter::StrContains { field, val: raw.to_lowercase(), neg })
        }
        "person" => Some(TokenFilter::Person { val: raw.to_lowercase(), neg }),
        "triage" => parse_triage_val(raw).map(|val| TokenFilter::U8Eq { field: U8Field::Triage, val, neg }),
        "color" => {
            let target = if let Some(rgb) = hex_to_rgb(raw) {
                ColorTarget::HexLab(rgb_to_oklab(rgb))
            } else {
                ColorTarget::Bucket(raw.trim().to_ascii_lowercase())
            };
            Some(TokenFilter::Color { target, neg })
        }
        "type" => Some(TokenFilter::TypeGroup { group: raw.trim().to_ascii_lowercase(), neg }),
        "ext" => Some(TokenFilter::Ext { val: raw.to_lowercase(), neg }),
        "folder" => {
            let mut sc = lib.folder_scope(raw);
            if mcp_context {
                sc.retain(|fid| lib.is_folder_mcp_visible(fid));
            }
            Some(TokenFilter::Folder {
                raw: raw.to_string(),
                raw_low: raw.to_lowercase(),
                scope: if sc.is_empty() { None } else { Some(sc) },
                neg,
            })
        }
        "btime" | "mtime" | "createtime" | "timestamp" | "taken" => {
            parse_date_value(raw).map(|(lo, hi)| {
                let field = match f {
                    "btime" | "createtime" => DateField::Btime,
                    "taken" => DateField::TakenAt,
                    _ => DateField::Mtime,
                };
                TokenFilter::Date { field, op: cmp_op, lo: lo as f64, hi: hi as f64, neg }
            })
        }
        "domain" => AssetDomain::from_key(raw).map(|d| TokenFilter::U8Eq { field: U8Field::Domain, val: d as u8, neg }),
        "rep" | "representation" => {
            AssetRepresentation::from_key(raw).map(|r| TokenFilter::U8Eq { field: U8Field::Representation, val: r as u8, neg })
        }
        "subtype" => AssetSubtype::from_key(raw).map(|s| TokenFilter::U8Eq { field: U8Field::Subtype, val: s as u8, neg }),
        "compound" => CompoundKind::from_key(raw).map(|c| TokenFilter::U8Eq { field: U8Field::CompoundKind, val: c as u8, neg }),
        "trait" | "has" => {
            let rlow = raw.trim().to_ascii_lowercase();
            if matches!(rlow.as_str(), "markers" | "bookmarks" | "marker") {
                Some(TokenFilter::Num {
                    field: NumField::VideoBookmarks,
                    op: CmpOp::Gt,
                    target: 0.0,
                    neg,
                })
            } else if rlow == "log" {
                Some(TokenFilter::LogProfile {
                    val: String::new(),
                    norm_val: String::new(),
                    any: true,
                    neg,
                })
            } else if matches!(rlow.as_str(), "audio" | "sound") {
                Some(TokenFilter::HasAudio { want: true, neg })
            } else if matches!(rlow.as_str(), "transcript" | "subtitles" | "subtitle") {
                Some(TokenFilter::Trait {
                    bit: trait_bits::HAS_TRANSCRIPT | trait_bits::TIMED_SUBTITLE,
                    neg,
                })
            } else if matches!(rlow.as_str(), "links" | "link") {
                Some(TokenFilter::HasSparse {
                    kind: SparsePresenceKind::Links,
                    neg,
                })
            } else if matches!(rlow.as_str(), "revisions" | "revision" | "revs") {
                Some(TokenFilter::HasSparse {
                    kind: SparsePresenceKind::Revisions,
                    neg,
                })
            } else if rlow == "c2pa" {
                Some(TokenFilter::HasSparse {
                    kind: SparsePresenceKind::C2pa,
                    neg,
                })
            } else if matches!(rlow.as_str(), "vlm" | "ai_enrichment") {
                Some(TokenFilter::HasSparse {
                    kind: SparsePresenceKind::Vlm,
                    neg,
                })
            } else if rlow == "quality" {
                Some(TokenFilter::HasSparse {
                    kind: SparsePresenceKind::Quality,
                    neg,
                })
            } else {
                trait_bit_from_name(raw).map(|bit| TokenFilter::Trait { bit, neg })
            }
        }
        "codec" => Some(TokenFilter::VideoCodec {
            val: raw.trim().to_ascii_lowercase(),
            neg,
        }),
        "ratio" => Some(TokenFilter::AspectRatio {
            target: compile_aspect_ratio(raw),
            neg,
        }),
        "res" => resolution_tier_name_to_rank(raw).map(|rank| TokenFilter::ResolutionTier {
            rank,
            op: cmp_op,
            neg: lead_neg,
        }),
        "hasaudio" => parse_bool_flag(raw).map(|want| TokenFilter::HasAudio { want, neg }),
        "silent" | "mute" => parse_bool_flag(raw).map(|s| TokenFilter::HasAudio { want: !s, neg }),
        "log" => {
            let rlow = raw.trim().to_ascii_lowercase();
            if matches!(rlow.as_str(), "any" | "1" | "true" | "yes") {
                Some(TokenFilter::LogProfile {
                    val: String::new(),
                    norm_val: String::new(),
                    any: true,
                    neg,
                })
            } else if matches!(rlow.as_str(), "0" | "false" | "no" | "none") {
                Some(TokenFilter::LogProfile {
                    val: String::new(),
                    norm_val: String::new(),
                    any: true,
                    neg: !neg,
                })
            } else {
                let norm_val: String = rlow.chars().filter(|c| c.is_alphanumeric()).collect();
                Some(TokenFilter::LogProfile {
                    val: rlow,
                    norm_val,
                    any: false,
                    neg,
                })
            }
        }
        "bitrate" => {
            let parse_br = |part: &str| -> Option<f64> {
                let s = part.trim().to_ascii_lowercase();
                if let Some(p) = s.strip_suffix("mbps").or_else(|| s.strip_suffix('m')) {
                    return p.trim().parse::<f64>().ok().map(|v| v * 1000.0);
                }
                if let Some(p) = s.strip_suffix("kbps").or_else(|| s.strip_suffix('k')) {
                    return p.trim().parse::<f64>().ok();
                }
                s.parse::<f64>().ok().map(|v| v * 1000.0)
            };
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((a, b)) = raw.trim().split_once("..") {
                    if let (Some(lo), Some(hi)) = (parse_br(a), parse_br(b)) {
                        return Some(TokenFilter::NumRange {
                            field: NumField::VideoBitrateKbps,
                            lo: lo.min(hi),
                            hi: lo.max(hi),
                            neg,
                        });
                    }
                }
            }
            parse_br(raw).map(|target| TokenFilter::Num {
                field: NumField::VideoBitrateKbps,
                op: cmp_op,
                target,
                neg: lead_neg,
            })
        }
        "lang" => Some(TokenFilter::CodeLang { val: raw.to_lowercase(), neg }),
        "key" => Some(TokenFilter::AudioKey {
            val: raw.to_lowercase(),
            camelot: normalize_key_to_camelot(raw),
            neg,
        }),
        "ucs" => Some(TokenFilter::AudioUcs { val: raw.to_lowercase(), neg }),
        "site" => {
            let h = extract_url_host_raw(raw)
                .map(str::to_ascii_lowercase)
                .unwrap_or_else(|| raw.trim().trim_start_matches('.').to_ascii_lowercase());
            if h.is_empty() {
                None
            } else {
                let dot_host = format!(".{h}");
                Some(TokenFilter::Site { host: h, dot_host, neg })
            }
        }
        "pbr" => {
            let rlow = raw.trim().to_ascii_lowercase();
            if matches!(rlow.as_str(), "any" | "1" | "true" | "yes") {
                Some(TokenFilter::PbrSlot { mask: 0, any: true, neg })
            } else {
                let mut mask = 0u16;
                for part in rlow.split([',', '+', '|']) {
                    let p = part.trim();
                    if p.is_empty() {
                        continue;
                    }
                    if let Some(b) = pbr_slot_name_to_mask(p) {
                        mask |= b;
                    } else {
                        return None;
                    }
                }
                (mask != 0).then_some(TokenFilter::PbrSlot { mask, any: false, neg })
            }
        }
        "cjk" => {
            let mask = match raw.trim().to_ascii_lowercase().as_str() {
                "sc" | "zh-hans" | "cn" => 1 << 0,
                "tc" | "zh-hant" | "tw" | "hk" => 1 << 1,
                "jp" | "ja" => 1 << 2,
                "kr" | "ko" => 1 << 3,
                "1" | "true" | "yes" | "any" => 0xFF,
                _ => return None,
            };
            Some(TokenFilter::FontCjk { mask, neg })
        }
        "duration" => {
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((lo, hi)) = parse_num_range(raw, true) {
                    return Some(TokenFilter::NumRange {
                        field: NumField::Duration,
                        lo,
                        hi,
                        neg,
                    });
                }
            }
            parse_duration_filter(raw).map(|target| TokenFilter::Num {
                field: NumField::Duration,
                op: cmp_op,
                target,
                neg: lead_neg,
            })
        }
        "unwatched" => parse_bool_flag(raw).map(|u| TokenFilter::Watched { want: !u, neg }),
        "watched" => parse_bool_flag(raw).map(|want| TokenFilter::Watched { want, neg }),
        "playcount" => {
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((lo, hi)) = parse_num_range(raw, false) {
                    return Some(TokenFilter::PlayCountRange { lo, hi, neg });
                }
            }
            parse_num_filter(raw).map(|target| TokenFilter::PlayCount {
                op: cmp_op,
                target,
                neg: lead_neg,
            })
        }
        "lastviewed" => {
            let parse_days = |part: &str| -> Option<f64> {
                let s = part.trim().to_ascii_lowercase();
                let num = s
                    .strip_suffix("days")
                    .or_else(|| s.strip_suffix("day"))
                    .or_else(|| s.strip_suffix('d'))
                    .unwrap_or(&s)
                    .trim();
                num.parse::<f64>().ok().filter(|v| v.is_finite() && *v >= 0.0)
            };
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((a, b)) = raw.trim().split_once("..") {
                    if let (Some(lo), Some(hi)) = (parse_days(a), parse_days(b)) {
                        return Some(TokenFilter::LastViewedDaysRange {
                            lo: lo.min(hi),
                            hi: lo.max(hi),
                            neg,
                        });
                    }
                }
            }
            parse_days(raw).map(|target_days| TokenFilter::LastViewedDays {
                op: cmp_op,
                target_days,
                neg: lead_neg,
            })
        }
        "aesthetic" | "sharp" | "sharpness" | "blur" => {
            let qf = match f {
                "aesthetic" => QualNumField::Aesthetic,
                "blur" => QualNumField::Blur,
                _ => QualNumField::Sharp,
            };
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((lo, hi)) = parse_num_range(raw, false) {
                    return Some(TokenFilter::QualNumRange {
                        field: qf,
                        lo,
                        hi,
                        neg,
                    });
                }
            }
            parse_num_filter(raw).map(|target| TokenFilter::QualNum {
                field: qf,
                op: cmp_op,
                target,
                neg: lead_neg,
            })
        }
        "is" => {
            let rlow = raw.trim().to_ascii_lowercase();
            match rlow.as_str() {
                "blur" | "blurry" => Some(TokenFilter::QualFlag {
                    flag: QualFlagKind::Blur,
                    neg,
                }),
                "eyesclosed" | "eyes_closed" | "eyes-closed" | "blink" => {
                    Some(TokenFilter::QualFlag {
                        flag: QualFlagKind::EyesClosed,
                        neg,
                    })
                }
                "utility" | "junk" => Some(TokenFilter::QualFlag {
                    flag: QualFlagKind::Utility,
                    neg,
                }),
                "missing" => Some(TokenFilter::QualFlag {
                    flag: QualFlagKind::Missing,
                    neg,
                }),
                "c2pa" => Some(TokenFilter::HasSparse {
                    kind: SparsePresenceKind::C2pa,
                    neg,
                }),
                "watched" => Some(TokenFilter::Watched { want: true, neg }),
                "unwatched" => Some(TokenFilter::Watched { want: false, neg }),
                _ => None,
            }
        }
        "vlm" | "caption" | "style" | "lighting" | "mood" => {
            let field = match f {
                "caption" => VlmTextField::Caption,
                "style" => VlmTextField::Style,
                "lighting" => VlmTextField::Lighting,
                "mood" => VlmTextField::Mood,
                _ => VlmTextField::Any,
            };
            Some(TokenFilter::VlmText {
                field,
                val: raw.to_lowercase(),
                neg,
            })
        }
        "link" => {
            let rlow = raw.trim().to_ascii_lowercase();
            if matches!(rlow.as_str(), "any" | "1" | "true" | "yes") {
                Some(TokenFilter::LinkKind {
                    mask: 0,
                    any: true,
                    none: false,
                    neg,
                })
            } else if matches!(rlow.as_str(), "none" | "0" | "false" | "no") {
                Some(TokenFilter::LinkKind {
                    mask: 0,
                    any: false,
                    none: true,
                    neg,
                })
            } else {
                let mut mask = 0u8;
                for part in rlow.split([',', '+', '|']) {
                    let p = part.trim();
                    if p.is_empty() {
                        continue;
                    }
                    if let Some(b) = link_kind_bit(p) {
                        mask |= b;
                    } else {
                        return None;
                    }
                }
                (mask != 0).then_some(TokenFilter::LinkKind {
                    mask,
                    any: false,
                    none: false,
                    neg,
                })
            }
        }
        "revs" | "revisions" => {
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((lo, hi)) = parse_num_range(raw, false) {
                    return Some(TokenFilter::RevCountRange { lo, hi, neg });
                }
            }
            parse_num_filter(raw).map(|target| TokenFilter::RevCount {
                op: cmp_op,
                target,
                neg: lead_neg,
            })
        }
        "c2pa" => {
            let rlow = raw.trim().to_ascii_lowercase();
            if matches!(rlow.as_str(), "any" | "1" | "true" | "yes") {
                Some(TokenFilter::C2pa {
                    mode: C2paFilterMode::Any,
                    neg,
                })
            } else if rlow == "no" {
                Some(TokenFilter::C2pa {
                    mode: C2paFilterMode::Source("none"),
                    neg,
                })
            } else if let Some(src) = normalize_c2pa_source(&rlow) {
                Some(TokenFilter::C2pa {
                    mode: C2paFilterMode::Source(src),
                    neg,
                })
            } else {
                Some(TokenFilter::C2pa {
                    mode: C2paFilterMode::Issuer(raw.to_lowercase()),
                    neg,
                })
            }
        }
        "comments" => Some(TokenFilter::Comments {
            val: raw.to_lowercase(),
            neg,
        }),
        _ => {
            let nf = match f {
                "star" => NumField::Star,
                "w" => NumField::Width,
                "h" => NumField::Height,
                "px" => NumField::Px,
                "steps" => NumField::Steps,
                "cfg" => NumField::Cfg,
                "iso" => NumField::Iso,
                "aperture" => NumField::Aperture,
                "shutter" => NumField::Shutter,
                "focal" | "focallength" => NumField::FocalLength,
                "members" => NumField::Members,
                "bpm" => NumField::Bpm,
                "lufs" => NumField::Lufs,
                "tris" | "triangles" => NumField::MeshTriangles,
                "pages" => NumField::PageCount,
                "fps" => NumField::VideoFps,
                "markers" | "bookmarks" => NumField::VideoBookmarks,
                _ => NumField::Size,
            };
            if matches!(cmp_op, CmpOp::Eq | CmpOp::Ne) {
                if let Some((lo, hi)) = parse_num_range(raw, false) {
                    return Some(TokenFilter::NumRange {
                        field: nf,
                        lo,
                        hi,
                        neg,
                    });
                }
            }
            parse_num_filter(raw).map(|target| TokenFilter::Num {
                field: nf,
                op: cmp_op,
                target,
                neg: lead_neg,
            })
        }
    }
}

const MAX_QUERY_DEPTH: usize = 64;

struct QueryParser<'a> {
    tokens: Vec<String>,
    pos: usize,
    depth: usize,
    lib: &'a Library,
    mcp_context: bool,
}

impl<'a> QueryParser<'a> {
    fn parse(qs: &str, lib: &'a Library, mcp_context: bool) -> Option<QueryExpr> {
        let tokens = split_query(qs);
        if tokens.is_empty() {
            return None;
        }
        let mut p = Self {
            tokens,
            pos: 0,
            depth: 0,
            lib,
            mcp_context,
        };
        let expr = p.parse_or();
        // If stray closing parens remained, consume any remaining atoms into root AND
        let mut extras = Vec::new();
        while p.pos < p.tokens.len() {
            if p.tokens[p.pos] == ")" {
                p.pos += 1;
                continue;
            }
            if let Some(e) = p.parse_or() {
                extras.push(e);
            } else {
                p.pos += 1;
            }
        }
        if extras.is_empty() {
            expr
        } else {
            let mut all = Vec::with_capacity(1 + extras.len());
            if let Some(first) = expr {
                all.push(first);
            }
            all.extend(extras);
            Some(if all.len() == 1 {
                all.pop().unwrap()
            } else {
                QueryExpr::And(all)
            })
        }
    }

    fn parse_or(&mut self) -> Option<QueryExpr> {
        let first = self.parse_and()?;
        let mut branches = vec![first];
        while self.pos < self.tokens.len() {
            let tok = self.tokens[self.pos].as_str();
            if tok == "OR" || tok == "||" {
                self.pos += 1;
                if let Some(rhs) = self.parse_and() {
                    branches.push(rhs);
                }
            } else {
                break;
            }
        }
        Some(if branches.len() == 1 {
            branches.pop().unwrap()
        } else {
            QueryExpr::Or(branches)
        })
    }

    fn parse_and(&mut self) -> Option<QueryExpr> {
        let mut factors = Vec::new();
        while self.pos < self.tokens.len() {
            let tok = self.tokens[self.pos].as_str();
            if tok == ")" || tok == "OR" || tok == "||" {
                break;
            }
            if tok == "AND" || tok == "&&" {
                self.pos += 1;
                continue;
            }
            if let Some(atom) = self.parse_atom() {
                factors.push(atom);
            }
        }
        if factors.is_empty() {
            None
        } else if factors.len() == 1 {
            factors.pop()
        } else {
            Some(QueryExpr::And(factors))
        }
    }

    fn parse_atom(&mut self) -> Option<QueryExpr> {
        if self.pos >= self.tokens.len() {
            return None;
        }
        let tok = self.tokens[self.pos].clone();
        self.pos += 1;
        if tok == "(" {
            if self.depth >= MAX_QUERY_DEPTH {
                return None;
            }
            self.depth += 1;
            let inner = self.parse_or();
            self.depth -= 1;
            if self.pos < self.tokens.len() && self.tokens[self.pos] == ")" {
                self.pos += 1;
            }
            return inner;
        }
        if tok == "-(" {
            if self.depth >= MAX_QUERY_DEPTH {
                return None;
            }
            self.depth += 1;
            let inner = self.parse_or();
            self.depth -= 1;
            if self.pos < self.tokens.len() && self.tokens[self.pos] == ")" {
                self.pos += 1;
            }
            return inner.map(|e| QueryExpr::Not(Box::new(e)));
        }
        if tok == "NOT" && self.pos < self.tokens.len() {
            let mut neg = true;
            while self.pos < self.tokens.len() && self.tokens[self.pos] == "NOT" {
                self.pos += 1;
                neg = !neg;
            }
            if self.pos >= self.tokens.len() || self.depth >= MAX_QUERY_DEPTH {
                return None;
            }
            self.depth += 1;
            let inner = self.parse_atom();
            self.depth -= 1;
            return inner.map(|e| if neg { QueryExpr::Not(Box::new(e)) } else { e });
        }
        if let Some(cap) = FILTER_RE.captures(&tok) {
            let lead_neg = cap.get(1).is_some();
            let field = cap[2].to_ascii_lowercase();
            let op = &cap[3];
            let raw = &cap[4];
            if let Some(tf) = compile_token_filter(lead_neg, &field, op, raw, self.lib, self.mcp_context) {
                return Some(QueryExpr::Filter(tf));
            }
            // Malformed filter value (e.g. non-numeric star:abc) -> ignore cleanly (matches prior behavior)
            return None;
        }
        Some(QueryExpr::Term(tok.to_lowercase()))
    }
}

#[derive(Debug, Clone, Default)]
pub struct QueryParams<'a> {
    pub folder: Option<&'a str>,
    pub tag: Option<&'a str>,
    pub ext: Option<&'a str>,
    pub q: Option<&'a str>,
    pub sort: &'a str,
    pub offset: usize,
    pub limit: Option<usize>,
    pub include_deleted: bool,
    pub deleted_only: bool,
    pub untagged: bool,
    pub unfiled: bool,
    pub ids: Option<&'a [String]>,
    pub missing: bool,
    pub conditions: Option<&'a serde_json::Value>,
    pub need_bytes: bool,
    /// When `true`, strictly masks all `PRIVACY_NO_MCP` assets and `mcp_visible = 0` folders.
    pub mcp_context: bool,
    /// When `true`, skips sorting and row materialization — returns `(vec![], total, total_bytes)`.
    pub count_only: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SortField {
    Btime,
    Mtime,
    Name,
    Ext,
    Size,
    Px,
    Star,
    Duration,
    Color,
    Random,
    Relevance,
    Members,
    Domain,
    Bpm,
    Lufs,
    MeshTriangles,
    PageCount,
    PlayCount,
    LastViewed,
}

/// Deterministic zero-allocation 64-bit mixing function used by `random_seed_<u64>` sorting.
#[inline]
pub fn splitmix64(mut x: u64) -> u64 {
    x = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
    x = (x ^ (x >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
    x = (x ^ (x >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
    x ^ (x >> 31)
}

/// Extract an explicit `<u64>` shuffle seed from `random_seed_<u64>` sort strings.
#[inline]
pub fn parse_random_seed(sort: &str) -> Option<u64> {
    sort.strip_prefix("random_seed_")?.parse::<u64>().ok()
}

pub fn parse_sort(sort: &str) -> (SortField, bool) {
    let (f, dir) = match sort.split_once('_') {
        Some((a, b)) => (a, b),
        None => (sort, "desc"),
    };
    let field = match f {
        "btime" => SortField::Btime,
        "mtime" => SortField::Mtime,
        "name" => SortField::Name,
        "ext" => SortField::Ext,
        "size" => SortField::Size,
        "px" => SortField::Px,
        "star" => SortField::Star,
        "duration" => SortField::Duration,
        "color" => SortField::Color,
        "random" => SortField::Random,
        "relevance" => SortField::Relevance,
        "members" => SortField::Members,
        "domain" => SortField::Domain,
        "bpm" => SortField::Bpm,
        "lufs" => SortField::Lufs,
        "tris" | "triangles" => SortField::MeshTriangles,
        "pages" => SortField::PageCount,
        "playcount" => SortField::PlayCount,
        "lastviewed" => SortField::LastViewed,
        _ => return (SortField::Btime, false),
    };
    let asc = dir == "asc";
    (field, asc)
}

#[inline]
pub fn cmp_items(a: &ItemRecord, b: &ItemRecord, field: SortField, asc: bool) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    match field {
        SortField::Bpm => {
            let ba = a.domain_meta.as_deref().and_then(|d| d.audio_bpm);
            let bb = b.domain_meta.as_deref().and_then(|d| d.audio_bpm);
            return match (ba, bb) {
                (Some(x), Some(y)) => {
                    let ord = x.total_cmp(&y);
                    let dir = if asc { ord } else { ord.reverse() };
                    dir.then_with(|| a.name_lower().cmp(b.name_lower()))
                }
                (Some(_), None) => Ordering::Less,
                (None, Some(_)) => Ordering::Greater,
                (None, None) => a.name_lower().cmp(b.name_lower()),
            };
        }
        SortField::Lufs => {
            let la = a.domain_meta.as_deref().and_then(|d| d.audio_lufs);
            let lb = b.domain_meta.as_deref().and_then(|d| d.audio_lufs);
            return match (la, lb) {
                (Some(x), Some(y)) => {
                    let ord = x.total_cmp(&y);
                    let dir = if asc { ord } else { ord.reverse() };
                    dir.then_with(|| a.name_lower().cmp(b.name_lower()))
                }
                (Some(_), None) => Ordering::Less,
                (None, Some(_)) => Ordering::Greater,
                (None, None) => a.name_lower().cmp(b.name_lower()),
            };
        }
        SortField::MeshTriangles => {
            let ta = a.domain_meta.as_deref().and_then(|d| d.mesh_triangles);
            let tb = b.domain_meta.as_deref().and_then(|d| d.mesh_triangles);
            return match (ta, tb) {
                (Some(x), Some(y)) => {
                    let ord = x.cmp(&y);
                    let dir = if asc { ord } else { ord.reverse() };
                    dir.then_with(|| a.name_lower().cmp(b.name_lower()))
                }
                (Some(_), None) => Ordering::Less,
                (None, Some(_)) => Ordering::Greater,
                (None, None) => a.name_lower().cmp(b.name_lower()),
            };
        }
        SortField::PageCount => {
            let pa = a.domain_meta.as_deref().and_then(|d| d.page_count);
            let pb = b.domain_meta.as_deref().and_then(|d| d.page_count);
            return match (pa, pb) {
                (Some(x), Some(y)) => {
                    let ord = x.cmp(&y);
                    let dir = if asc { ord } else { ord.reverse() };
                    dir.then_with(|| a.name_lower().cmp(b.name_lower()))
                }
                (Some(_), None) => Ordering::Less,
                (None, Some(_)) => Ordering::Greater,
                (None, None) => a.name_lower().cmp(b.name_lower()),
            };
        }
        _ => {}
    }
    let raw = match field {
        SortField::Btime => a.btime.unwrap_or(0).cmp(&b.btime.unwrap_or(0)),
        SortField::Mtime => a.mtime_opt().unwrap_or(0).cmp(&b.mtime_opt().unwrap_or(0)),
        SortField::Name => a.name_lower().cmp(b.name_lower()),
        SortField::Ext => a.ext_lower.cmp(&b.ext_lower).then_with(|| a.name_lower().cmp(b.name_lower())),
        SortField::Size => a.size.unwrap_or(0).cmp(&b.size.unwrap_or(0)),
        SortField::Px => a.px.total_cmp(&b.px),
        SortField::Star => a.star.unwrap_or(0).cmp(&b.star.unwrap_or(0)),
        SortField::Duration => a.duration.unwrap_or(0.0).total_cmp(&b.duration.unwrap_or(0.0)),
        SortField::Members => a.compound_count.cmp(&b.compound_count).then_with(|| a.name_lower().cmp(b.name_lower())),
        SortField::Domain => (a.effective_domain() as u8).cmp(&(b.effective_domain() as u8)).then_with(|| a.name_lower().cmp(b.name_lower())),
        SortField::Color
        | SortField::Random
        | SortField::Relevance
        | SortField::Bpm
        | SortField::Lufs
        | SortField::MeshTriangles
        | SortField::PageCount
        | SortField::PlayCount
        | SortField::LastViewed => Ordering::Equal,
    };
    if asc { raw } else { raw.reverse() }
}

/// Library-aware comparator supporting `SortField::Color` (OKLCH sort keys) and
/// watch-footprint sorts (`SortField::PlayCount`, `SortField::LastViewed`).
#[inline]
pub fn cmp_items_lib(
    lib: &Library,
    a: &ItemRecord,
    b: &ItemRecord,
    field: SortField,
    asc: bool,
) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    if field == SortField::Color {
        let ka = lib.color_keys.get(a.order_pos).copied().unwrap_or(u32::MAX);
        let kb = lib.color_keys.get(b.order_pos).copied().unwrap_or(u32::MAX);
        match (ka == u32::MAX, kb == u32::MAX) {
            (true, true) => return a.order_pos.cmp(&b.order_pos),
            (true, false) => return Ordering::Greater,
            (false, true) => return Ordering::Less,
            (false, false) => {
                let ord = if asc { ka.cmp(&kb) } else { kb.cmp(&ka) };
                return ord.then_with(|| a.order_pos.cmp(&b.order_pos));
            }
        }
    }
    if field == SortField::PlayCount {
        if lib.watch_stats_by_id.is_empty() {
            return a.order_pos.cmp(&b.order_pos);
        }
        let pa = lib.watch_stats_by_id.get(&a.id).map_or(0, |s| s.pc);
        let pb = lib.watch_stats_by_id.get(&b.id).map_or(0, |s| s.pc);
        let ord = if asc { pa.cmp(&pb) } else { pb.cmp(&pa) };
        return ord.then_with(|| a.order_pos.cmp(&b.order_pos));
    }
    if field == SortField::LastViewed {
        if lib.watch_stats_by_id.is_empty() {
            return a.order_pos.cmp(&b.order_pos);
        }
        let la = lib.watch_stats_by_id.get(&a.id).map(|s| s.lv).filter(|&v| v > 0);
        let lb = lib.watch_stats_by_id.get(&b.id).map(|s| s.lv).filter(|&v| v > 0);
        return match (la, lb) {
            (Some(x), Some(y)) => {
                let ord = if asc { x.cmp(&y) } else { y.cmp(&x) };
                ord.then_with(|| a.order_pos.cmp(&b.order_pos))
            }
            (Some(_), None) => Ordering::Less,
            (None, Some(_)) => Ordering::Greater,
            (None, None) => a.order_pos.cmp(&b.order_pos),
        };
    }
    cmp_items(a, b, field, asc)
}

/// Zero-allocation stack wrapper pairing an `ItemRecord` with `Library`'s sparse RAM maps
/// so `trove-conditions` can evaluate watch stats, comments/bookmarks, vision quality, VLM
/// enrichment, lineage/revisions, and C2PA provenance without bloating `ItemRecord` (424 B).
struct ItemWithSparse<'a> {
    rec: &'a ItemRecord,
    lib: &'a Library,
}

impl EvalItem for ItemWithSparse<'_> {
    fn item_name(&self) -> &str { self.rec.item_name() }
    fn item_name_lower(&self) -> Option<&str> { self.rec.item_name_lower() }
    fn item_url(&self) -> &str { self.rec.item_url() }
    fn item_annotation(&self) -> &str { self.rec.item_annotation() }
    fn item_ext(&self) -> &str { self.rec.item_ext() }
    fn item_ext_lower(&self) -> Option<&str> { self.rec.item_ext_lower() }
    fn item_star(&self) -> Option<i64> { self.rec.item_star() }
    fn item_width(&self) -> f64 { self.rec.item_width() }
    fn item_height(&self) -> f64 { self.rec.item_height() }
    fn item_size(&self) -> f64 { self.rec.item_size() }
    fn item_duration(&self) -> Option<f64> { self.rec.item_duration() }
    fn item_btime(&self) -> Option<f64> { self.rec.item_btime() }
    fn item_mtime(&self) -> Option<f64> { self.rec.item_mtime() }
    fn item_tags(&self) -> &[String] { self.rec.item_tags() }
    fn item_tags_lower(&self) -> Option<&[String]> { self.rec.item_tags_lower() }
    fn item_folders(&self) -> &[String] { self.rec.item_folders() }
    fn item_people(&self) -> &[String] { self.rec.item_people() }
    fn item_palettes(&self) -> &[([u8; 3], f64)] { self.rec.item_palettes() }
    fn item_palettes_compact(&self) -> Option<&[([u8; 3], u16)]> { self.rec.item_palettes_compact() }
    fn item_dominant_rgb(&self) -> Option<[u8; 3]> { self.rec.item_dominant_rgb() }
    fn item_exif_camera(&self) -> Option<&str> { self.rec.item_exif_camera() }
    fn item_exif_lens(&self) -> Option<&str> { self.rec.item_exif_lens() }
    fn item_exif_iso(&self) -> Option<f64> { self.rec.item_exif_iso() }
    fn item_exif_aperture(&self) -> Option<f64> { self.rec.item_exif_aperture() }
    fn item_exif_focal_length(&self) -> Option<f64> { self.rec.item_exif_focal_length() }
    fn item_exif_shutter(&self) -> Option<f64> { self.rec.item_exif_shutter() }
    fn item_exif_taken_at_ms(&self) -> Option<f64> { self.rec.item_exif_taken_at_ms() }
    fn item_exif_has_gps(&self) -> bool { self.rec.item_exif_has_gps() }
    fn item_exif_color_space(&self) -> Option<&str> { self.rec.item_exif_color_space() }
    fn item_ai_prompt(&self) -> Option<&str> { self.rec.item_ai_prompt() }
    fn item_ai_model(&self) -> Option<&str> { self.rec.item_ai_model() }
    fn item_ai_generator(&self) -> Option<&str> { self.rec.item_ai_generator() }
    fn item_ai_sampler(&self) -> Option<&str> { self.rec.item_ai_sampler() }
    fn item_ai_seed(&self) -> Option<&str> { self.rec.item_ai_seed() }
    fn item_ai_steps(&self) -> Option<f64> { self.rec.item_ai_steps() }
    fn item_ai_cfg(&self) -> Option<f64> { self.rec.item_ai_cfg() }
    fn item_ai_loras(&self) -> &[String] { self.rec.item_ai_loras() }
    fn item_triage(&self) -> u8 { self.rec.item_triage() }
    fn item_is_missing(&self) -> bool { self.rec.item_is_missing() }
    fn item_ai_privacy_blocked(&self) -> bool { self.rec.item_ai_privacy_blocked() }
    fn item_domain(&self) -> u8 { self.rec.item_domain() }
    fn item_representation(&self) -> u8 { self.rec.item_representation() }
    fn item_subtype(&self) -> u8 { self.rec.item_subtype() }
    fn item_traits(&self) -> u64 { self.rec.item_traits() }
    fn item_compound_kind(&self) -> u8 { self.rec.item_compound_kind() }
    fn item_member_count(&self) -> u16 { self.rec.item_member_count() }
    fn item_font_family(&self) -> Option<&str> { self.rec.item_font_family() }
    fn item_font_style(&self) -> Option<&str> { self.rec.item_font_style() }
    fn item_font_license(&self) -> Option<&str> { self.rec.item_font_license() }
    fn item_font_cjk_mask(&self) -> u8 { self.rec.item_font_cjk_mask() }
    fn item_font_activated(&self) -> bool { self.rec.item_font_activated() }
    fn item_audio_bpm(&self) -> Option<f64> { self.rec.item_audio_bpm() }
    fn item_audio_key(&self) -> Option<&str> { self.rec.item_audio_key() }
    fn item_audio_lufs(&self) -> Option<f64> { self.rec.item_audio_lufs() }
    fn item_audio_ucs(&self) -> Option<&str> { self.rec.item_audio_ucs() }
    fn item_mesh_triangles(&self) -> Option<f64> { self.rec.item_mesh_triangles() }
    fn item_pbr_slots_mask(&self) -> u16 { self.rec.item_pbr_slots_mask() }
    fn item_aigc_arch(&self) -> Option<&str> { self.rec.item_aigc_arch() }
    fn item_code_lang(&self) -> Option<&str> { self.rec.item_code_lang() }
    fn item_page_count(&self) -> Option<f64> { self.rec.item_page_count() }
    fn item_video_fps(&self) -> Option<f64> { self.rec.item_video_fps() }
    fn item_video_codec(&self) -> Option<&str> { self.rec.item_video_codec() }
    fn item_video_log_profile(&self) -> Option<&str> { self.rec.item_video_log_profile() }
    fn item_video_bitrate_kbps(&self) -> Option<f64> { self.rec.item_video_bitrate_kbps() }
    fn item_video_has_audio(&self) -> Option<bool> { self.rec.item_video_has_audio() }
    fn item_video_bookmark_count(&self) -> u16 { self.rec.item_video_bookmark_count() }
    fn item_play_count(&self) -> u32 {
        if self.lib.watch_stats_by_id.is_empty() {
            0
        } else {
            self.lib.watch_stats_by_id.get(&self.rec.id).map_or(0, |s| s.pc)
        }
    }
    fn item_last_viewed_at_ms(&self) -> Option<i64> {
        if self.lib.watch_stats_by_id.is_empty() {
            None
        } else {
            self.lib
                .watch_stats_by_id
                .get(&self.rec.id)
                .map(|s| s.lv)
                .filter(|&v| v > 0)
        }
    }
    fn item_video_bookmark_text(&self) -> Option<&str> {
        if self.lib.video_bookmark_text_by_id.is_empty() {
            None
        } else {
            self.lib
                .video_bookmark_text_by_id
                .get(&self.rec.id)
                .map(String::as_str)
        }
    }
    fn item_qual_aesthetic(&self) -> Option<f64> {
        if self.lib.quality_by_id.is_empty() {
            None
        } else {
            self.lib
                .quality_by_id
                .get(&self.rec.id)
                .and_then(|q| q.aesthetic_score)
                .map(f64::from)
        }
    }
    fn item_qual_sharp(&self) -> Option<f64> {
        if self.lib.quality_by_id.is_empty() {
            None
        } else {
            self.lib
                .quality_by_id
                .get(&self.rec.id)
                .and_then(|q| q.sharp_score)
                .map(f64::from)
        }
    }
    fn item_qual_blur(&self) -> Option<f64> {
        if self.lib.quality_by_id.is_empty() {
            None
        } else {
            self.lib
                .quality_by_id
                .get(&self.rec.id)
                .and_then(|q| q.blur_score)
                .map(f64::from)
        }
    }
    fn item_qual_eyes_closed(&self) -> bool {
        !self.lib.quality_by_id.is_empty()
            && self
                .lib
                .quality_by_id
                .get(&self.rec.id)
                .is_some_and(|q| q.eyes_closed)
    }
    fn item_qual_is_utility(&self) -> bool {
        !self.lib.quality_by_id.is_empty()
            && self
                .lib
                .quality_by_id
                .get(&self.rec.id)
                .is_some_and(|q| q.is_utility)
    }
    fn item_vlm_caption(&self) -> Option<&str> {
        if self.lib.ai_enrichment_by_id.is_empty() {
            None
        } else {
            self.lib
                .ai_enrichment_by_id
                .get(&self.rec.id)
                .map(|e| e.caption.as_str())
                .filter(|s| !s.is_empty())
        }
    }
    fn item_vlm_style(&self) -> Option<&str> {
        if self.lib.ai_enrichment_by_id.is_empty() {
            None
        } else {
            self.lib
                .ai_enrichment_by_id
                .get(&self.rec.id)
                .map(|e| e.style.as_str())
                .filter(|s| !s.is_empty())
        }
    }
    fn item_vlm_lighting(&self) -> Option<&str> {
        if self.lib.ai_enrichment_by_id.is_empty() {
            None
        } else {
            self.lib
                .ai_enrichment_by_id
                .get(&self.rec.id)
                .map(|e| e.lighting.as_str())
                .filter(|s| !s.is_empty())
        }
    }
    fn item_vlm_mood(&self) -> Option<&str> {
        if self.lib.ai_enrichment_by_id.is_empty() {
            None
        } else {
            self.lib
                .ai_enrichment_by_id
                .get(&self.rec.id)
                .map(|e| e.mood.as_str())
                .filter(|s| !s.is_empty())
        }
    }
    fn item_link_kinds_mask(&self) -> u8 {
        if self.lib.rev_links_by_id.is_empty() {
            0
        } else {
            self.lib
                .rev_links_by_id
                .get(&self.rec.id)
                .map_or(0, |s| s.link_kinds_mask)
        }
    }
    fn item_revision_count(&self) -> u16 {
        if self.lib.rev_links_by_id.is_empty() {
            0
        } else {
            self.lib
                .rev_links_by_id
                .get(&self.rec.id)
                .map_or(0, |s| s.rev_count)
        }
    }
    fn item_c2pa_source(&self) -> &str {
        if !self.lib.c2pa_by_id.is_empty() {
            if let Some(c) = self.lib.c2pa_by_id.get(&self.rec.id) {
                return c.digital_source_type.as_str();
            }
        }
        if (self.rec.effective_traits() & trait_bits::HAS_C2PA) != 0 {
            "unknown"
        } else {
            "none"
        }
    }
}

#[inline]
fn slice_page<'a>(rows: Vec<&'a ItemRecord>, offset: usize, limit: Option<usize>) -> Vec<&'a ItemRecord> {
    let total = rows.len();
    if offset >= total {
        return Vec::new();
    }
    match limit {
        None => {
            if offset == 0 {
                rows
            } else {
                rows[offset..].to_vec()
            }
        }
        Some(0) => Vec::new(),
        Some(lim) => {
            let end = offset.saturating_add(lim).min(total);
            rows[offset..end].to_vec()
        }
    }
}

pub fn rand_window_order<'a>(rows: &[&'a ItemRecord], spread: usize, seed: u64) -> Vec<&'a ItemRecord> {
    let n = rows.len();
    if n <= 1 || spread == 0 {
        return rows.to_vec();
    }
    let size = ((n as f64 * (spread as f64) / 100.0).round() as usize).max(1);
    let mut rng = rand::rngs::StdRng::seed_from_u64(seed);
    let mut out = Vec::with_capacity(n);
    for chunk in rows.chunks(size) {
        let mut buf = chunk.to_vec();
        buf.shuffle(&mut rng);
        out.extend(buf);
    }
    out
}

/// Fast dry-count query skipping all sorting and row materialization (for Smart Folder previews).
pub fn query_count_only(lib: &Library, params: &QueryParams<'_>) -> usize {
    let mut p = params.clone();
    p.count_only = true;
    p.need_bytes = false;
    let (_, total, _) = query_core(
        lib,
        &p,
        None,
        None,
        0x5EED_0700,
        !lib.ocr_by_id.is_empty(),
    );
    total
}

/// Extended query supporting optional ID whitelist, OCR full-text fallback, OKLCH `color_asc`/`color_desc`, and seeded `random`.
pub fn query_v2<'a>(
    lib: &'a Library,
    params: &QueryParams<'_>,
    id_whitelist: Option<&HashSet<String>>,
    rand_seed: u64,
) -> (Vec<&'a ItemRecord>, usize, u64) {
    query_v2_ranked(lib, params, id_whitelist, None, rand_seed)
}

/// Extended query supporting optional ID whitelist, explicit relevance ranking (`SortField::Relevance`),
/// OCR full-text fallback, OKLCH `color_asc`/`color_desc`, and seeded `random`.
pub fn query_v2_ranked<'a>(
    lib: &'a Library,
    params: &QueryParams<'_>,
    id_whitelist: Option<&HashSet<String>>,
    id_rank: Option<&HashMap<String, usize>>,
    rand_seed: u64,
) -> (Vec<&'a ItemRecord>, usize, u64) {
    let seed = if rand_seed == 0 { 0x5EED_0700 } else { rand_seed };
    query_core(lib, params, id_whitelist, id_rank, seed, !lib.ocr_by_id.is_empty())
}

pub fn query_ex<'a>(lib: &'a Library, params: &QueryParams<'_>) -> (Vec<&'a ItemRecord>, usize, u64) {
    query_core(
        lib,
        params,
        None,
        None,
        0x9E37_79B9_7F4A_7C15,
        !lib.ocr_by_id.is_empty(),
    )
}

#[inline(never)]
fn query_core<'a>(
    lib: &'a Library,
    params: &QueryParams<'_>,
    id_whitelist: Option<&HashSet<String>>,
    id_rank: Option<&HashMap<String, usize>>,
    rand_seed: u64,
    use_ocr: bool,
) -> (Vec<&'a ItemRecord>, usize, u64) {
    if let Some(wl) = id_whitelist {
        if wl.is_empty() {
            return (Vec::new(), 0, 0);
        }
    }
    let mut include_deleted = params.include_deleted;
    if params.deleted_only {
        include_deleted = true;
    }
    let (field, asc) = parse_sort(if params.sort.is_empty() { "btime_desc" } else { params.sort });

    let folder_empty = params.folder.is_none_or(|s| s.is_empty());
    let tag_empty = params.tag.is_none_or(|s| s.is_empty());
    let ext_empty = params.ext.is_none_or(|s| s.is_empty());
    let q_empty = params.q.is_none_or(|s| s.is_empty());
    let has_conditions = params
        .conditions
        .is_some_and(|c| !c.is_null() && (!c.is_array() || !c.as_array().unwrap().is_empty()));

    // Fast path: default btime_desc view (or count_only on unfiltered alive items) without allocating N refs.
    if !params.mcp_context
        && folder_empty
        && tag_empty
        && ext_empty
        && q_empty
        && !params.untagged
        && !params.unfiled
        && !params.missing
        && !has_conditions
        && !include_deleted
        && !params.deleted_only
        && params.ids.is_none()
        && id_whitelist.is_none()
        && (params.count_only || (field == SortField::Btime && !asc))
    {
        let bytes = if params.need_bytes { lib.alive_bytes } else { 0 };
        if params.count_only {
            return (Vec::new(), lib.alive_count, bytes);
        }
        let alive = lib.default_alive_indices();
        let total = alive.len();
        let page: Vec<&'a ItemRecord> = if params.offset >= total {
            Vec::new()
        } else {
            match params.limit {
                None => alive[params.offset..].iter().map(|&i| &lib.records[i]).collect(),
                Some(0) => Vec::new(),
                Some(lim) => {
                    let end = params.offset.saturating_add(lim).min(total);
                    alive[params.offset..end]
                        .iter()
                        .map(|&i| &lib.records[i])
                        .collect()
                }
            }
        };
        return (page, total, bytes);
    }

    let folder_ids = params
        .folder
        .filter(|s| !s.is_empty())
        .map(|fid| {
            if params.mcp_context {
                if !lib.is_folder_mcp_visible(fid) {
                    return HashSet::new();
                }
                lib.descendants(fid)
                    .into_iter()
                    .filter(|id| lib.is_folder_mcp_visible(id))
                    .collect()
            } else {
                lib.descendants(fid)
            }
        });
    if let Some(ref fids) = folder_ids {
        if fids.is_empty() {
            return (Vec::new(), 0, 0);
        }
    }

    let mcp_folder_names: Option<HashMap<String, String>> = if params.mcp_context {
        Some(
            lib.folder_names
                .iter()
                .filter(|(fid, _)| lib.is_folder_mcp_visible(fid))
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect(),
        )
    } else {
        None
    };
    let effective_folder_names = mcp_folder_names.as_ref().unwrap_or(&lib.folder_names);

    let cond_pred: Option<CompiledConditions> = if has_conditions {
        params.conditions.map(|c| {
            compile_conditions(
                c,
                &EvalContext {
                    folder_names: effective_folder_names,
                    tag_synonyms: Some(&lib.tag_synonyms),
                    tag_parents: Some(&lib.tag_parents),
                },
            )
        })
    } else {
        None
    };

    let query_expr = params
        .q
        .filter(|s| !s.is_empty())
        .and_then(|qs| QueryParser::parse(qs, lib, params.mcp_context));

    let mut req_terms: Vec<&str> = Vec::new();
    let mut req_filters: Vec<&TokenFilter> = Vec::new();
    if let Some(ref expr) = query_expr {
        expr.collect_required_terms(&mut req_terms);
        expr.collect_required_filters(&mut req_filters);
    }

    let id_filter: Option<HashSet<&str>> = params.ids.map(|s| s.iter().map(String::as_str).collect());
    if id_filter.as_ref().is_some_and(|s| s.is_empty()) {
        return (Vec::new(), 0, 0);
    }

    let tag_expanded: Option<Vec<String>> = params
        .tag
        .filter(|s| !s.is_empty())
        .map(|s| {
            expand_tag_ontology_term(
                &s.to_lowercase(),
                Some(&lib.tag_synonyms),
                Some(&lib.tag_parents),
            )
            .into_iter()
            .collect()
        });
    let ext_low = params.ext.filter(|s| !s.is_empty()).map(str::to_lowercase);
    let missing_set = if params.missing { Some(&lib.missing_ids) } else { None };

    // Choose smallest candidate set from inverted indexes, whitelists, or on-demand FTS5.
    // HARD RED-TEAM INVARIANT:
    // 1) FTS5 `fts_assets` ALREADY indexes `ocr_text`, so `ocr_by_id` loaded from Store NEVER
    //    short-circuits FTS5! We only bypass FTS5 when `lib.ocr_overlay_dirty` is true
    //    (unpersisted in-memory OCR injection via `set_ocr_map()`).
    // 2) FTS5 trigram NEVER runs on `< 3`-char terms (e.g. 1–2 char CJK "设计");
    //    `fts_search_ids` returns `Ok(None)` when no term qualifies, and even when FTS5 narrows
    //    candidates on `>= 3`-char terms, ALL expressions (including `< 3`-char terms & OR/NOT)
    //    are verified in Rust memory below!
    enum CandSource<'a> {
        DefaultAlive(&'a [usize]),
        SliceU32(&'a [u32]),
        AllRange(usize),
        IdSet(Vec<usize>),
    }

    let mut skip_deleted = false;
    let mut skip_tag = false;
    let mut skip_folder = false;
    let mut skip_id = false;
    let mut skip_whitelist = false;
    let mut skip_missing = false;
    let mut skip_ext = false;
    let mut skip_untagged = false;
    let mut skip_unfiled = false;
    let mut already_sorted = false;

    let mut best_kind: Option<&str> = None;
    let mut best_len = usize::MAX;
    let mut best_vec: Option<Vec<usize>> = None;
    let mut best_slice: Option<&'a [u32]> = None;

    if params.deleted_only {
        best_kind = Some("deleted");
        best_len = lib.deleted_set_idx.len();
    }
    if let Some(ref iset) = id_filter {
        if iset.len() < best_len {
            best_kind = Some("id");
            best_len = iset.len();
        }
    }
    if let Some(wl) = id_whitelist {
        if wl.len() < best_len {
            best_kind = Some("whitelist");
            best_len = wl.len();
        }
    }
    if let Some(mset) = missing_set {
        if mset.len() < best_len {
            best_kind = Some("missing");
            best_len = mset.len();
        }
    }
    if !include_deleted {
        if let Some(ref expanded) = tag_expanded {
            if expanded.len() == 1 {
                let l = lib.tag_items.get(&expanded[0]).map(|s| s.len()).unwrap_or(0);
                if l < best_len {
                    best_kind = Some("tag");
                    best_len = l;
                }
            } else {
                let mut merged = Vec::new();
                for t in expanded {
                    if let Some(v) = lib.tag_items.get(t) {
                        merged.extend(v.iter().map(|&i| i as usize));
                    }
                }
                merged.sort_unstable();
                merged.dedup();
                if merged.len() < best_len {
                    best_kind = Some("tag_merged");
                    best_len = merged.len();
                    best_vec = Some(merged);
                }
            }
        }
        if let Some(ref el) = ext_low {
            let l = lib.ext_items.get(el).map(|s| s.len()).unwrap_or(0);
            if l < best_len {
                best_kind = Some("ext");
                best_len = l;
            }
        }
        if params.untagged && lib.untagged_set.len() < best_len {
            best_kind = Some("untagged");
            best_len = lib.untagged_set.len();
        }
        if params.unfiled && lib.unfiled_set.len() < best_len {
            best_kind = Some("unfiled");
            best_len = lib.unfiled_set.len();
        }
        if let Some(ref fids) = folder_ids {
            if fids.len() == 1 {
                let fid = fids.iter().next().unwrap();
                let l = lib.folder_items.get(fid).map(|s| s.len()).unwrap_or(0);
                if l < best_len {
                    best_kind = Some("folder");
                    best_len = l;
                }
            } else {
                let mut merged: Vec<usize> = Vec::new();
                for fid in fids {
                    if let Some(v) = lib.folder_items.get(fid) {
                        merged.extend(v.iter().map(|&i| i as usize));
                    }
                }
                merged.sort_unstable();
                merged.dedup();
                if merged.len() < best_len {
                    best_kind = Some("folder_merged");
                    best_len = merged.len();
                    best_vec = Some(merged);
                }
            }
        }
        for tf in &req_filters {
            match tf {
                TokenFilter::Tag { expanded, neg: false, .. } => {
                    if expanded.len() == 1 {
                        let s = lib.tag_items.get(&expanded[0]).map(Vec::as_slice);
                        let l = s.map(|x| x.len()).unwrap_or(0);
                        if l < best_len {
                            best_kind = Some("q_slice");
                            best_len = l;
                            best_slice = s;
                            best_vec = None;
                        }
                    } else {
                        let mut merged = Vec::new();
                        for t in expanded {
                            if let Some(v) = lib.tag_items.get(t) {
                                merged.extend(v.iter().map(|&i| i as usize));
                            }
                        }
                        merged.sort_unstable();
                        merged.dedup();
                        if merged.len() < best_len {
                            best_kind = Some("q_tag");
                            best_len = merged.len();
                            best_vec = Some(merged);
                            best_slice = None;
                        }
                    }
                }
                TokenFilter::Ext { val, neg: false } => {
                    let s = lib.ext_items.get(val.as_str()).map(Vec::as_slice);
                    let l = s.map(|x| x.len()).unwrap_or(0);
                    if l < best_len {
                        best_kind = Some("q_slice");
                        best_len = l;
                        best_slice = s;
                        best_vec = None;
                    }
                }
                TokenFilter::U8Eq { field: U8Field::Domain, val, neg: false } => {
                    let di = (*val as usize).min(8);
                    let s = lib.domain_items[di].as_slice();
                    if s.len() < best_len {
                        best_kind = Some("q_slice");
                        best_len = s.len();
                        best_slice = Some(s);
                        best_vec = None;
                    }
                }
                _ => {}
            }
        }
    }

    // Consult SQLite FTS5 only after O(1) in-memory inverted indexes: if a narrow inverted index
    // (e.g. `tag:xxx` or a small folder) already bounded candidates to <= 2048 records, direct
    // Rust memory verification is 100x faster than materializing global FTS5 IDs from SQLite.
    if !req_terms.is_empty() && !lib.ocr_overlay_dirty && best_len > 2048 {
        if let Some(ref mtx) = lib.store {
            let fts_hits: Option<Vec<usize>> = {
                let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                if guard.has_fts_index() {
                    match guard.fts_search_ids(&req_terms) {
                        Ok(Some(ids)) => {
                            let mut idxs: Vec<usize> = ids
                                .iter()
                                .filter_map(|id| lib.id_to_idx.get(id).copied())
                                .collect();
                            // Also include videos whose in-memory bookmark notes or NFO metadata match
                            // any required term so FTS5 pre-filtering never hides them!
                            if !lib.video_bookmark_text_by_id.is_empty() {
                                for (aid, btxt) in &lib.video_bookmark_text_by_id {
                                    if req_terms.iter().any(|t| contains_ignore_case(btxt, t)) {
                                        if let Some(&idx) = lib.id_to_idx.get(aid) {
                                            idxs.push(idx);
                                        }
                                    }
                                }
                            }
                            if !lib.nfo_text_by_id.is_empty() {
                                for (aid, ntxt) in &lib.nfo_text_by_id {
                                    if req_terms.iter().any(|t| contains_ignore_case(ntxt, t)) {
                                        if let Some(&idx) = lib.id_to_idx.get(aid) {
                                            idxs.push(idx);
                                        }
                                    }
                                }
                            }
                            idxs.sort_unstable();
                            idxs.dedup();
                            Some(idxs)
                        }
                        _ => None,
                    }
                } else {
                    None
                }
            };
            if let Some(v) = fts_hits {
                if v.len() < best_len {
                    best_kind = Some("fts");
                    best_len = v.len();
                    best_vec = Some(v);
                }
            }
        }
    }

    let source = if let Some(kind) = best_kind {
        if best_len == 0 {
            return (Vec::new(), 0, 0);
        }
        // O(1) zero-allocation fast path for pure single-index `count_only` queries
        // (e.g. Smart Folder/sidebar badge counts like `tag="hero"`, `folder=fid`, `ext="png"`).
        if params.count_only
            && !params.need_bytes
            && !params.mcp_context
            && query_expr.is_none()
            && cond_pred.is_none()
        {
            const F_DEL: u16 = 1 << 0;
            const F_INC_DEL: u16 = 1 << 1;
            const F_ID: u16 = 1 << 2;
            const F_WL: u16 = 1 << 3;
            const F_MISS: u16 = 1 << 4;
            const F_FOLDER: u16 = 1 << 5;
            const F_TAG: u16 = 1 << 6;
            const F_UNTAGGED: u16 = 1 << 7;
            const F_UNFILED: u16 = 1 << 8;
            const F_EXT: u16 = 1 << 9;
            let active_mask: u16 = (u16::from(params.deleted_only) * F_DEL)
                | (u16::from(include_deleted && !params.deleted_only) * F_INC_DEL)
                | (u16::from(id_filter.is_some()) * F_ID)
                | (u16::from(id_whitelist.is_some()) * F_WL)
                | (u16::from(missing_set.is_some()) * F_MISS)
                | (u16::from(folder_ids.is_some()) * F_FOLDER)
                | (u16::from(tag_expanded.is_some()) * F_TAG)
                | (u16::from(params.untagged) * F_UNTAGGED)
                | (u16::from(params.unfiled) * F_UNFILED)
                | (u16::from(ext_low.is_some()) * F_EXT);
            let want_mask = match kind {
                "deleted" => F_DEL,
                "tag" | "tag_merged" => F_TAG,
                "ext" => F_EXT,
                "folder" | "folder_merged" => F_FOLDER,
                "untagged" => F_UNTAGGED,
                "unfiled" => F_UNFILED,
                _ => 0,
            };
            if want_mask != 0 && active_mask == want_mask {
                return (Vec::new(), best_len, 0);
            }
        }
        if kind == "deleted" || kind == "whitelist" || kind == "fts" || best_len * 2 < lib.records.len() {
            match kind {
                "tag" => {
                    skip_deleted = true;
                    skip_tag = true;
                    let t0 = &tag_expanded.as_ref().unwrap()[0];
                    CandSource::SliceU32(lib.tag_items.get(t0).map(Vec::as_slice).unwrap_or(&[]))
                }
                "ext" => {
                    skip_deleted = true;
                    skip_ext = true;
                    CandSource::SliceU32(
                        lib.ext_items
                            .get(ext_low.as_ref().unwrap())
                            .map(Vec::as_slice)
                            .unwrap_or(&[]),
                    )
                }
                "folder" => {
                    skip_deleted = true;
                    skip_folder = true;
                    let fid = folder_ids.as_ref().unwrap().iter().next().unwrap();
                    CandSource::SliceU32(
                        lib.folder_items.get(fid).map(Vec::as_slice).unwrap_or(&[]),
                    )
                }
                "q_slice" => {
                    skip_deleted = true;
                    CandSource::SliceU32(best_slice.unwrap_or(&[]))
                }
                _ => {
                    let mut v: Vec<usize> = match kind {
                        "deleted" => {
                            skip_deleted = true;
                            lib.deleted_set_idx.iter().copied().collect()
                        }
                        "id" => {
                            skip_id = true;
                            id_filter
                                .as_ref()
                                .unwrap()
                                .iter()
                                .filter_map(|id| lib.id_to_idx.get(*id).copied())
                                .collect()
                        }
                        "whitelist" => {
                            skip_whitelist = true;
                            id_whitelist
                                .unwrap()
                                .iter()
                                .filter_map(|id| lib.id_to_idx.get(id).copied())
                                .collect()
                        }
                        "missing" => {
                            skip_missing = true;
                            missing_set
                                .unwrap()
                                .iter()
                                .filter_map(|id| lib.id_to_idx.get(id).copied())
                                .collect()
                        }
                        "tag_merged" => {
                            skip_deleted = true;
                            skip_tag = true;
                            best_vec.take().unwrap_or_default()
                        }
                        "untagged" => {
                            skip_deleted = true;
                            skip_untagged = true;
                            lib.untagged_set.iter().copied().collect()
                        }
                        "unfiled" => {
                            skip_deleted = true;
                            skip_unfiled = true;
                            lib.unfiled_set.iter().copied().collect()
                        }
                        "folder_merged" => {
                            skip_deleted = true;
                            skip_folder = true;
                            best_vec.take().unwrap_or_default()
                        }
                        "fts" => {
                            // FTS table includes deleted rows too; do NOT set skip_deleted!
                            best_vec.take().unwrap_or_default()
                        }
                        _ => {
                            skip_deleted = true;
                            best_vec.take().unwrap_or_default()
                        }
                    };
                    if v.len() > 1
                        && !matches!(kind, "tag_merged" | "folder_merged" | "q_tag" | "fts")
                    {
                        v.sort_unstable();
                    }
                    CandSource::IdSet(v)
                }
            }
        } else {
            CandSource::AllRange(lib.records.len())
        }
    } else if !params.count_only && !include_deleted && !params.deleted_only && field == SortField::Btime && !asc {
        skip_deleted = true;
        already_sorted = true;
        CandSource::DefaultAlive(lib.default_alive_indices())
    } else {
        CandSource::AllRange(lib.records.len())
    };

    let cand_len = match &source {
        CandSource::DefaultAlive(s) => s.len(),
        CandSource::SliceU32(s) => s.len(),
        CandSource::AllRange(n) => *n,
        CandSource::IdSet(v) => v.len(),
    };

    let mut rows: Vec<&'a ItemRecord> = if params.count_only {
        Vec::new()
    } else {
        Vec::with_capacity(cand_len.min(4096))
    };
    let mut matched_count = 0usize;
    let mut total_bytes = 0u64;

    let now_ms = chrono::Utc::now().timestamp_millis();
    let cold_text_hits: Option<HashMap<String, HashSet<String>>> = if lib.has_cold_text_content {
        if let (Some(ref expr), Some(ref mtx)) = (&query_expr, &lib.store) {
            let mut all_terms: Vec<&str> = Vec::new();
            expr.collect_all_terms(&mut all_terms);
            if all_terms.is_empty() {
                None
            } else {
                let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                let mut map: HashMap<String, HashSet<String>> = HashMap::new();
                for t in all_terms {
                    if !map.contains_key(t) {
                        // Use indexed FTS5 `body_text` lookup for >=3-char eligible terms on large
                        // libraries, falling back to substring scan ONLY for <3-char or non-FTS DBs.
                        let hit_ids = match guard.fts_search_body_text_ids(t) {
                            Ok(Some(ids)) => Ok(ids),
                            _ => guard.search_text_content_substring(t),
                        };
                        if let Ok(ids) = hit_ids {
                            map.insert(t.to_string(), ids.into_iter().collect());
                        }
                    }
                }
                Some(map)
            }
        } else {
            None
        }
    } else {
        None
    };

    let eval_ctx = QueryEvalCtx {
        lib,
        folder_names: effective_folder_names,
        use_ocr,
        now_ms,
        cold_text_hits: cold_text_hits.as_ref(),
    };

    let tag_matcher = tag_expanded.map(TagMatcher::from_expanded);
    let cond_needs_sparse = cond_pred
        .as_ref()
        .is_some_and(CompiledConditions::uses_sparse_maps);

    let mut eval_idx = |idx: usize| {
        let m = &lib.records[idx];
        if params.mcp_context && lib.is_rec_mcp_hidden(m) {
            return;
        }
        if !skip_deleted {
            if m.is_deleted && !include_deleted {
                return;
            }
            if params.deleted_only && !m.is_deleted {
                return;
            }
        }
        if !skip_id {
            if let Some(ref iset) = id_filter {
                if !iset.contains(m.id.as_str()) {
                    return;
                }
            }
        }
        if !skip_whitelist {
            if let Some(wl) = id_whitelist {
                if !wl.contains(&m.id) {
                    return;
                }
            }
        }
        if !skip_missing {
            if let Some(mset) = missing_set {
                if !mset.contains(&m.id) {
                    return;
                }
            }
        }
        if !skip_folder {
            if let Some(ref fids) = folder_ids {
                if m.folders.is_empty() || !m.folders.iter().any(|fid| fids.contains(fid)) {
                    return;
                }
            }
        }
        if !skip_tag {
            if let Some(ref tm) = tag_matcher {
                if !tm.matches(&m.tags) {
                    return;
                }
            }
        }
        if !skip_untagged && params.untagged && !m.tags.is_empty() {
            return;
        }
        if !skip_unfiled && params.unfiled && !m.folders.is_empty() {
            return;
        }
        if !skip_ext {
            if let Some(ref el) = ext_low {
                if m.ext_lower.as_str() != el.as_str() {
                    return;
                }
            }
        }
        if let Some(ref expr) = query_expr {
            if !expr.matches(m, &eval_ctx) {
                return;
            }
        }
        if let Some(ref cp) = cond_pred {
            let matched = if cond_needs_sparse {
                let wrapped = ItemWithSparse { rec: m, lib };
                cp.matches_ref(&wrapped)
            } else {
                cp.matches_ref(m)
            };
            if !matched {
                return;
            }
        }
        matched_count += 1;
        if !params.count_only {
            rows.push(m);
        }
        if params.need_bytes {
            total_bytes = total_bytes.saturating_add(m.size.unwrap_or(0).max(0) as u64);
        }
    };

    match &source {
        CandSource::DefaultAlive(s) => {
            for &idx in *s {
                eval_idx(idx);
            }
        }
        CandSource::SliceU32(s) => {
            for &idx in *s {
                eval_idx(idx as usize);
            }
        }
        CandSource::AllRange(n) => {
            for idx in 0..*n {
                eval_idx(idx);
            }
        }
        CandSource::IdSet(v) => {
            for &idx in v {
                eval_idx(idx);
            }
        }
    }

    if params.count_only {
        return (Vec::new(), matched_count, total_bytes);
    }

    let total = rows.len();
    if already_sorted {
        return (slice_page(rows, params.offset, params.limit), total, total_bytes);
    }

    if params.offset >= total {
        return (Vec::new(), total, total_bytes);
    }
    let need = match params.limit {
        None => total,
        Some(0) => return (Vec::new(), total, total_bytes),
        Some(lim) => params.offset.saturating_add(lim).min(total),
    };

    #[inline]
    fn sort_and_page<'a, F>(
        mut rows: Vec<&'a ItemRecord>,
        offset: usize,
        need: usize,
        unstable: bool,
        mut cmp: F,
    ) -> Vec<&'a ItemRecord>
    where
        F: FnMut(&&'a ItemRecord, &&'a ItemRecord) -> std::cmp::Ordering,
    {
        let total = rows.len();
        if need < total && need.saturating_mul(4) < total {
            rows.select_nth_unstable_by(need - 1, &mut cmp);
            if unstable {
                rows[..need].sort_unstable_by(cmp);
            } else {
                rows[..need].sort_by(cmp);
            }
        } else if unstable {
            rows.sort_unstable_by(cmp);
        } else {
            rows.sort_by(cmp);
        }
        rows[offset..need].to_vec()
    }

    let page = if field == SortField::Random {
        let eff_seed = parse_random_seed(params.sort).unwrap_or(rand_seed);
        sort_and_page(rows, params.offset, need, true, |a, b| {
            let ka = splitmix64(eff_seed ^ (a.order_pos as u64));
            let kb = splitmix64(eff_seed ^ (b.order_pos as u64));
            ka.cmp(&kb).then_with(|| a.order_pos.cmp(&b.order_pos))
        })
    } else if matches!(
        field,
        SortField::Color | SortField::PlayCount | SortField::LastViewed
    ) {
        sort_and_page(rows, params.offset, need, false, |a, b| {
            cmp_items_lib(lib, a, b, field, asc)
        })
    } else if field == SortField::Relevance {
        if let Some(ranks) = id_rank {
            sort_and_page(rows, params.offset, need, false, |a, b| {
                let ra = ranks.get(&a.id).copied().unwrap_or(usize::MAX);
                let rb = ranks.get(&b.id).copied().unwrap_or(usize::MAX);
                let ord = if asc { rb.cmp(&ra) } else { ra.cmp(&rb) };
                ord.then_with(|| a.order_pos.cmp(&b.order_pos))
            })
        } else {
            sort_and_page(rows, params.offset, need, false, |a, b| {
                cmp_items(a, b, SortField::Btime, false).then_with(|| a.order_pos.cmp(&b.order_pos))
            })
        }
    } else {
        sort_and_page(rows, params.offset, need, false, |a, b| {
            cmp_items(a, b, field, asc).then_with(|| a.order_pos.cmp(&b.order_pos))
        })
    };
    (page, total, total_bytes)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{make_asset_row, make_folder, make_upsert, unique_temp_path};
    use std::fs;
    use std::path::PathBuf;

    fn make_query_test_lib() -> PathBuf {
        let dir = unique_temp_path("trove_query_neg", "");
        fs::create_dir_all(dir.join("images")).unwrap();
        fs::write(
            dir.join("metadata.json"),
            r#"{"folders":[{"id":"f1","name":"Design Assets","children":[]},{"id":"f2","name":"Archive","children":[]}]}"#,
        )
        .unwrap();

        let items = [
            ("i1", "Banner Hero", "png", r#"["f1"]"#, r#"["hero","web"]"#, 5, 1000i64),
            ("i2", "Photo Raw", "jpg", r#"["f1"]"#, r#"["photo"]"#, 3, 2000i64),
            ("i3", "Draft Note", "svg", r#"["f2"]"#, r#"["draft","web"]"#, 1, 3000i64),
        ];
        for (id, name, ext, folders, tags, star, btime) in items {
            let idir = dir.join("images").join(format!("{id}.info"));
            fs::create_dir_all(&idir).unwrap();
            fs::write(
                idir.join("metadata.json"),
                format!(
                    r#"{{"id":"{id}","name":"{name}","ext":"{ext}","folders":{folders},"tags":{tags},"star":{star},"btime":{btime},"width":800,"height":600}}"#
                ),
            )
            .unwrap();
        }
        dir
    }

    #[test]
    fn leading_dash_negation_matches_unequal_operator() {
        let dir = make_query_test_lib();
        let lib = Library::open(&dir, None).unwrap();

        let ids_of = |q: &str| -> Vec<String> {
            let (rows, _, _) = query_ex(&lib, &QueryParams { q: Some(q), sort: "btime_asc", ..Default::default() });
            rows.into_iter().map(|r| r.id.clone()).collect()
        };

        // -tag:xxx == tag!=xxx
        assert_eq!(ids_of("-tag:web"), vec!["i2"]);
        assert_eq!(ids_of("-tag:web"), ids_of("tag!=web"));

        // -ext:png == ext!=png
        assert_eq!(ids_of("-ext:png"), vec!["i2", "i3"]);
        assert_eq!(ids_of("-ext:png"), ids_of("ext!=png"));

        // -folder:xxx (by ID or quoted name) == folder!=xxx
        assert_eq!(ids_of("-folder:f1"), vec!["i3"]);
        assert_eq!(ids_of("-folder:f1"), ids_of("folder!=f1"));
        assert_eq!(ids_of(r#"-folder:"Design Assets""#), vec!["i3"]);

        // Combined positive + negative filters (ensuring negative token does not hijack inverted index)
        assert_eq!(ids_of("tag:web -ext:png"), vec!["i3"]);
        assert_eq!(ids_of("folder:f1 -tag:hero"), vec!["i2"]);

        // Numeric and name negations
        assert_eq!(ids_of("-star>=4"), vec!["i2", "i3"]);
        assert_eq!(ids_of("-star:3"), vec!["i1", "i3"]);
        assert_eq!(ids_of("-name:draft"), vec!["i1", "i2"]);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn m4_fts5_and_short_cjk_fallback_zero_loss() {
        let dir = unique_temp_path("trove_query_fts", ".trovelib");
        let _ = fs::remove_dir_all(&dir);

        let mut store = trove_store::Store::create_managed(&dir, "FtsTest").unwrap();
        let items = [
            ("F1", "UI 设计规范", "png", vec!["设计", "ui"], "移动端界面"),
            ("F2", "赛博朋克霓虹雨夜", "jpg", vec!["cyberpunk", "设计"], "概念海报"),
            ("F3", "普通风景摄影", "webp", vec!["landscape"], "富士胶片"),
            ("F4", "deleted_cyberpunk_item", "png", vec!["cyberpunk"], ""),
        ];
        let mut upserts = Vec::new();
        for (idx, (id, name, ext, tags, ann)) in items.into_iter().enumerate() {
            upserts.push(trove_store::AssetUpsert {
                tags: tags.into_iter().map(str::to_string).collect(),
                ..make_upsert(trove_store::AssetRow {
                    width: Some(800.0),
                    height: Some(600.0),
                    btime_ms: 1000 + idx as i64 * 100,
                    mtime_ms: 1000 + idx as i64 * 100,
                    star: 3,
                    is_deleted: id == "F4",
                    annotation: ann.into(),
                    ..make_asset_row(id, name, ext)
                })
            });
        }
        store.upsert_assets_batch(&upserts, "seed").unwrap();
        drop(store);

        let mut lib = Library::open(&dir, None).unwrap();
        let run_q = |l: &Library, q: &str| -> Vec<String> {
            let (rows, _, _) = query_ex(
                l,
                &QueryParams {
                    q: Some(q),
                    sort: "btime_asc",
                    ..Default::default()
                },
            );
            rows.into_iter().map(|r| r.id.clone()).collect()
        };

        // Baseline brute-force results BEFORE FTS5 is built
        let queries = [
            ("设", vec!["F1", "F2"]),              // 1-char CJK
            ("设计", vec!["F1", "F2"]),            // 2-char CJK (< 3 chars iron law!)
            ("ui", vec!["F1"]),                    // 2-char ASCII
            ("赛博朋克", vec!["F2"]),               // 4-char CJK (FTS5 eligible)
            ("cyberpunk", vec!["F2"]),             // >=3 ASCII (must still exclude deleted F4!)
            ("设计 cyberpunk", vec!["F2"]),        // Mixed <3 CJK + >=3 ASCII!
            ("富士胶片", vec!["F3"]),               // annotation match via FTS5
            ("不存在的关键词", vec![]),              // 0 hits
        ];
        for (q, expected) in &queries {
            assert_eq!(run_q(&lib, q), *expected, "pre-FTS mismatch for q={q}");
        }

        // Enable FTS5 on demand and re-verify 100% parity
        assert!(lib.ensure_fts_index().unwrap());
        for (q, expected) in &queries {
            assert_eq!(run_q(&lib, q), *expected, "post-FTS mismatch for q={q}");
        }

        // Live mutation stays synced in FTS5
        let rep = {
            let mut st = lib.store.as_ref().unwrap().lock().unwrap();
            st.update_assets_batch(
                &[trove_store::AssetPatch {
                    asset_id: "F3".into(),
                    annotation: Some("新增赛博朋克测试备注".into()),
                    ..Default::default()
                }],
                "update-ann",
            )
            .unwrap()
        };
        lib.sync_from_store_delta(&rep.touched_asset_ids, false, Some(rep.history));
        assert_eq!(run_q(&lib, "赛博朋克"), vec!["F2", "F3"]);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v080_query_dsl_v2_or_parens_ontology_fts_ocr_and_count_only() {
        let dir = unique_temp_path("trove_query_v080", ".trovelib");
        let _ = fs::remove_dir_all(&dir);

        let mut store = trove_store::Store::create_managed(&dir, "DslV2").unwrap();
        // Set up tag ontology: synonym "car" -> "vehicle", parent "vehicle" -> child "sedan"
        store
            .conn()
            .execute(
                "INSERT OR REPLACE INTO tag_synonyms(alias_lower, canonical) VALUES ('car', 'vehicle')",
                [],
            )
            .unwrap();
        store
            .conn()
            .execute(
                "INSERT OR REPLACE INTO tag_parents(child_lower, parent_canonical) VALUES ('sedan', 'vehicle')",
                [],
            )
            .unwrap();

        let mk_row = |id: &str, name: &str, ext: &str, star: i64, triage: i64, dur: Option<f64>, rgb: Option<i64>| {
            trove_store::AssetRow {
                width: Some(1920.0),
                height: Some(1080.0),
                size_bytes: 4096,
                duration_sec: dur,
                star,
                triage,
                dominant_rgb: rgb,
                ..make_asset_row(id, name, ext)
            }
        };

        let upserts = vec![
            trove_store::AssetUpsert {
                tags: vec!["sedan".into(), "portrait".into()],
                ai_meta: Some(trove_store::AssetAiMetaRow {
                    asset_id: "Q1".into(),
                    generator: Some("ComfyUI".into()),
                    prompt: "red sports car in rain".into(),
                    negative_prompt: String::new(),
                    model_name: Some("flux1-dev".into()),
                    model_hash: None,
                    sampler: Some("dpmpp_2m".into()),
                    scheduler: None,
                    seed: Some("987654321".into()),
                    steps: Some(30),
                    cfg_scale: Some(7.5),
                    loras_json: Some(r#"["detail_tweaker:0.8","film_grain:0.5"]"#.into()),
                    workflow_json: None,
                    raw_params_text: None,
                }),
                ocr: Some(trove_store::AssetOcrRow {
                    asset_id: "Q1".into(),
                    text: "Invoice Number 2026-ALPHA".into(),
                    lang: Some("en".into()),
                    updated_at_ms: 1000,
                    empty_stamp: None,
                }),
                ..make_upsert(mk_row("Q1", "AI Portrait", "png", 5, 1, None, Some(0x00EE2222)))
            },
            trove_store::AssetUpsert {
                tags: vec!["street".into()],
                exif: Some(trove_store::AssetExifRow {
                    asset_id: "Q2".into(),
                    camera: Some("Fujifilm X-T5".into()),
                    lens: Some("XF 35mm F1.4 R".into()),
                    iso: Some(1600.0),
                    aperture: Some(1.4),
                    focal_length: Some(35.0),
                    shutter_sec: Some(0.004),
                    taken_at_ms: Some(1_735_689_600_000), // 2025-01-01
                    orientation: Some(1),
                    color_space: Some("Display P3".into()),
                    gps_lat: Some(35.68),
                    gps_lon: Some(139.76),
                    raw_exif_json: None,
                }),
                ..make_upsert(mk_row("Q2", "Street Photo", "jpg", 4, 2, Some(125.0), Some(0x002244EE)))
            },
            trove_store::AssetUpsert {
                tags: vec!["prop".into()],
                ..make_upsert(mk_row("Q3", "GLB Asset", "glb", 2, 0, None, Some(0x0022CC44)))
            },
        ];
        store.upsert_assets_batch(&upserts, "seed v080").unwrap();
        store.ensure_fts_index().unwrap();
        drop(store);

        let lib = Library::open(&dir, None).unwrap();
        assert!(!lib.ocr_overlay_dirty);

        let ids_of = |q: &str| -> Vec<String> {
            let (rows, total, _) = query_ex(
                &lib,
                &QueryParams {
                    q: Some(q),
                    sort: "name_asc",
                    ..Default::default()
                },
            );
            assert_eq!(
                total,
                query_count_only(&lib, &QueryParams { q: Some(q), ..Default::default() })
            );
            rows.into_iter().map(|r| r.id.clone()).collect()
        };

        // 1. Tag ontology expansion: car -> vehicle -> {vehicle, sedan}
        assert_eq!(ids_of("tag:car"), vec!["Q1"]);
        assert_eq!(ids_of("tag:vehicle"), vec!["Q1"]);
        assert_eq!(
            query_count_only(&lib, &QueryParams { tag: Some("car"), ..Default::default() }),
            1
        );

        // 2. Boolean OR & parentheses & negation
        assert_eq!(ids_of("(ext:png OR ext:glb)"), vec!["Q1", "Q3"]);
        assert_eq!(ids_of("(ext:png OR ext:jpg) -(triage:reject)"), vec!["Q1"]);
        assert_eq!(ids_of("lora:detail_tweaker steps>=25 cfg>=7 seed:987654"), vec!["Q1"]);
        assert_eq!(ids_of("sampler:dpmpp triage:pick color:#ee2222"), vec!["Q1"]);
        assert_eq!(ids_of("lens:35mm iso>=800 aperture<=f/2.0 duration>2m"), vec!["Q2"]);
        assert_eq!(ids_of("type:3d"), vec!["Q3"]);

        // 3. FTS5 + OCR (stored in SQLite fts_assets -> NOT short-circuited!)
        assert_eq!(ids_of("2026-ALPHA"), vec!["Q1"]);

        // 4. Smart folder AI/EXIF/OKLab + tag ontology condition
        let sf_cond = serde_json::json!([{
            "match": "AND",
            "rules": [
                {"property": "lora", "method": "union", "value": ["detail_tweaker"]},
                {"property": "tags", "method": "union", "value": ["car"]},
                {"property": "triage", "method": "equal", "value": "pick"},
                {"property": "color", "method": "similar", "value": "#f02020"}
            ]
        }]);
        assert_eq!(
            query_count_only(
                &lib,
                &QueryParams {
                    conditions: Some(&sf_cond),
                    ..Default::default()
                }
            ),
            1
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn phase2_audio_dsl_v3_camelot_ucs_sort_and_conditions() {
        assert!(
            std::mem::size_of::<crate::ItemRecord>() <= 440,
            "ItemRecord size {} exceeded 440B budget",
            std::mem::size_of::<crate::ItemRecord>()
        );
        let dir = std::env::temp_dir().join(format!("trove_p2_audio_q_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let mut store = trove_store::Store::create_managed(&dir, "AudioQ").unwrap();

        let mk_audio = |id: &str, name: &str| {
            make_upsert(trove_store::AssetRow {
                mime: Some("audio/wav".into()),
                size_bytes: 100_000,
                duration_sec: Some(4.0),
                ..make_asset_row(id, name, "wav")
            })
        };

        let upserts = vec![
            mk_audio("A1", "EXPLBoom_Vendor_Cinematic"),
            mk_audio("A2", "MUSCDrum_Loop_128"),
            mk_audio("A3", "RAINHvy_Storm"),
        ];
        store.upsert_assets_batch(&upserts, "seed audio").unwrap();
        let enrichments = vec![
            trove_store::compound_reconcile::V3ProbeEnrichment {
                asset_id: "A1".into(),
                domain: trove_types::AssetDomain::AudioSound as u8,
                subtype: trove_types::AssetSubtype::AudioTrack as u8,
                card_grammar: trove_types::CardGrammar::AudioWaveform as u8,
                traits: trove_types::trait_bits::AUDIO_WAVEFORM | trove_types::trait_bits::HAS_BPM_KEY,
                frame_count: 1,
                domain_meta: Some(trove_store::AssetDomainMetaRow {
                    asset_id: "A1".into(),
                    audio_bpm: Some(95.0),
                    audio_key: Some("8A".into()), // A minor
                    audio_lufs: Some(-14.2),
                    audio_ucs_cat: Some("EXPLBoom".into()),
                    ..Default::default()
                }),
                ..Default::default()
            },
            trove_store::compound_reconcile::V3ProbeEnrichment {
                asset_id: "A2".into(),
                domain: trove_types::AssetDomain::AudioSound as u8,
                subtype: trove_types::AssetSubtype::AudioTrack as u8,
                card_grammar: trove_types::CardGrammar::AudioWaveform as u8,
                traits: trove_types::trait_bits::AUDIO_WAVEFORM | trove_types::trait_bits::HAS_BPM_KEY,
                frame_count: 1,
                domain_meta: Some(trove_store::AssetDomainMetaRow {
                    asset_id: "A2".into(),
                    audio_bpm: Some(128.0),
                    audio_key: Some("8B".into()), // C major
                    audio_lufs: Some(-9.5),
                    audio_ucs_cat: Some("MUSCDrum".into()),
                    ..Default::default()
                }),
                ..Default::default()
            },
            trove_store::compound_reconcile::V3ProbeEnrichment {
                asset_id: "A3".into(),
                domain: trove_types::AssetDomain::AudioSound as u8,
                subtype: trove_types::AssetSubtype::AudioTrack as u8,
                card_grammar: trove_types::CardGrammar::AudioWaveform as u8,
                traits: trove_types::trait_bits::AUDIO_WAVEFORM,
                frame_count: 1,
                domain_meta: Some(trove_store::AssetDomainMetaRow {
                    asset_id: "A3".into(),
                    audio_bpm: None,
                    audio_key: None,
                    audio_lufs: Some(-22.0),
                    audio_ucs_cat: Some("RAINHvy".into()),
                    ..Default::default()
                }),
                ..Default::default()
            },
        ];
        store
            .apply_v3_import_enrichments("managed", &enrichments, &[])
            .unwrap();
        drop(store);

        let lib = Library::open(&dir, None).unwrap();
        let ids_of = |q: &str, sort: &str| -> Vec<String> {
            let (rows, total, _) = query_ex(
                &lib,
                &QueryParams {
                    q: if q.is_empty() { None } else { Some(q) },
                    sort,
                    ..Default::default()
                },
            );
            assert_eq!(
                total,
                query_count_only(
                    &lib,
                    &QueryParams {
                        q: if q.is_empty() { None } else { Some(q) },
                        ..Default::default()
                    }
                )
            );
            rows.into_iter().map(|r| r.id.clone()).collect()
        };

        // BPM comparisons & ranges
        assert_eq!(ids_of("bpm:128", "name_asc"), vec!["A2"]);
        assert_eq!(ids_of("bpm>=120", "name_asc"), vec!["A2"]);
        assert_eq!(ids_of("bpm<=100", "name_asc"), vec!["A1"]);
        assert_eq!(ids_of("bpm:90..130", "bpm_asc"), vec!["A1", "A2"]);
        assert_eq!(ids_of("bpm:90-100", "name_asc"), vec!["A1"]);

        // Key matching (both standard names and Camelot Wheel)
        assert_eq!(ids_of("key:Am", "name_asc"), vec!["A1"]);
        assert_eq!(ids_of("key:8A", "name_asc"), vec!["A1"]);
        assert_eq!(ids_of("key:C", "name_asc"), vec!["A2"]);

        // LUFS & UCS (exact CatID + UCS v8.2 human category label)
        assert_eq!(ids_of("lufs<=-14", "name_asc"), vec!["A1", "A3"]);
        assert_eq!(ids_of("lufs:-16..-12", "name_asc"), vec!["A1"]);
        assert_eq!(ids_of("ucs:EXPLBoom", "name_asc"), vec!["A1"]);
        assert_eq!(ids_of("ucs:explosion", "name_asc"), vec!["A1"]);
        assert_eq!(ids_of("ucs:rain", "name_asc"), vec!["A3"]);

        // Sort: bpm_asc / bpm_desc keep NULL BPM last!
        assert_eq!(ids_of("", "bpm_asc"), vec!["A1", "A2", "A3"]);
        assert_eq!(ids_of("", "bpm_desc"), vec!["A2", "A1", "A3"]);
        assert_eq!(ids_of("", "lufs_desc"), vec!["A2", "A1", "A3"]);

        // Smart-folder conditions: bpm, audioKey, audioLufs, audioUcs
        let cond = serde_json::json!([{
            "match": "AND",
            "rules": [
                {"property": "bpm", "method": "between", "value": [90, 100]},
                {"property": "audioKey", "method": "equal", "value": "A minor"},
                {"property": "audioLufs", "method": "<=", "value": [-14.0]},
                {"property": "audioUcs", "method": "contain", "value": "EXPL"}
            ]
        }]);
        let (rows, total, _) = query_ex(
            &lib,
            &QueryParams {
                conditions: Some(&cond),
                ..Default::default()
            },
        );
        assert_eq!(total, 1);
        assert_eq!(rows[0].id, "A1");

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn phase3_4_dsl_v3_spatial_aigc_code_doc_site_and_sorts() {
        use crate::library::Library;
        use std::fs;
        use trove_store::{AssetDomainMetaRow, Store};

        let dir = unique_temp_path("trove_phase34_dsl", ".trovelib");
        fs::create_dir_all(&dir).unwrap();
        let mut store = Store::create_managed(&dir, "P34Q").unwrap();

        let mk = |id: &str, name: &str, ext: &str, url: &str| {
            make_upsert(trove_store::AssetRow {
                url: url.into(),
                ..make_asset_row(id, name, ext)
            })
        };

        let upserts = vec![
            mk("M1", "HeroMesh", "glb", "https://sketchfab.com/models/hero"),
            mk("M2", "LowPolyCube", "obj", "https://github.com/org/repo"),
            mk("M3", "ShortGuide", "epub", "https://docs.github.com/guide"),
        ];
        store.upsert_assets_batch(&upserts, "seed p34").unwrap();
        let enrichments = vec![
            trove_store::compound_reconcile::V3ProbeEnrichment {
                asset_id: "M1".into(),
                domain: trove_types::AssetDomain::Spatial3d as u8,
                subtype: trove_types::AssetSubtype::MeshModel as u8,
                card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
                traits: trove_types::trait_bits::SCENE_3D | trove_types::trait_bits::PBR_MATERIAL,
                frame_count: 1,
                domain_meta: Some(AssetDomainMetaRow {
                    asset_id: "M1".into(),
                    mesh_triangles: Some(42_000),
                    pbr_slots_mask: 0b0011, // albedo + normal
                    ..Default::default()
                }),
                ..Default::default()
            },
            trove_store::compound_reconcile::V3ProbeEnrichment {
                asset_id: "M2".into(),
                domain: trove_types::AssetDomain::Spatial3d as u8,
                subtype: trove_types::AssetSubtype::MeshModel as u8,
                card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
                traits: trove_types::trait_bits::SCENE_3D,
                frame_count: 1,
                domain_meta: Some(AssetDomainMetaRow {
                    asset_id: "M2".into(),
                    mesh_triangles: Some(1_200),
                    aigc_arch: Some("sdxl".into()),
                    code_lang: Some("rust".into()),
                    page_count: Some(24),
                    ..Default::default()
                }),
                ..Default::default()
            },
            trove_store::compound_reconcile::V3ProbeEnrichment {
                asset_id: "M3".into(),
                domain: trove_types::AssetDomain::TextCode as u8,
                subtype: trove_types::AssetSubtype::EbookComic as u8,
                card_grammar: trove_types::CardGrammar::TypoText as u8,
                traits: trove_types::trait_bits::EBOOK_SPREAD,
                frame_count: 1,
                domain_meta: Some(AssetDomainMetaRow {
                    asset_id: "M3".into(),
                    page_count: Some(8),
                    ..Default::default()
                }),
                ..Default::default()
            },
        ];
        store
            .apply_v3_import_enrichments("managed", &enrichments, &[])
            .unwrap();
        drop(store);

        let lib = Library::open(&dir, None).unwrap();
        let ids_of = |q: &str, sort: &str| -> Vec<String> {
            let (rows, total, _) = query_ex(
                &lib,
                &QueryParams {
                    q: if q.is_empty() { None } else { Some(q) },
                    sort,
                    ..Default::default()
                },
            );
            assert_eq!(
                total,
                query_count_only(
                    &lib,
                    &QueryParams {
                        q: if q.is_empty() { None } else { Some(q) },
                        ..Default::default()
                    }
                )
            );
            rows.into_iter().map(|r| r.id.clone()).collect()
        };

        assert_eq!(ids_of("tris>=10000", "name_asc"), vec!["M1"]);
        assert_eq!(ids_of("tris:1000..5000", "name_asc"), vec!["M2"]);
        assert_eq!(ids_of("pbr:normal", "name_asc"), vec!["M1"]);
        assert_eq!(ids_of("arch:sdxl", "name_asc"), vec!["M2"]);
        assert_eq!(ids_of("lang:rust", "name_asc"), vec!["M2"]);
        assert_eq!(ids_of("pages>=10", "name_asc"), vec!["M2"]);
        assert_eq!(ids_of("site:github.com", "name_asc"), vec!["M2", "M3"]);

        // Sorts keep NULLs last
        assert_eq!(ids_of("", "tris_desc"), vec!["M1", "M2", "M3"]);
        assert_eq!(ids_of("", "tris_asc"), vec!["M2", "M1", "M3"]);
        assert_eq!(ids_of("", "pages_asc"), vec!["M3", "M2", "M1"]);
        assert_eq!(ids_of("", "pages_desc"), vec!["M2", "M3", "M1"]);

        // Smart-folder conditions
        let cond = serde_json::json!([{
            "match": "AND",
            "rules": [
                {"property": "meshTriangles", "method": ">=", "value": [10000]},
                {"property": "pbrSlots", "method": "intersection", "value": ["normal"]}
            ]
        }]);
        let (rows, total, _) = query_ex(
            &lib,
            &QueryParams {
                conditions: Some(&cond),
                ..Default::default()
            },
        );
        assert_eq!(total, 1);
        assert_eq!(rows[0].id, "M1");

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn wave1_video_dsl_ai_seed_and_live_video_bookmark_search_with_fts() {
        use std::fs;
        use trove_store::{AssetAiMetaRow, AssetDomainMetaRow, AssetRow, AssetUpsert, Store};

        let dir = unique_temp_path("trove_q_wave1", ".trovelib");
        let mut store = Store::create_managed(&dir, "QWave1").unwrap();
        store.ensure_fts_index().unwrap();

        let mk = |id: &str, name: &str, ext: &str, w: f64, h: f64, dur: Option<f64>, ai: Option<AssetAiMetaRow>| AssetUpsert {
            ai_meta: ai,
            ..make_upsert(AssetRow {
                rel_path: format!("00/{id}__{name}.{ext}"),
                width: Some(w),
                height: Some(h),
                size_bytes: 5_000_000,
                duration_sec: dur,
                star: 4,
                ..make_asset_row(id, name, ext)
            })
        };

        store
            .upsert_assets_batch(
                &[
                    mk("V1", "cine_shot", "mov", 3840.0, 2160.0, Some(12.0), None),
                    mk("V2", "vertical_reel", "mp4", 1080.0, 1920.0, Some(6.0), None),
                    mk(
                        "A1",
                        "ai_render",
                        "png",
                        1024.0,
                        1024.0,
                        None,
                        Some(AssetAiMetaRow {
                            asset_id: "A1".into(),
                            generator: Some("ComfyUI".into()),
                            prompt: "volumetric fog".into(),
                            negative_prompt: String::new(),
                            model_name: Some("flux1".into()),
                            model_hash: None,
                            sampler: Some("dpmpp_2m_sde".into()),
                            scheduler: None,
                            steps: Some(28),
                            cfg_scale: Some(7.0),
                            seed: Some("8844221199".into()),
                            loras_json: None,
                            workflow_json: None,
                            raw_params_text: None,
                        }),
                    ),
                ],
                "seed wave1",
            )
            .unwrap();

        let enrichments = vec![
            trove_store::compound_reconcile::V3ProbeEnrichment {
                asset_id: "V1".into(),
                domain: trove_types::AssetDomain::MotionVideo as u8,
                subtype: trove_types::AssetSubtype::VideoClip as u8,
                card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
                traits: trove_types::trait_bits::ANIMATED
                    | trove_types::trait_bits::HAS_AUDIO
                    | trove_types::trait_bits::HAS_ALPHA
                    | trove_types::trait_bits::LOG_COLOR_SPACE
                    | trove_types::trait_bits::TIMED_SUBTITLE,
                frame_count: 1,
                domain_meta: Some(AssetDomainMetaRow {
                    asset_id: "V1".into(),
                    meta_json: Some(
                        serde_json::json!({
                            "fps": 23.976,
                            "videoCodec": "prores_4444",
                            "bitrateKbps": 180000,
                            "hasAudio": true,
                            "hasAlpha": true,
                            "audioChannels": 2,
                            "logProfile": "S-Log3",
                            "startTimecode": "01:00:00:00"
                        })
                        .to_string(),
                    ),
                    ..Default::default()
                }),
                ..Default::default()
            },
            trove_store::compound_reconcile::V3ProbeEnrichment {
                asset_id: "V2".into(),
                domain: trove_types::AssetDomain::MotionVideo as u8,
                subtype: trove_types::AssetSubtype::VideoClip as u8,
                card_grammar: trove_types::CardGrammar::VisualCanvas as u8,
                traits: trove_types::trait_bits::ANIMATED,
                frame_count: 1,
                domain_meta: Some(AssetDomainMetaRow {
                    asset_id: "V2".into(),
                    meta_json: Some(
                        serde_json::json!({
                            "fps": 60.0,
                            "isVfr": true,
                            "videoCodec": "hevc",
                            "bitrateKbps": 22000,
                            "hasAudio": false
                        })
                        .to_string(),
                    ),
                    ..Default::default()
                }),
                ..Default::default()
            },
        ];
        store
            .apply_v3_import_enrichments("managed", &enrichments, &[])
            .unwrap();
        store
            .workflow_mutate_json(
                "video_bookmarks.set",
                r#"{"assetId":"V1","bookmarks":[{"ts":2.5,"label":"HeroTurn","note":"golden hour flare"},{"ts":8.0,"label":"CutOut"}]}"#,
            )
            .unwrap();
        drop(store);

        let mut lib = Library::open(&dir, None).unwrap();
        let ids_of = |lib: &Library, q: &str| -> Vec<String> {
            let (rows, total, _) = query_ex(
                lib,
                &QueryParams {
                    q: Some(q),
                    sort: "name_asc",
                    ..Default::default()
                },
            );
            assert_eq!(
                total,
                query_count_only(
                    lib,
                    &QueryParams {
                        q: Some(q),
                        ..Default::default()
                    }
                ),
                "count_only parity failed for `{q}`"
            );
            rows.into_iter().map(|r| r.id.clone()).collect()
        };

        assert_eq!(ids_of(&lib, "fps:24"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "fps:23.5..24.5"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "fps>=60"), vec!["V2"]);
        assert_eq!(ids_of(&lib, "codec:prores"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "codec:h265"), vec!["V2"]);
        assert_eq!(ids_of(&lib, "ratio:16:9"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "ratio:9:16"), vec!["V2"]);
        assert_eq!(ids_of(&lib, "res:4k"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "res>=1080p"), vec!["V1", "V2"]);
        assert_eq!(ids_of(&lib, "bitrate>=50"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "hasaudio:true"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "silent:true"), vec!["V2"]);
        assert_eq!(ids_of(&lib, "log:slog3"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "has:log"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "has:alpha"), vec!["A1", "V1"]);
        assert_eq!(ids_of(&lib, "domain:motion_video has:alpha"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "has:transcript"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "has:markers"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "has:bookmarks"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "markers>=2"), vec!["V1"]);
        // Free-text matches AI seed, AI sampler, AND video bookmark label/note under FTS5!
        assert_eq!(ids_of(&lib, "8844221199"), vec!["A1"]);
        assert_eq!(ids_of(&lib, "dpmpp_2m_sde"), vec!["A1"]);
        assert_eq!(ids_of(&lib, "HeroTurn"), vec!["V1"]);
        assert_eq!(ids_of(&lib, "golden"), vec!["V1"]);

        // Live sync_from_store_delta after updating V2 bookmarks reflects immediately in RAM!
        {
            let rep = {
                let mut g = lib.store.as_ref().unwrap().lock().unwrap();
                g.workflow_mutate_json(
                    "video_bookmarks.set",
                    r#"{"assetId":"V2","bookmarks":[{"ts":1.0,"label":"BeatDrop","note":"bass hit"}]}"#,
                )
                .unwrap()
            };
            lib.sync_from_store_delta(&rep.touched_asset_ids, false, Some(rep.history));
        }
        assert_eq!(ids_of(&lib, "has:markers"), vec!["V1", "V2"]);
        assert_eq!(ids_of(&lib, "BeatDrop"), vec!["V2"]);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn collector_watch_stats_dsl_sorts_vault_exclusion_and_nfo_search_with_fts() {
        use trove_store::{AssetDomainMetaRow, AssetRow, AssetUpsert, FolderCreate, Store};
        use trove_types::{AssetDomain, AssetSubtype, CardGrammar};

        let dir = unique_temp_path("trove_collector_query", ".trovelib");
        let mut store = Store::create_managed(&dir, "CollectorQuery").unwrap();
        let _ = store.ensure_fts_index();

        // Create folder hierarchy: F_PUB, F_VAULT -> F_VAULT_SUB
        store
            .create_folders_batch(
                &[
                    make_folder("F_PUB", "Public"),
                    FolderCreate { sort_order: 1, ..make_folder("F_VAULT", "Secret Vault") },
                    FolderCreate {
                        parent_id: Some("F_VAULT".into()),
                        sort_order: 2,
                        ..make_folder("F_VAULT_SUB", "Nested Private")
                    },
                ],
                "seed folders",
            )
            .unwrap();

        let mk_video = |id: &str, name: &str, fids: Vec<String>| AssetUpsert {
            folder_ids: fids,
            ..make_upsert(AssetRow {
                rel_path: format!("00/{id}__{name}.mp4"),
                mime: Some("video/mp4".into()),
                width: Some(1920.0),
                height: Some(1080.0),
                size_bytes: 1_000_000,
                duration_sec: Some(120.0),
                btime_ms: 1_700_000_000_000,
                mtime_ms: 1_700_000_000_000,
                ..make_asset_row(id, name, "mp4")
            })
        };

        store
            .upsert_assets_batch(
                &[
                    mk_video("V1", "Alpha", vec!["F_PUB".into()]),
                    mk_video("V2", "Beta", vec!["F_PUB".into()]),
                    mk_video("V3", "Gamma", vec!["F_VAULT".into()]),
                    mk_video("V4", "Delta", vec!["F_VAULT_SUB".into()]),
                    mk_video("V5", "Dual", vec!["F_PUB".into(), "F_VAULT".into()]),
                ],
                "seed videos",
            )
            .unwrap();

        // Attach NFO metadata to V1 under asset_domain_meta.meta_json["nfo"]
        store
            .apply_v3_import_enrichments(
                "managed",
                &[trove_store::compound_reconcile::V3ProbeEnrichment {
                    asset_id: "V1".into(),
                    domain: AssetDomain::MotionVideo as u8,
                    subtype: AssetSubtype::VideoClip as u8,
                    card_grammar: CardGrammar::VisualCanvas as u8,
                    traits: 0,
                    frame_count: 1,
                    domain_meta: Some(AssetDomainMetaRow {
                        asset_id: "V1".into(),
                        meta_json: Some(
                            serde_json::json!({
                                "nfo": {
                                    "title": "星际穿越",
                                    "originalTitle": "Interstellar",
                                    "year": 2014,
                                    "studio": "Paramount Pictures",
                                    "director": "Christopher Nolan",
                                    "actors": ["Matthew McConaughey", "Anne Hathaway"],
                                    "genres": ["Sci-Fi", "Adventure"],
                                    "series": "Space Odyssey Pack"
                                }
                            })
                            .to_string(),
                        ),
                        ..Default::default()
                    }),
                    ..Default::default()
                }],
                &[],
            )
            .unwrap();

        let now_ms = chrono::Utc::now().timestamp_millis();
        let d45 = now_ms - 45 * DAY_MS;
        let d2 = now_ms - 2 * DAY_MS;
        // V1: played 4x, last viewed 45 days ago; V2: played 1x, last viewed 2 days ago; V3..V5 unwatched
        for _ in 0..4 {
            store
                .workflow_mutate_json(
                    "watch_stats.record",
                    &serde_json::json!({"itemId": "V1", "deltaSeconds": 30.0, "viewedAtMs": d45, "incrementPlay": true}).to_string(),
                )
                .unwrap();
        }
        store
            .workflow_mutate_json(
                "watch_stats.record",
                &serde_json::json!({"itemId": "V2", "deltaSeconds": 10.0, "viewedAtMs": d2, "incrementPlay": true}).to_string(),
            )
            .unwrap();
        store
            .workflow_mutate_json("vault_folders.set", r#"{"folderIds":["F_VAULT"]}"#)
            .unwrap();
        drop(store);

        let mut lib = Library::open(&dir, None).unwrap();
        assert_eq!(lib.watch_stats_by_id.get("V1").map(|s| s.pc), Some(4));
        assert!(lib.vault_folder_ids.contains("F_VAULT"));
        assert!(lib.effective_vault_folder_ids.contains("F_VAULT_SUB"));

        let ids_of = |lib: &Library, q: Option<&str>, sort: &str| -> Vec<String> {
            let (rows, _, _) = query_ex(
                lib,
                &QueryParams {
                    q,
                    sort,
                    ..Default::default()
                },
            );
            rows.into_iter().map(|r| r.id.clone()).collect()
        };

        // 1. Watch Footprint DSL
        assert_eq!(ids_of(&lib, Some("watched:true"), "name_asc"), vec!["V1", "V2"]);
        assert_eq!(ids_of(&lib, Some("unwatched:true"), "name_asc"), vec!["V4", "V5", "V3"]);
        assert_eq!(ids_of(&lib, Some("playcount:0"), "name_asc"), vec!["V4", "V5", "V3"]);
        assert_eq!(ids_of(&lib, Some("playcount>=3"), "name_asc"), vec!["V1"]);
        assert_eq!(ids_of(&lib, Some("playcount:1..5"), "name_asc"), vec!["V1", "V2"]);
        assert_eq!(ids_of(&lib, Some("lastviewed>=30"), "name_asc"), vec!["V1"]);
        assert_eq!(ids_of(&lib, Some("lastviewed<=7"), "name_asc"), vec!["V2"]);

        // 2. Canonical conditions via ItemWithWatch
        let cond_stale = serde_json::json!([{
            "match": "AND",
            "rules": [
                {"property": "playCount", "method": ">=", "value": [3]},
                {"property": "lastViewedDays", "method": ">=", "value": [30]}
            ]
        }]);
        let (cond_rows, _, _) = query_ex(
            &lib,
            &QueryParams {
                conditions: Some(&cond_stale),
                sort: "name_asc",
                ..Default::default()
            },
        );
        assert_eq!(
            cond_rows.into_iter().map(|r| r.id.clone()).collect::<Vec<_>>(),
            vec!["V1"]
        );

        // 3. Sorts: playcount_desc/asc, lastviewed_desc/asc, deterministic random_seed_<u64>
        assert_eq!(ids_of(&lib, None, "playcount_desc")[..2], ["V1", "V2"]);
        assert_eq!(ids_of(&lib, None, "playcount_asc")[3..], ["V2", "V1"]);
        assert_eq!(ids_of(&lib, None, "lastviewed_desc")[..2], ["V2", "V1"]);
        assert_eq!(ids_of(&lib, None, "lastviewed_asc")[..2], ["V1", "V2"]);

        let shuf_a1 = ids_of(&lib, None, "random_seed_42");
        let shuf_a2 = ids_of(&lib, None, "random_seed_42");
        let shuf_b = ids_of(&lib, None, "random_seed_999999");
        let shuf_fb = ids_of(&lib, None, "random");
        assert_eq!(shuf_a1, shuf_a2, "same random_seed must be deterministic");
        assert_eq!(shuf_a1.len(), 5);
        assert_eq!(shuf_fb.len(), 5);
        assert_ne!(shuf_a1, shuf_b, "different random_seed must permute order");

        // 4. `-folder:<id>` and `-folder:"<id>"` exclude vault folder + descendants + dual-folder items
        assert_eq!(ids_of(&lib, Some("-folder:F_VAULT"), "name_asc"), vec!["V1", "V2"]);
        assert_eq!(ids_of(&lib, Some(r#"-folder:"F_VAULT""#), "name_asc"), vec!["V1", "V2"]);

        // 5. NFO free-text search works even with FTS5 active (actor / director / studio / series / title)
        assert_eq!(ids_of(&lib, Some("McConaughey"), "name_asc"), vec!["V1"]);
        assert_eq!(ids_of(&lib, Some("Christopher Nolan"), "name_asc"), vec!["V1"]);
        assert_eq!(ids_of(&lib, Some("Paramount"), "name_asc"), vec!["V1"]);
        assert_eq!(ids_of(&lib, Some("Space Odyssey"), "name_asc"), vec!["V1"]);
        assert_eq!(ids_of(&lib, Some("星际穿越"), "name_asc"), vec!["V1"]);

        // 6. Live sync_from_store_delta reflects watch_stats.reset immediately without reload
        {
            let rep = {
                let mut g = lib.store.as_ref().unwrap().lock().unwrap();
                g.workflow_mutate_json("watch_stats.reset", r#"{"itemId":"V1"}"#)
                    .unwrap()
            };
            lib.sync_from_store_delta(&rep.touched_asset_ids, false, Some(rep.history));
        }
        assert_eq!(ids_of(&lib, Some("watched:true"), "name_asc"), vec!["V2"]);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn count_only_pure_index_fast_path_matches_full_query() {
        let dir = unique_temp_path("trove_count_only_parity", ".trovelib");
        let _ = fs::remove_dir_all(&dir);
        let mut store = trove_store::Store::create_managed(&dir, "CountParity").unwrap();
        let mk_folder = |id: &str, parent: Option<&str>, name: &str, sort_order: i64| {
            trove_store::FolderCreate {
                parent_id: parent.map(str::to_string),
                sort_order,
                ..make_folder(id, name)
            }
        };
        store
            .create_folders_batch(
                &[
                    mk_folder("F_ROOT", None, "Root", 0),
                    mk_folder("F_CHILD", Some("F_ROOT"), "Child", 1),
                    mk_folder("F_VAULT", None, "Vault", 2),
                ],
                "seed folders",
            )
            .unwrap();

        let mk_upsert = |id: &str,
                         ext: &str,
                         folders: Vec<&str>,
                         tags: Vec<&str>,
                         is_deleted: bool,
                         star: i64| trove_store::AssetUpsert {
            folder_ids: folders.into_iter().map(str::to_string).collect(),
            tags: tags.into_iter().map(str::to_string).collect(),
            ..make_upsert(trove_store::AssetRow {
                width: Some(1280.0),
                height: Some(720.0),
                btime_ms: 1_700_000_000_000,
                mtime_ms: 1_700_000_000_000,
                star,
                is_deleted,
                deleted_at_ms: if is_deleted { Some(1_700_000_001_000) } else { None },
                ..make_asset_row(id, id, ext)
            })
        };

        store
            .upsert_assets_batch(
                &[
                    mk_upsert("I1", "png", vec!["F_ROOT"], vec!["hero"], false, 5),
                    mk_upsert("I2", "jpg", vec!["F_CHILD"], vec!["hero", "extra"], false, 3),
                    mk_upsert("I3", "png", vec![], vec![], false, 0),
                    mk_upsert("I4", "png", vec!["F_VAULT"], vec!["hero"], false, 5),
                    mk_upsert("I5", "mp4", vec!["F_ROOT"], vec!["hero"], true, 4),
                ],
                "seed",
            )
            .unwrap();
        store
            .workflow_mutate_json("vault_folders.set", r#"{"folderIds":["F_VAULT"]}"#)
            .unwrap();
        drop(store);

        let lib = Library::open(&dir, None).unwrap();
        let assert_parity = |label: &str, p: QueryParams<'_>| {
            let mut full_p = p.clone();
            full_p.count_only = false;
            let (rows, full_total, _) = query_v2(&lib, &full_p, None, 0);
            let fast_cnt = query_count_only(&lib, &p);
            assert_eq!(rows.len(), full_total, "{label}: rows.len vs full_total");
            assert_eq!(fast_cnt, full_total, "{label}: count_only vs full_total");
        };

        // Pure single-index O(1) cases
        assert_parity("tag_hero", QueryParams { tag: Some("hero"), ..Default::default() });
        assert_parity("tag_upper", QueryParams { tag: Some("HERO"), ..Default::default() });
        assert_parity("ext_png", QueryParams { ext: Some("png"), ..Default::default() });
        assert_parity("folder_leaf", QueryParams { folder: Some("F_CHILD"), ..Default::default() });
        assert_parity("folder_tree", QueryParams { folder: Some("F_ROOT"), ..Default::default() });
        assert_parity("untagged", QueryParams { untagged: true, ..Default::default() });
        assert_parity("unfiled", QueryParams { unfiled: true, ..Default::default() });
        assert_parity("deleted_only", QueryParams { deleted_only: true, ..Default::default() });

        // Compound / MCP cases MUST NOT skip secondary filters
        assert_parity(
            "tag_and_ext",
            QueryParams {
                tag: Some("hero"),
                ext: Some("png"),
                ..Default::default()
            },
        );
        assert_parity(
            "tag_and_q",
            QueryParams {
                tag: Some("hero"),
                q: Some("star>=5"),
                ..Default::default()
            },
        );
        assert_parity(
            "tag_mcp_hides_vault",
            QueryParams {
                tag: Some("hero"),
                mcp_context: true,
                ..Default::default()
            },
        );
        assert_eq!(
            query_count_only(
                &lib,
                &QueryParams {
                    tag: Some("hero"),
                    ..Default::default()
                }
            ),
            3
        );
        assert_eq!(
            query_count_only(
                &lib,
                &QueryParams {
                    tag: Some("hero"),
                    mcp_context: true,
                    ..Default::default()
                }
            ),
            2
        );

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn query_parser_depth_cap_not_collapse_pagination_oob_and_nan_sort_safety() {
        use std::time::{SystemTime, UNIX_EPOCH};
        use trove_store::{AssetRow, AssetUpsert, Store};
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_q_hard_{}_{nanos}", std::process::id()));
        let mut store = Store::create_managed(&dir, "QHard").unwrap();
        let make_row = |id: &str, name: &str, dur: Option<f64>| AssetUpsert {
            asset: AssetRow {
                id: id.into(),
                root_id: "managed".into(),
                rel_path: format!("00/{id}__{name}.mp4"),
                fs_dev: None,
                fs_ino: None,
                content_prefix_sha1: None,
                content_sha256: None,
                name: name.into(),
                ext: "mp4".into(),
                mime: Some("video/mp4".into()),
                width: Some(1920.0),
                height: Some(1080.0),
                size_bytes: 100,
                duration_sec: dur,
                btime_ms: 1000,
                mtime_ms: 1000,
                file_mtime_ns: 0,
                star: 3,
                triage: 0,
                is_deleted: false,
                deleted_at_ms: None,
                is_missing: false,
                url: String::new(),
                annotation: String::new(),
                dominant_rgb: None,
                palettes_json: None,
                thumb_rel_path: None,
                thumb_max_dim: 0,
                ai_privacy: 0,
                extra_json: None,
            },
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        store
            .upsert_assets_batch(
                &[
                    make_row("A1", "cat_clip", Some(5.0)),
                    make_row("A2", "dog_clip", Some(12.0)),
                ],
                "seed",
            )
            .unwrap();
        drop(store);

        let mut lib = Library::open(&dir, None).unwrap();

        // 1. Deeply nested parens & consecutive NOT chains must NOT stack-overflow
        let deep_parens = format!("{}cat{}", "(".repeat(20_000), ")".repeat(20_000));
        let (_, _, _) = query_v2(
            &lib,
            &QueryParams {
                q: Some(&deep_parens),
                ..Default::default()
            },
            None,
            0,
        );

        let deep_neg_parens = format!("{}cat{}", "-(".repeat(20_000), ")".repeat(20_000));
        let (_, _, _) = query_v2(
            &lib,
            &QueryParams {
                q: Some(&deep_neg_parens),
                ..Default::default()
            },
            None,
            0,
        );

        let even_nots = format!("{}cat", "NOT ".repeat(20_000));
        let (rows_even, tot_even, _) = query_v2(
            &lib,
            &QueryParams {
                q: Some(&even_nots),
                ..Default::default()
            },
            None,
            0,
        );
        assert_eq!(tot_even, 1);
        assert_eq!(rows_even[0].id, "A1");

        let odd_nots = format!("{}cat", "NOT ".repeat(20_001));
        let (rows_odd, tot_odd, _) = query_v2(
            &lib,
            &QueryParams {
                q: Some(&odd_nots),
                ..Default::default()
            },
            None,
            0,
        );
        assert_eq!(tot_odd, 1);
        assert_eq!(rows_odd[0].id, "A2");

        // 2. limit: None + offset > total must NOT panic (both default-sorted & custom-sorted paths)
        let (rows_oob1, tot_oob1, _) = query_v2(
            &lib,
            &QueryParams {
                sort: "name_asc",
                offset: 999,
                limit: None,
                ..Default::default()
            },
            None,
            0,
        );
        assert!(rows_oob1.is_empty());
        assert_eq!(tot_oob1, 2);

        let (rows_oob2, tot_oob2, _) = query_v2(
            &lib,
            &QueryParams {
                sort: "btime_desc",
                offset: 999,
                limit: None,
                ..Default::default()
            },
            None,
            0,
        );
        assert!(rows_oob2.is_empty());
        assert_eq!(tot_oob2, 2);

        // 3. NaN floats in duration / px / bpm / lufs must sort cleanly via total_cmp without panic
        lib.records[0].duration = Some(f32::NAN);
        lib.records[0].px = f64::NAN;
        let mut dm0 = crate::record::DomainMetaSummary::default();
        dm0.audio_bpm = Some(f32::NAN as _);
        dm0.audio_lufs = Some(f32::NAN as _);
        lib.records[0].domain_meta = Some(Box::new(dm0));
        let mut dm1 = crate::record::DomainMetaSummary::default();
        dm1.audio_bpm = Some(120.0 as _);
        dm1.audio_lufs = Some(-14.0 as _);
        lib.records[1].domain_meta = Some(Box::new(dm1));

        for sort in ["duration_asc", "duration_desc", "px_asc", "bpm_asc", "lufs_desc"] {
            let (sorted, total, _) = query_v2(
                &lib,
                &QueryParams {
                    sort,
                    ..Default::default()
                },
                None,
                0,
            );
            assert_eq!(total, 2);
            assert_eq!(sorted.len(), 2);
        }

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn wave2_bilingual_relative_dates_parsing_and_query() {
        use std::time::{SystemTime, UNIX_EPOCH};
        use trove_store::Store;

        // 1. Bilingual parity assertions
        let today = parse_date_value("today").expect("today");
        assert_eq!(parse_date_value("TODAY"), Some(today));
        assert_eq!(parse_date_value("今天"), Some(today));
        assert_eq!(parse_date_value("今日"), Some(today));

        let yesterday = parse_date_value("yesterday").expect("yesterday");
        assert_eq!(parse_date_value("昨天"), Some(yesterday));
        assert_eq!(parse_date_value("昨日"), Some(yesterday));
        assert!(yesterday.1 < today.0);

        let this_week = parse_date_value("thisweek").expect("thisweek");
        assert_eq!(parse_date_value("this_week"), Some(this_week));
        assert_eq!(parse_date_value("本周"), Some(this_week));
        assert_eq!(parse_date_value("这周"), Some(this_week));
        assert!(this_week.0 <= today.0 && this_week.1 == today.1);

        let this_month = parse_date_value("thismonth").expect("thismonth");
        assert_eq!(parse_date_value("本月"), Some(this_month));
        assert_eq!(parse_date_value("这个月"), Some(this_month));
        assert!(this_month.0 <= today.0 && this_month.1 == today.1);

        let this_year = parse_date_value("thisyear").expect("thisyear");
        assert_eq!(parse_date_value("今年"), Some(this_year));
        assert_eq!(parse_date_value("本年"), Some(this_year));
        assert!(this_year.0 <= this_month.0 && this_year.1 == today.1);

        let last7d = parse_date_value("last7d").expect("last7d");
        assert_eq!(parse_date_value("7d"), Some(last7d));
        assert_eq!(parse_date_value("最近7天"), Some(last7d));
        assert_eq!(parse_date_value("近7天"), Some(last7d));
        assert_eq!(parse_date_value("最近一周"), Some(last7d));
        assert!(last7d.0 < yesterday.0 && last7d.1 == today.1);

        let last30d = parse_date_value("last30d").expect("last30d");
        assert_eq!(parse_date_value("30d"), Some(last30d));
        assert_eq!(parse_date_value("最近30天"), Some(last30d));
        assert_eq!(parse_date_value("近30天"), Some(last30d));
        assert_eq!(parse_date_value("最近一月"), Some(last30d));
        assert!(last30d.0 < last7d.0 && last30d.1 == today.1);

        // 2. End-to-end btime DSL query with bilingual relative dates
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_w2_dates_{nanos}.trovelib"));
        let mut store = Store::create_managed(&dir, "DatesTest").unwrap();
        let mut row_today = make_asset_row("D_TODAY", "today_shot", "png");
        row_today.btime_ms = today.0 + 3_600_000;
        let mut row_yday = make_asset_row("D_YDAY", "yday_shot", "png");
        row_yday.btime_ms = yesterday.0 + 3_600_000;
        let mut row_old = make_asset_row("D_OLD", "old_shot", "png");
        row_old.btime_ms = last30d.0 - 10 * DAY_MS;
        store
            .upsert_assets_batch(
                &[make_upsert(row_today), make_upsert(row_yday), make_upsert(row_old)],
                "seed dates",
            )
            .unwrap();
        drop(store);

        let lib = Library::open(&dir, None).unwrap();
        let ids_for = |q: &str| -> Vec<String> {
            let (rows, _, _) = query_v2(
                &lib,
                &QueryParams {
                    q: Some(q),
                    sort: "name_asc",
                    ..Default::default()
                },
                None,
                0,
            );
            rows.into_iter().map(|r| r.id.clone()).collect()
        };

        assert_eq!(ids_for("btime:today"), vec!["D_TODAY"]);
        assert_eq!(ids_for("btime:今天"), vec!["D_TODAY"]);
        assert_eq!(ids_for("btime:yesterday"), vec!["D_YDAY"]);
        assert_eq!(ids_for("btime:昨天"), vec!["D_YDAY"]);
        assert_eq!(ids_for("btime:last7d"), vec!["D_TODAY", "D_YDAY"]);
        assert_eq!(ids_for("btime:最近7天"), vec!["D_TODAY", "D_YDAY"]);
        assert_eq!(ids_for("btime:last30d"), vec!["D_TODAY", "D_YDAY"]);
        assert_eq!(ids_for("btime:最近30天"), vec!["D_TODAY", "D_YDAY"]);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn wave2_dsl_v3_82_conditions_sparse_lookups_fts5_short_cjk_and_delta_sync() {
        use serde_json::json;
        use std::time::{SystemTime, UNIX_EPOCH};
        use trove_store::{AssetAiMetaRow, Store};
        use trove_types::{AssetDomain, AssetRepresentation, AssetSubtype};

        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_w2_full_{nanos}.trovelib"));
        let mut store = Store::create_managed(&dir, "Wave2Full").unwrap();
        store.ensure_fts_index().unwrap();

        let mut hero = make_asset_row("A_HERO", "hero_portrait", "png");
        hero.annotation = "Client approved hero look".into();
        let mut blur_ai = make_asset_row("A_BLUR", "blurry_gen", "mp4");
        blur_ai.annotation = "".into();
        let plain = make_asset_row("A_PLAIN", "bare_ref", "jpg");
        let model = make_asset_row("A_MODEL", "flux_dev_v1", "safetensors");

        let mut hero_up = make_upsert(hero);
        hero_up.ai_meta = Some(AssetAiMetaRow {
            asset_id: "A_HERO".into(),
            generator: Some("ComfyUI".into()),
            prompt: "neon portrait in rain".into(),
            negative_prompt: String::new(),
            model_name: Some("flux_dev_v1.safetensors".into()),
            model_hash: None,
            sampler: None,
            scheduler: None,
            seed: None,
            steps: None,
            cfg_scale: None,
            loras_json: None,
            workflow_json: None,
            raw_params_text: None,
        });
        let blur_up = make_upsert(blur_ai);

        store
            .upsert_assets_batch(
                &[hero_up, blur_up, make_upsert(plain), make_upsert(model)],
                "seed wave2",
            )
            .unwrap();
        store
            .conn()
            .execute(
                "UPDATE assets SET domain = ?1, subtype = ?2, representation = ?3 WHERE id = 'A_MODEL'",
                [
                    AssetDomain::CreativeAi as i64,
                    AssetSubtype::AigcModel as i64,
                    AssetRepresentation::Atomic as i64,
                ],
            )
            .unwrap();

        // Populate C2PA domain_meta JSON on A_HERO & A_BLUR
        store
            .workflow_mutate_json(
                "domain_meta.upsert",
                &json!({
                    "assetId": "A_HERO",
                    "metaJson": json!({
                        "c2pa": {
                            "hasC2pa": true,
                            "issuer": "Sony Corporation",
                            "digitalSourceType": "camera",
                            "claimGenerator": "Sony ILCE-1",
                            "actions": ["c2pa.captured"],
                            "verifiedChain": true
                        }
                    }).to_string()
                })
                .to_string(),
            )
            .unwrap();
        store
            .workflow_mutate_json(
                "domain_meta.upsert",
                &json!({
                    "assetId": "A_BLUR",
                    "metaJson": json!({
                        "c2pa": {
                            "hasC2pa": true,
                            "issuer": "OpenAI",
                            "digitalSourceType": "ai_generated",
                            "claimGenerator": "DALL-E",
                            "actions": ["c2pa.created"],
                            "verifiedChain": true
                        }
                    }).to_string()
                })
                .to_string(),
            )
            .unwrap();

        // Batch upsert quality & AI enrichment (with shadow tags + FTS5)
        let (_, q_res) = store
            .workflow_mutate_with_result_json(
                "asset_quality.batch_upsert",
                &json!({
                    "items": [
                        {"assetId": "A_HERO", "aestheticScore": 0.92, "sharpScore": 0.88, "blurScore": 0.08, "eyesClosed": false, "isUtility": false},
                        {"assetId": "A_BLUR", "aestheticScore": 0.28, "sharpScore": 0.14, "blurScore": 0.84, "eyesClosed": true, "isUtility": true}
                    ]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(q_res, Some(json!({"upserted": 2})));

        let (_, ai_res) = store
            .workflow_mutate_with_result_json(
                "asset_ai_enrichment.batch_upsert",
                &json!({
                    "items": [
                        {
                            "assetId": "A_HERO",
                            "caption": "霓虹雨夜街头人像特写",
                            "style": "Cyberpunk Noir",
                            "lighting": "Volumetric Rim",
                            "mood": "Melancholic",
                            "shadowTags": ["霓虹", "雨夜", "neon_street"]
                        },
                        {
                            "assetId": "A_BLUR",
                            "caption": "blurry receipt scan",
                            "style": "Utility Doc",
                            "lighting": "Flat Overhead",
                            "mood": "Neutral",
                            "shadowTags": ["receipt"]
                        }
                    ]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(ai_res, Some(json!({"upserted": 2})));

        // Video bookmark comment on A_BLUR (so `comments` matches without annotation)
        store
            .workflow_mutate_json(
                "video_bookmarks.upsert",
                &json!({
                    "assetId": "A_BLUR",
                    "bookmarks": [{"timeSec": 4.2, "label": "重点转场镜头", "note": "Need trim"}]
                })
                .to_string(),
            )
            .unwrap();

        // Timed transcript on A_BLUR (sets HAS_TRANSCRIPT + cold text + FTS5)
        let (_, txt_res) = store
            .workflow_mutate_with_result_json(
                "asset_text.replace",
                &json!({
                    "assetId": "A_BLUR",
                    "sourceKind": "transcript",
                    "lang": "zh-Hans",
                    "chunks": [
                        {"chunkIndex": 0, "tsStartSec": 1.5, "tsEndSec": 5.0, "text": "光影转场测试台词"}
                    ]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(txt_res, Some(json!({"written": 1})));

        // Reconcile AIGC lineage links (A_MODEL -> A_HERO model_sample)
        let (_, link_res) = store
            .workflow_mutate_with_result_json("aigc_links.reconcile", r#"{}"#)
            .unwrap();
        assert_eq!(link_res, Some(json!({"created": 1, "skipped": 0})));

        // Add 2 revision rows to A_HERO via `asset_members(role='revision')`
        store
            .conn()
            .execute(
                "INSERT INTO asset_members (id, parent_asset_id, role, rel_path, ext, size_bytes, sort_order) \
                 VALUES ('REV1', 'A_HERO', 'revision', 'media/a_/A_HERO__rev1__hero.png', 'png', 1024, 1), \
                        ('REV2', 'A_HERO', 'revision', 'media/a_/A_HERO__rev2__hero.png', 'png', 2048, 2)",
                [],
            )
            .unwrap();
        drop(store);

        let mut lib = Library::open(&dir, None).unwrap();

        // 1. Verify read-only sparse RAM lookups for `#78 card_meta_slab` bits 7..=10
        let hero_idx = lib.id_to_idx["A_HERO"];
        let blur_idx = lib.id_to_idx["A_BLUR"];
        let plain_idx = lib.id_to_idx["A_PLAIN"];

        let q_hero = lib.quality_meta_for(hero_idx).expect("hero quality");
        assert!((q_hero.aesthetic_score.unwrap() - 0.92).abs() < 1e-4);
        assert!(!q_hero.eyes_closed && !q_hero.is_utility);
        assert!(lib.quality_meta_for(plain_idx).is_none());

        let ai_hero = lib.ai_enrichment_for(hero_idx).expect("hero ai");
        assert_eq!(ai_hero.style, "Cyberpunk Noir");
        assert!(lib.ai_enrichment_for(plain_idx).is_none());

        assert_eq!(lib.rev_link_counts_for(hero_idx), Some((2, 1)));
        assert!(lib.rev_link_counts_for(plain_idx).is_none());

        let c2pa_hero = lib.c2pa_summary_for(hero_idx).expect("hero c2pa");
        assert_eq!(c2pa_hero.digital_source_type, "camera");
        assert_eq!(c2pa_hero.issuer.as_deref(), Some("Sony Corporation"));
        assert_eq!(
            lib.c2pa_summary_for(blur_idx).map(|c| c.digital_source_type.as_str()),
            Some("ai_generated")
        );
        assert!(lib.c2pa_summary_for(plain_idx).is_none());

        // Helper for DSL queries
        let run_q = |lib: &Library, q: &str| -> Vec<String> {
            let (rows, _, _) = query_v2(
                lib,
                &QueryParams {
                    q: Some(q),
                    sort: "name_asc",
                    ..Default::default()
                },
                None,
                0,
            );
            rows.into_iter().map(|r| r.id.clone()).collect()
        };

        // 2. DSL v3 prefixes + negations + ranges
        assert_eq!(run_q(&lib, "aesthetic>=0.85"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "aesthetic:0.8..0.95"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "sharp>=0.8"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "blur<=0.2"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "is:blur"), vec!["A_BLUR"]);
        assert_eq!(run_q(&lib, "is:eyesclosed"), vec!["A_BLUR"]);
        assert_eq!(run_q(&lib, "is:utility"), vec!["A_BLUR"]);
        assert!(!run_q(&lib, "-is:utility").contains(&"A_BLUR".to_string()));
        assert_eq!(run_q(&lib, "vlm:街头"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "vlm:neon_street"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "caption:雨夜"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "style:cyberpunk"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "lighting:volumetric"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "mood:melancholic"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "link:model_sample"), vec!["A_MODEL", "A_HERO"]);
        assert_eq!(run_q(&lib, "has:links"), vec!["A_MODEL", "A_HERO"]);
        assert_eq!(run_q(&lib, "link:none"), vec!["A_PLAIN", "A_BLUR"]);
        assert_eq!(run_q(&lib, "has:revisions"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "revs>=2"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "revs:1..3"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "c2pa:camera"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "c2pa:ai_generated"), vec!["A_BLUR"]);
        assert_eq!(run_q(&lib, "c2pa:sony"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "has:c2pa"), vec!["A_BLUR", "A_HERO"]);
        assert_eq!(run_q(&lib, "c2pa:none"), vec!["A_PLAIN", "A_MODEL"]);
        assert_eq!(run_q(&lib, "has:transcript"), vec!["A_BLUR"]);
        assert_eq!(run_q(&lib, "comments:approved"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "comments:转场"), vec!["A_BLUR"]);

        // 3. FTS5 (>=3-char) + <3-char CJK Rust memory fallback on VLM, shadow tags & timed transcript
        assert_eq!(run_q(&lib, "霓虹"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "雨夜"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "Cyberpunk"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "neon_street"), vec!["A_HERO"]);
        assert_eq!(run_q(&lib, "光影转场"), vec!["A_BLUR"]);

        // 4. Smart Folder conditions (unblocked `comments` + all 12 new properties) via `ItemWithSparse`
        let run_cond = |lib: &Library, cond: serde_json::Value| -> Vec<String> {
            let (rows, _, _) = query_v2(
                lib,
                &QueryParams {
                    conditions: Some(&cond),
                    sort: "name_asc",
                    ..Default::default()
                },
                None,
                0,
            );
            rows.into_iter().map(|r| r.id.clone()).collect()
        };
        assert_eq!(
            run_cond(&lib, json!([{"match":"AND","rules":[{"property":"comments","method":"contain","value":"重点转场"}]}])),
            vec!["A_BLUR"]
        );
        assert_eq!(
            run_cond(&lib, json!([{"match":"AND","rules":[{"property":"comments","method":"contain","value":"Client approved"}]}])),
            vec!["A_HERO"]
        );
        assert_eq!(
            run_cond(&lib, json!([{"match":"AND","rules":[
                {"property":"aestheticScore","method":">=","value":[0.9]},
                {"property":"sharpScore","method":">","value":[0.8]},
                {"property":"blurScore","method":"<=","value":[0.1]},
                {"property":"eyesClosed","method":"equal","value":"false"},
                {"property":"isUtility","method":"equal","value":"false"},
                {"property":"vlmCaption","method":"contain","value":"街头人像"},
                {"property":"vlmStyle","method":"contain","value":"Cyberpunk"},
                {"property":"vlmLighting","method":"contain","value":"Volumetric"},
                {"property":"vlmMood","method":"contain","value":"Melancholic"},
                {"property":"linkKind","method":"intersection","value":["model_sample"]},
                {"property":"revisionCount","method":">=","value":[2]},
                {"property":"c2paSource","method":"equal","value":"camera"}
            ]}])),
            vec!["A_HERO"]
        );
        assert_eq!(
            run_cond(&lib, json!([{"match":"AND","rules":[
                {"property":"eyesClosed","method":"equal","value":"true"},
                {"property":"isUtility","method":"equal","value":"true"},
                {"property":"c2paSource","method":"equal","value":"ai_generated"}
            ]}])),
            vec!["A_BLUR"]
        );

        // 5. Incremental `sync_from_store_delta` refreshes sparse RAM maps without reopening
        let (touched, hist) = {
            let mtx = lib.store.as_ref().unwrap();
            let mut s = mtx.lock().unwrap();
            let (rep1, _) = s
                .workflow_mutate_with_result_json(
                    "asset_quality.batch_upsert",
                    r#"{"items":[{"assetId":"A_PLAIN","aestheticScore":0.97,"sharpScore":0.95,"blurScore":0.02}]}"#,
                )
                .unwrap();
            let (rep2, _) = s
                .workflow_mutate_with_result_json(
                    "asset_ai_enrichment.batch_upsert",
                    r#"{"items":[{"assetId":"A_PLAIN","caption":"极简几何建筑","style":"Bauhaus","shadowTags":["极简"]}]}"#,
                )
                .unwrap();
            let mut ids = rep1.touched_asset_ids;
            ids.extend(rep2.touched_asset_ids);
            (ids, rep2.history)
        };
        lib.sync_from_store_delta(&touched, false, Some(hist));

        let plain_idx_after = lib.id_to_idx["A_PLAIN"];
        assert!((lib.quality_meta_for(plain_idx_after).unwrap().aesthetic_score.unwrap() - 0.97).abs() < 1e-4);
        assert_eq!(lib.ai_enrichment_for(plain_idx_after).unwrap().style, "Bauhaus");
        assert_eq!(run_q(&lib, "aesthetic>=0.95"), vec!["A_PLAIN"]);
        assert_eq!(run_q(&lib, "style:bauhaus"), vec!["A_PLAIN"]);
        assert_eq!(run_q(&lib, "极简"), vec!["A_PLAIN"]);

        let _ = fs::remove_dir_all(&dir);
    }
}
