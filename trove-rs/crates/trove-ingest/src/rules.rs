//! Site-specific original-image URL enlargement rules (14-site SSoT aligned 1:1 with
//! `extension/sites/*.js`), plus mtime-cached hot-reloading of `<STATE_DIR>/collect-rules.json`
//! with Python `\1`..`\9` to Rust `${1}`..`${9}` replacement translation.

use regex::Regex;
use serde_json::Value;
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};
use trove_core::cache::stat_mtime_ns;

// --- 14-site host & URL rewrite regexes (parity with `extension/sites/*.js`) ---
static PIN_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://[^/]*pinimg\.com/").unwrap());
static PIN_DIM_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)/(\d+)x/").unwrap());

static XHS_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://[^/]*xhscdn\.com/").unwrap());
static XHS_PATH_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)://[^/]+(\.xhscdn\.com/+)\d+/+[0-9a-f]{10,}/([^/.?#!]+)(?:[?#!].*)?").unwrap()
});

static ARTSTATION_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://[^/]*artstation\.com/p/assets/").unwrap());
static ARTSTATION_4K_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)/4k/").unwrap());
static ARTSTATION_SIZE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)/(micro_square|smaller_square|small_square|small|medium)/").unwrap()
});

static BEHANCE_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://[^/]*behance\.net/").unwrap());
static BEHANCE_ALREADY_FULL_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)/project_modules/(source|max_3840|fs)/").unwrap());
static BEHANCE_SIZE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)/project_modules/(disp|max_1200|max_1200_webp|1400|1400_opt_1|hd|2800_opt_1)/")
        .unwrap()
});

static BILIBILI_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://[^/]*hdslb\.com/").unwrap());
static BILIBILI_FACE_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)/bfs/face/").unwrap());
static BILIBILI_HTTP_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)^http://").unwrap());
static BILIBILI_AT_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"@[^/?#]+([?#].*)?$").unwrap());

static CIVITAI_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://image\.civitai\.(com|green)/").unwrap());
static CIVITAI_FALLBACK_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)/(anim=[^/]+|width=\d+[^/]*)/").unwrap());

static DRIBBBLE_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://cdn\.dribbble\.com/").unwrap());
static DRIBBBLE_SHOT_PATH_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)/(userupload|users/\d+/screenshots)/").unwrap());

static HUABAN_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://[^/]*(huaban\.com|huabanimg\.com)/").unwrap());
static HUABAN_SUFFIX_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)_(fw|sq)\d+(?:webp|jpg|png)?$").unwrap());
static HUABAN_PATH_SIZE_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)/(fw|sq)/\d+.*$").unwrap());

static INSTAGRAM_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://[^/]*(cdninstagram\.com|fbcdn\.net)/").unwrap());

static MIDJOURNEY_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://cdn\.midjourney\.com/").unwrap());
static MIDJOURNEY_THUMB_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)/(\d+_\d+)_\d+_N\.(webp|jpe?g|png)$").unwrap());

static PIXIV_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://[^/]*pximg\.net/").unwrap());
static PIXIV_C_PREFIX_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)/c/[^/]+/(img-master|custom-thumb)/").unwrap());
static PIXIV_SQUARE_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)_(square|custom)1200(\.[a-z0-9]+)$").unwrap());

static TWITTER_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://pbs\.twimg\.com/media/").unwrap());
static TWITTER_COLON_SIZE_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i):(thumb|small|medium|large|\d+x\d+)$").unwrap());

static UNSPLASH_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://images\.unsplash\.com/photo-").unwrap());

static WEIBO_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://[^/]*sinaimg\.cn/").unwrap());
static WEIBO_AVATAR_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)tvax\d\.sinaimg\.cn/crop").unwrap());
static WEIBO_SIZE_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)/(orj\d+|mw690|mw1024|bmiddle|thumbnail|thumb\d+|wap\d+|small|square)/")
        .unwrap()
});

static SAFE_BAD_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"[\\/:*?"<>|\x00-\x1f]"#).unwrap());
static SAFE_WS_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\s+").unwrap());

