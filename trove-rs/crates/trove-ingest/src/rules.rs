//! Site-specific original-image URL enlargement rules (1:1 parity with `src/eagle_collect.py`),
//! plus mtime-cached hot-reloading of `<STATE_DIR>/collect-rules.json` with Python `\1`..`\9`
//! to Rust `${1}`..`${9}` replacement translation.

use regex::Regex;
use serde_json::Value;
use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Arc, LazyLock, Mutex};
use trove_core::cache::stat_mtime_ns;

static PIN_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://[^/]*pinimg\.com/").unwrap());
static PIN_DIM_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)/(\d+)x/").unwrap());
static XHS_HOST_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"(?i)^https?://[^/]*xhscdn\.com/").unwrap());
static XHS_PATH_RE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i)://[^/]+(\.xhscdn\.com/+)\d+/+[0-9a-f]{10,}/([^/.?#!]+)(?:[?#!].*)?").unwrap()
});
static SAFE_BAD_RE: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r#"[\\/:*?"<>|\x00-\x1f]"#).unwrap());
static SAFE_WS_RE: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"\s+").unwrap());

#[derive(Debug, Clone)]
enum RuleAction {
    Pinterest,
    Xiaohongshu,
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
}