/// Split an HTTP(S) URL into `(origin_and_path, optional_query, optional_fragment)`.
fn split_url_parts(url: &str) -> (&str, Option<&str>, Option<&str>) {
    let (without_frag, frag) = match url.split_once('#') {
        Some((head, f)) => (head, Some(f)),
        None => (url, None),
    };
    let (base, query) = match without_frag.split_once('?') {
        Some((b, q)) => (b, Some(q)),
        None => (without_frag, None),
    };
    (base, query, frag)
}

/// Split `scheme://authority/path...` into `(origin, pathname)` where `pathname` starts with `/`.
fn split_origin_path(base: &str) -> Option<(&str, &str)> {
    let scheme_end = base.find("://")?;
    let rest = &base[scheme_end + 3..];
    let slash_rel = rest.find('/')?;
    let split_at = scheme_end + 3 + slash_rel;
    Some((&base[..split_at], &base[split_at..]))
}

/// Rebuild a query string after removing `remove_keys` (case-insensitive) and optionally
/// setting/replacing `(set_key, set_val)` while preserving order of remaining parameters.
fn rewrite_query(
    query: Option<&str>,
    remove_keys: &[&str],
    set_pair: Option<(&str, &str)>,
) -> String {
    let mut kept: Vec<String> = Vec::new();
    let mut replaced_set = false;
    if let Some(q) = query {
        for part in q.split('&') {
            if part.is_empty() {
                continue;
            }
            let key = part.split_once('=').map_or(part, |(k, _)| k);
            if let Some((sk, sv)) = set_pair {
                if key.eq_ignore_ascii_case(sk) {
                    if !replaced_set {
                        kept.push(format!("{sk}={sv}"));
                        replaced_set = true;
                    }
                    continue;
                }
            }
            if remove_keys.iter().any(|rk| key.eq_ignore_ascii_case(rk)) {
                continue;
            }
            kept.push(part.to_string());
        }
    }
    if let Some((sk, sv)) = set_pair {
        if !replaced_set {
            kept.push(format!("{sk}={sv}"));
        }
    }
    kept.join("&")
}

fn query_has_key(query: Option<&str>, key_name: &str) -> bool {
    let Some(q) = query else {
        return false;
    };
    q.split('&').any(|part| {
        if part.is_empty() {
            return false;
        }
        let k = part.split_once('=').map_or(part, |(k, _)| k);
        k.eq_ignore_ascii_case(key_name)
    })
}

fn assemble_url(base: &str, query: &str, frag: Option<&str>) -> String {
    let mut out = String::with_capacity(
        base.len() + query.len() + frag.map_or(0, |f| f.len() + 1) + 1,
    );
    out.push_str(base);
    if !query.is_empty() {
        out.push('?');
        out.push_str(query);
    }
    if let Some(f) = frag {
        out.push('#');
        out.push_str(f);
    }
    out
}

#[derive(Debug, Clone)]
enum RuleAction {
    Pinterest,
    Xiaohongshu,
    ArtStation,
    Behance,
    Bilibili,
    Civitai,
    Dribbble,
    Huaban,
    Instagram,
    Midjourney,
    Pixiv,
    Twitter,
    Unsplash,
    Weibo,
    Custom {
        sub: Option<(Regex, String)>,
        strip: Option<String>,
    },
}

#[derive(Debug, Clone)]
pub struct SiteRule {
    pub name: String,
    match_re: Regex,
    action: RuleAction,
    pub referer: Option<String>,
    pub user: bool,
}

impl SiteRule {
    pub fn matches(&self, url: &str) -> bool {
        self.match_re.is_match(url)
    }

    pub fn enlarge(&self, url: &str) -> String {
        match &self.action {
            RuleAction::Pinterest => {
                if url.contains("75x75_RS") {
                    url.to_string()
                } else {
                    PIN_DIM_RE.replace(url, "/originals/").into_owned()
                }
            }
            RuleAction::Xiaohongshu => {
                let replaced = XHS_PATH_RE.replace_all(url, "://sns-img-al${1}${2}");
                replaced.split('!').next().unwrap_or(&replaced).to_string()
            }
            RuleAction::ArtStation => {
                if ARTSTATION_4K_RE.is_match(url) {
                    url.to_string()
                } else {
                    ARTSTATION_SIZE_RE.replace(url, "/large/").into_owned()
                }
            }
            RuleAction::Behance => {
                if BEHANCE_ALREADY_FULL_RE.is_match(url) {
                    url.to_string()
                } else {
                    BEHANCE_SIZE_RE
                        .replace(url, "/project_modules/fs/")
                        .into_owned()
                }
            }
            RuleAction::Bilibili => {
                if BILIBILI_FACE_RE.is_match(url) {
                    return url.to_string();
                }
                let https = BILIBILI_HTTP_RE.replace(url, "https://");
                BILIBILI_AT_RE.replace(&https, "").into_owned()
            }
            RuleAction::Civitai => {
                let (base, query, frag) = split_url_parts(url);
                if let Some((origin, path)) = split_origin_path(base) {
                    let mut segs: Vec<&str> = path.split('/').collect();
                    if segs.len() >= 5 && segs[3].contains('=') {
                        segs[3] = "original=true";
                        let new_base = format!("{origin}{}", segs.join("/"));
                        return assemble_url(&new_base, query.unwrap_or(""), frag);
                    }
                }
                CIVITAI_FALLBACK_RE
                    .replace(url, "/original=true/")
                    .into_owned()
            }
            RuleAction::Dribbble => {
                let (base, query, frag) = split_url_parts(url);
                if let Some((_, path)) = split_origin_path(base) {
                    if DRIBBBLE_SHOT_PATH_RE.is_match(path) {
                        let new_q =
                            rewrite_query(query, &["resize", "compress", "vertical", "format"], None);
                        return assemble_url(base, &new_q, frag);
                    }
                }
                url.to_string()
            }
            RuleAction::Huaban => {
                let (base, _query, frag) = split_url_parts(url);
                if let Some((origin, path)) = split_origin_path(base) {
                    let p1 = HUABAN_SUFFIX_RE.replace(path, "");
                    let p2 = HUABAN_PATH_SIZE_RE.replace(&p1, "");
                    let new_base = format!("{origin}{p2}");
                    return assemble_url(&new_base, "", frag);
                }
                url.to_string()
            }
            RuleAction::Instagram => {
                // Instagram CDN URLs carry signed `oh=`/`oe=` query tokens; keep verbatim with Referer.
                url.to_string()
            }
            RuleAction::Midjourney => {
                let (base, _query, frag) = split_url_parts(url);
                if let Some((origin, path)) = split_origin_path(base) {
                    let new_path = MIDJOURNEY_THUMB_RE.replace(path, "/${1}.png");
                    let new_base = format!("{origin}{new_path}");
                    return assemble_url(&new_base, "", frag);
                }
                url.to_string()
            }
            RuleAction::Pixiv => {
                let (base, query, frag) = split_url_parts(url);
                let step1 = PIXIV_C_PREFIX_RE.replace(base, "/img-master/");
                let step2 = PIXIV_SQUARE_RE.replace(&step1, "_master1200${2}");
                assemble_url(&step2, query.unwrap_or(""), frag)
            }
            RuleAction::Twitter => {
                let (base, query, frag) = split_url_parts(url);
                if query_has_key(query, "name") || query_has_key(query, "format") {
                    let new_q = rewrite_query(query, &[], Some(("name", "orig")));
                    return assemble_url(base, &new_q, frag);
                }
                if TWITTER_COLON_SIZE_RE.is_match(base) {
                    let new_base = TWITTER_COLON_SIZE_RE.replace(base, ":orig");
                    return assemble_url(&new_base, query.unwrap_or(""), frag);
                }
                let new_q = rewrite_query(query, &[], Some(("name", "orig")));
                assemble_url(base, &new_q, frag)
            }
            RuleAction::Unsplash => {
                let (base, query, frag) = split_url_parts(url);
                let new_q = rewrite_query(
                    query,
                    &["w", "h", "fit", "crop", "dpr", "fm", "auto", "q"],
                    Some(("q", "100")),
                );
                assemble_url(base, &new_q, frag)
            }
            RuleAction::Weibo => {
                if WEIBO_AVATAR_RE.is_match(url) {
                    url.to_string()
                } else {
                    WEIBO_SIZE_RE.replace(url, "/large/").into_owned()
                }
            }
            RuleAction::Custom { sub, strip } => {
                let mut s = if let Some((rx, rep)) = sub {
                    rx.replace_all(url, rep.as_str()).into_owned()
                } else {
                    url.to_string()
                };
                if let Some(delim) = strip.as_deref().filter(|d| !d.is_empty()) {
                    if let Some((head, _)) = s.split_once(delim) {
                        s = head.to_string();
                    }
                }
                s
            }
        }
    }
}

static BUILTIN_RULES: LazyLock<Vec<SiteRule>> = LazyLock::new(|| {
    vec![
        SiteRule {
            name: "pinterest".into(),
            match_re: PIN_HOST_RE.clone(),
            action: RuleAction::Pinterest,
            referer: None,
            user: false,
        },
        SiteRule {
            name: "xiaohongshu".into(),
            match_re: XHS_HOST_RE.clone(),
            action: RuleAction::Xiaohongshu,
            referer: Some("https://www.xiaohongshu.com/".into()),
            user: false,
        },
        SiteRule {
            name: "artstation".into(),
            match_re: ARTSTATION_HOST_RE.clone(),
            action: RuleAction::ArtStation,
            referer: None,
            user: false,
        },
        SiteRule {
            name: "behance".into(),
            match_re: BEHANCE_HOST_RE.clone(),
            action: RuleAction::Behance,
            referer: None,
            user: false,
        },
        SiteRule {
            name: "bilibili".into(),
            match_re: BILIBILI_HOST_RE.clone(),
            action: RuleAction::Bilibili,
            referer: Some("https://www.bilibili.com/".into()),
            user: false,
        },
        SiteRule {
            name: "civitai".into(),
            match_re: CIVITAI_HOST_RE.clone(),
            action: RuleAction::Civitai,
            referer: None,
            user: false,
        },
        SiteRule {
            name: "dribbble".into(),
            match_re: DRIBBBLE_HOST_RE.clone(),
            action: RuleAction::Dribbble,
            referer: None,
            user: false,
        },
        SiteRule {
            name: "huaban".into(),
            match_re: HUABAN_HOST_RE.clone(),
            action: RuleAction::Huaban,
            referer: Some("https://huaban.com/".into()),
            user: false,
        },
        SiteRule {
            name: "instagram".into(),
            match_re: INSTAGRAM_HOST_RE.clone(),
            action: RuleAction::Instagram,
            referer: Some("https://www.instagram.com/".into()),
            user: false,
        },
        SiteRule {
            name: "midjourney".into(),
            match_re: MIDJOURNEY_HOST_RE.clone(),
            action: RuleAction::Midjourney,
            referer: Some("https://www.midjourney.com/".into()),
            user: false,
        },
        SiteRule {
            name: "pixiv".into(),
            match_re: PIXIV_HOST_RE.clone(),
            action: RuleAction::Pixiv,
            referer: Some("https://www.pixiv.net/".into()),
            user: false,
        },
        SiteRule {
            name: "twitter".into(),
            match_re: TWITTER_HOST_RE.clone(),
            action: RuleAction::Twitter,
            referer: None,
            user: false,
        },
        SiteRule {
            name: "unsplash".into(),
            match_re: UNSPLASH_HOST_RE.clone(),
            action: RuleAction::Unsplash,
            referer: None,
            user: false,
        },
        SiteRule {
            name: "weibo".into(),
            match_re: WEIBO_HOST_RE.clone(),
            action: RuleAction::Weibo,
            referer: Some("https://weibo.com/".into()),
            user: false,
        },
    ]
});

#[derive(Clone)]
struct CachedRules {
    mtime_ns: i128,
    size: u64,
    rules: Arc<Vec<SiteRule>>,
}

static USER_RULES_CACHE: LazyLock<Mutex<HashMap<PathBuf, CachedRules>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Translate Python `re.sub` backreferences (`\1`..`\9`, `\\`) into Rust `regex::Regex::replace_all`
/// syntax (`${1}`..`${9}`), while preserving existing Rust `$1`/`${1}` syntax and escaping bare `$`.
pub fn translate_py_replacement(rep: &str) -> String {
    let mut out = String::with_capacity(rep.len() + 8);
    let chars: Vec<char> = rep.chars().collect();
    let mut i = 0;
    while i < chars.len() {
        match chars[i] {
            '\\' if i + 1 < chars.len() => {
                let nxt = chars[i + 1];
                if ('1'..='9').contains(&nxt) {
                    out.push_str("${");
                    out.push(nxt);
                    out.push('}');
                    i += 2;
                } else if nxt == '\\' {
                    out.push('\\');
                    i += 2;
                } else {
                    out.push('\\');
                    i += 1;
                }
            }
            '$' => {
                let is_rust_ref = if i + 1 < chars.len() {
                    let nxt = chars[i + 1];
                    nxt == '{' || nxt.is_ascii_digit() || nxt == '$'
                } else {
                    false
                };
                if is_rust_ref {
                    out.push('$');
                    if i + 1 < chars.len() && chars[i + 1] == '$' {
                        out.push('$');
                        i += 2;
                        continue;
                    }
                } else {
                    out.push_str("$$");
                }
                i += 1;
            }
            c => {
                out.push(c);
                i += 1;
            }
        }
    }
    out
}

fn parse_user_rules_bytes(raw: &[u8]) -> Vec<SiteRule> {
    let Ok(val) = serde_json::from_slice::<Value>(raw) else {
        return Vec::new();
    };
    let arr_opt = match &val {
        Value::Object(obj) => obj.get("rules").and_then(|v| v.as_array()),
        Value::Array(arr) => Some(arr),
        _ => None,
    };
    let Some(arr) = arr_opt else {
        return Vec::new();
    };
    let mut out = Vec::new();
    for (i, r) in arr.iter().enumerate() {
        let Some(obj) = r.as_object() else {
            continue;
        };
        let Some(pat) = obj.get("match").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) else {
            continue;
        };
        let Ok(match_re) = Regex::new(&format!("(?i){pat}")) else {
            continue;
        };
        let sub = obj
            .get("sub")
            .and_then(|v| v.as_array())
            .and_then(|pair| {
                if pair.len() != 2 {
                    return None;
                }
                let p = pair[0].as_str()?;
                let rep = pair[1].as_str()?;
                let rx = Regex::new(p).ok()?;
                Some((rx, translate_py_replacement(rep)))
            });
        let strip = obj
            .get("strip")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let referer = obj
            .get("referer")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        let name = obj
            .get("name")
            .and_then(|v| v.as_str())
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("user-{}", i + 1));

        out.push(SiteRule {
            name,
            match_re,
            action: RuleAction::Custom { sub, strip },
            referer,
            user: true,
        });
    }
    out
}

/// Load user rules from `path` with `(mtime_ns, size)` caching. Missing or malformed files
/// silently return an empty list.
pub fn load_user_rules(path: &Path) -> Arc<Vec<SiteRule>> {
    let Ok(md) = fs::metadata(path) else {
        if let Ok(mut cache) = USER_RULES_CACHE.lock() {
            cache.remove(path);
        }
        return Arc::new(Vec::new());
    };
    if !md.is_file() {
        return Arc::new(Vec::new());
    }
    let mtime_ns = stat_mtime_ns(&md);
    let size = md.len();
    if let Ok(cache) = USER_RULES_CACHE.lock() {
        if let Some(hit) = cache.get(path) {
            if hit.mtime_ns == mtime_ns && hit.size == size {
                return hit.rules.clone();
            }
        }
    }
    let parsed = fs::read(path)
        .map(|b| parse_user_rules_bytes(&b))
        .unwrap_or_default();
    let arc = Arc::new(parsed);
    if let Ok(mut cache) = USER_RULES_CACHE.lock() {
        if cache.len() > 64 {
            cache.clear();
        }
        cache.insert(
            path.to_path_buf(),
            CachedRules {
                mtime_ns,
                size,
                rules: arc.clone(),
            },
        );
    }
    arc
}

/// Return effective rules: user rules first (allowing overrides), followed by built-in rules.
pub fn effective_rules(rules_file: Option<&Path>) -> Vec<SiteRule> {
    let mut out = Vec::new();
    if let Some(p) = rules_file {
        let user = load_user_rules(p);
        out.extend(user.iter().cloned());
    }
    out.extend(BUILTIN_RULES.iter().cloned());
    out
}

pub fn rule_for<'a>(url: &str, rules: &'a [SiteRule]) -> Option<&'a SiteRule> {
    rules.iter().find(|r| r.matches(url))
}

pub fn enlarge_url(url: &str, rules: &[SiteRule]) -> String {
    match rule_for(url, rules) {
        Some(r) => r.enlarge(url),
        None => url.to_string(),
    }
}

/// Sanitize a display title into a safe cross-platform filename stem (max 120 chars).
pub fn safe_name(name: &str, fallback: &str) -> String {
    let cleaned = SAFE_BAD_RE.replace_all(name, "_");
    let collapsed = SAFE_WS_RE.replace_all(cleaned.trim(), " ");
    let trimmed = collapsed.trim_matches(|c| c == ' ' || c == '.');
    if trimmed.is_empty() {
        return fallback.to_string();
    }
    let truncated: String = trimmed.chars().take(120).collect();
    let final_s = truncated.trim_matches(|c| c == ' ' || c == '.');
    if final_s.is_empty() {
        fallback.to_string()
    } else {
        final_s.to_string()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pinterest_and_xiaohongshu_enlarge_rules() {
        let rules = effective_rules(None);

        let pin = "https://i.pinimg.com/736x/aa/bb/cc/sample.jpg";
        let r_pin = rule_for(pin, &rules).expect("pinterest rule");
        assert_eq!(r_pin.name, "pinterest");
        assert!(r_pin.referer.is_none());
        assert_eq!(r_pin.enlarge(pin), "https://i.pinimg.com/originals/aa/bb/cc/sample.jpg");

        let pin_avatar = "https://i.pinimg.com/75x75_RS/aa/bb/avatar.jpg";
        assert_eq!(enlarge_url(pin_avatar, &rules), pin_avatar);

        // Hash safety: `<digits>x` inside filename hash must NEVER be rewritten!
        let pin_hash = "https://i.pinimg.com/736x/aa/bb/cc/123x456_hash99x.jpg";
        assert_eq!(
            enlarge_url(pin_hash, &rules),
            "https://i.pinimg.com/originals/aa/bb/cc/123x456_hash99x.jpg"
        );
        let pin_orig_hash = "https://i.pinimg.com/originals/aa/bb/cc/480x999.jpg";
        assert_eq!(enlarge_url(pin_orig_hash, &rules), pin_orig_hash);

        let xhs = "https://sns-webpic-qc.xhscdn.com/20250101/0123456789abcdef/abc_xyz!nd_dft_wlteh_webp_3";
        let r_xhs = rule_for(xhs, &rules).expect("xhs rule");
        assert_eq!(r_xhs.name, "xiaohongshu");
        assert_eq!(r_xhs.referer.as_deref(), Some("https://www.xiaohongshu.com/"));
        assert_eq!(r_xhs.enlarge(xhs), "https://sns-img-al.xhscdn.com/abc_xyz");
    }

    #[test]
    fn translate_python_backreferences_and_hot_reload_rules() {
        assert_eq!(translate_py_replacement(r"://sns-img-al\1\2"), "://sns-img-al${1}${2}");
        assert_eq!(translate_py_replacement(r"\\1"), r"\1");
        assert_eq!(translate_py_replacement("${1}_$2_$x"), "${1}_$2_$$x");

        let p = std::env::temp_dir().join(format!(
            "trove_rules_test_{}.json",
            std::process::id()
        ));
        fs::write(
            &p,
            r#"{"rules":[{"name":"mycdn","match":"^https?://cdn\\.example\\.com/","sub":["/thumb/([0-9]+)/","/orig/\\1/"],"strip":"!","referer":"https://example.com/"}]}"#,
        )
        .unwrap();

        let rules = effective_rules(Some(&p));
        let u = "https://cdn.example.com/thumb/42/pic.jpg!small";
        let r = rule_for(u, &rules).unwrap();
        assert_eq!(r.name, "mycdn");
        assert_eq!(r.referer.as_deref(), Some("https://example.com/"));
        assert_eq!(r.enlarge(u), "https://cdn.example.com/orig/42/pic.jpg");

        let _ = fs::remove_file(&p);
    }

    #[test]
    fn safe_name_sanitizes_control_and_reserved_chars() {
        assert_eq!(safe_name("  foo/bar:baz*  ...", "img"), "foo_bar_baz_");
        assert_eq!(safe_name("   ...  ", "fallback"), "fallback");
    }

    #[test]
    fn v095_all_14_site_rules_parity_with_extension_adapters() {
        let rules = effective_rules(None);
        assert_eq!(rules.len(), 14, "BUILTIN_RULES must cover all 14 extension/sites/*.js adapters");

        // 1. ArtStation
        let as_med = "https://cdna.artstation.com/p/assets/images/images/012/345/medium/hero.jpg?123";
        let r_as = rule_for(as_med, &rules).unwrap();
        assert_eq!(r_as.name, "artstation");
        assert_eq!(
            r_as.enlarge(as_med),
            "https://cdna.artstation.com/p/assets/images/images/012/345/large/hero.jpg?123"
        );
        let as_4k = "https://cdna.artstation.com/p/assets/images/images/012/345/4k/small/hero.jpg";
        assert_eq!(enlarge_url(as_4k, &rules), as_4k);

        // 2. Behance
        let be_disp = "https://mir-s3-cdn-cf.behance.net/project_modules/1400_opt_1/abcdef.png";
        let r_be = rule_for(be_disp, &rules).unwrap();
        assert_eq!(r_be.name, "behance");
        assert_eq!(
            r_be.enlarge(be_disp),
            "https://mir-s3-cdn-cf.behance.net/project_modules/fs/abcdef.png"
        );
        let be_src = "https://mir-s3-cdn-cf.behance.net/project_modules/source/abcdef.png";
        assert_eq!(enlarge_url(be_src, &rules), be_src);

        // 3. Bilibili
        let bili = "http://i0.hdslb.com/bfs/archive/abc123.jpg@672w_378h_1c.webp";
        let r_bili = rule_for(bili, &rules).unwrap();
        assert_eq!(r_bili.name, "bilibili");
        assert_eq!(r_bili.referer.as_deref(), Some("https://www.bilibili.com/"));
        assert_eq!(r_bili.enlarge(bili), "https://i0.hdslb.com/bfs/archive/abc123.jpg");
        let bili_face = "https://i0.hdslb.com/bfs/face/avatar.jpg@96w_96h.webp";
        assert_eq!(enlarge_url(bili_face, &rules), bili_face);

        // 4. Civitai
        let civ = "https://image.civitai.com/xG1nkqKTMzGDvpLrqFT7WA/00112233/width=450/sample.jpeg";
        let r_civ = rule_for(civ, &rules).unwrap();
        assert_eq!(r_civ.name, "civitai");
        assert_eq!(
            r_civ.enlarge(civ),
            "https://image.civitai.com/xG1nkqKTMzGDvpLrqFT7WA/00112233/original=true/sample.jpeg"
        );

        // 5. Dribbble
        let drb = "https://cdn.dribbble.com/userupload/12345/file/original-abc.png?resize=800x600&vertical=center&token=xyz";
        let r_drb = rule_for(drb, &rules).unwrap();
        assert_eq!(r_drb.name, "dribbble");
        assert_eq!(
            r_drb.enlarge(drb),
            "https://cdn.dribbble.com/userupload/12345/file/original-abc.png?token=xyz"
        );

        // 6. Huaban
        let hb = "https://gd-hbimg.huaban.com/abcdef123456_fw658webp?x-oss-process=image";
        let r_hb = rule_for(hb, &rules).unwrap();
        assert_eq!(r_hb.name, "huaban");
        assert_eq!(r_hb.referer.as_deref(), Some("https://huaban.com/"));
        assert_eq!(r_hb.enlarge(hb), "https://gd-hbimg.huaban.com/abcdef123456");

        // 7. Instagram (signed URL kept verbatim + Referer set)
        let ig = "https://scontent.cdninstagram.com/v/t51/photo.jpg?oh=signed_token&oe=12345";
        let r_ig = rule_for(ig, &rules).unwrap();
        assert_eq!(r_ig.name, "instagram");
        assert_eq!(r_ig.referer.as_deref(), Some("https://www.instagram.com/"));
        assert_eq!(r_ig.enlarge(ig), ig);

        // 8. Midjourney
        let mj = "https://cdn.midjourney.com/1111-2222/0_1_640_N.webp?method=shortest";
        let r_mj = rule_for(mj, &rules).unwrap();
        assert_eq!(r_mj.name, "midjourney");
        assert_eq!(r_mj.referer.as_deref(), Some("https://www.midjourney.com/"));
        assert_eq!(r_mj.enlarge(mj), "https://cdn.midjourney.com/1111-2222/0_1.png");

        // 9. Pixiv
        let px = "https://i.pximg.net/c/540x540_70/img-master/img/2025/01/01/12345_p0_square1200.jpg";
        let r_px = rule_for(px, &rules).unwrap();
        assert_eq!(r_px.name, "pixiv");
        assert_eq!(r_px.referer.as_deref(), Some("https://www.pixiv.net/"));
        assert_eq!(
            r_px.enlarge(px),
            "https://i.pximg.net/img-master/img/2025/01/01/12345_p0_master1200.jpg"
        );

        // 10. Twitter / X (both query style and colon style)
        let tw_q = "https://pbs.twimg.com/media/AbcDef?format=jpg&name=medium";
        let r_tw = rule_for(tw_q, &rules).unwrap();
        assert_eq!(r_tw.name, "twitter");
        assert_eq!(
            r_tw.enlarge(tw_q),
            "https://pbs.twimg.com/media/AbcDef?format=jpg&name=orig"
        );
        let tw_colon = "https://pbs.twimg.com/media/AbcDef.jpg:large";
        assert_eq!(enlarge_url(tw_colon, &rules), "https://pbs.twimg.com/media/AbcDef.jpg:orig");
        let tw_bare = "https://pbs.twimg.com/media/AbcDef.jpg";
        assert_eq!(enlarge_url(tw_bare, &rules), "https://pbs.twimg.com/media/AbcDef.jpg?name=orig");

        // 11. Unsplash
        let un = "https://images.unsplash.com/photo-123456?ixid=keepme&w=800&auto=format&fit=crop&q=80";
        let r_un = rule_for(un, &rules).unwrap();
        assert_eq!(r_un.name, "unsplash");
        assert_eq!(
            r_un.enlarge(un),
            "https://images.unsplash.com/photo-123456?ixid=keepme&q=100"
        );

        // 12. Weibo
        let wb = "https://wx3.sinaimg.cn/mw690/abc123.jpg";
        let r_wb = rule_for(wb, &rules).unwrap();
        assert_eq!(r_wb.name, "weibo");
        assert_eq!(r_wb.referer.as_deref(), Some("https://weibo.com/"));
        assert_eq!(r_wb.enlarge(wb), "https://wx3.sinaimg.cn/large/abc123.jpg");
        let wb_av = "https://tvax1.sinaimg.cn/crop.0.0.100.100/avatar.jpg";
        assert_eq!(enlarge_url(wb_av, &rules), wb_av);

        // 13 & 14: Pinterest & Xiaohongshu covered in `pinterest_and_xiaohongshu_enlarge_rules`
        assert!(rule_for("https://i.pinimg.com/236x/a/b/c.jpg", &rules).is_some());
        assert!(rule_for("https://sns-webpic-qc.xhscdn.com/1/0123456789abcdef/x", &rules).is_some());
    }
}
