//! Pure-`std` local HTTP / loopback security guards shared across `trove-ingest`,
//! `trove-server`, and `trove-mcp` (zero third-party dependencies).
//!
//! Provides constant-time token comparison, fail-closed `Host` whitelist validation,
//! `Origin` / `Sec-Fetch-Site` DNS-rebinding & CSRF protection, and URL percent decoding.

/// Constant-time byte slice equality check for bearer / API / review tokens.
#[inline]
pub fn ct_eq(a: &[u8], b: &[u8]) -> bool {
    if a.len() != b.len() {
        return false;
    }
    let mut diff = 0u8;
    for (&x, &y) in a.iter().zip(b.iter()) {
        diff |= x ^ y;
    }
    diff == 0
}

/// Parse an HTTP `Host` / authority string (`host`, `host:port`, `[::1]`, `[::1]:8775`)
/// into `(lowercase_host, Option<port>)`. Returns `None` on malformed bracket/port syntax.
pub fn parse_host_port(raw: &str) -> Option<(String, Option<u16>)> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let lower = trimmed.to_ascii_lowercase();
    if lower.starts_with('[') {
        let end = lower.find(']')?;
        let host = &lower[..=end];
        let rest = &lower[end + 1..];
        let port = if rest.is_empty() {
            None
        } else {
            Some(rest.strip_prefix(':')?.parse::<u16>().ok()?)
        };
        Some((host.to_string(), port))
    } else if let Some((left, right)) = lower.rsplit_once(':') {
        if left.is_empty() {
            return None;
        }
        // Handle bare unbracketed IPv6 literal like `::1` vs `host:port`.
        if left.contains(':') {
            return Some((lower, None));
        }
        let port = right.parse::<u16>().ok()?;
        Some((left.to_string(), Some(port)))
    } else {
        Some((lower, None))
    }
}

/// Returns `true` if `host_lower` is a canonical loopback host name/IP literal.
#[inline]
pub fn is_loopback_host_name(host_lower: &str) -> bool {
    matches!(host_lower, "127.0.0.1" | "localhost" | "::1" | "[::1]")
}

/// Fail-closed `Host` header validator.
/// - Always rejects missing / empty / malformed `Host`.
/// - Allows loopback hosts (`127.0.0.1`, `localhost`, `::1`, `[::1]`).
/// - When `bound_port` is `Some(p)`, any explicit port in `Host` MUST equal `p`.
/// - When `extra_allowed_host` is `Some(h)` (e.g. `trove-server --review-token` LAN bind),
///   also accepts exact host matches (excluding wildcard `0.0.0.0` / `::` / `[::]`).
pub fn loopback_host_allowed(
    host: Option<&str>,
    bound_port: Option<u16>,
    extra_allowed_host: Option<&str>,
) -> bool {
    let Some((h, opt_port)) = host.and_then(parse_host_port) else {
        return false;
    };
    if let (Some(want), Some(actual)) = (bound_port, opt_port) {
        if actual != want {
            return false;
        }
    }
    if is_loopback_host_name(&h) {
        return true;
    }
    if let Some((extra, _)) = extra_allowed_host.and_then(parse_host_port) {
        if !matches!(extra.as_str(), "0.0.0.0" | "::" | "[::]") && h == extra {
            return true;
        }
    }
    false
}

/// Policy knobs for [`origin_sec_fetch_allowed`] preserving exact per-service rules across
/// `trove-ingest` (MV3 browser extension), `trove-server` (strict/relaxed), and `trove-mcp`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct OriginPolicy {
    /// Allow `chrome-extension://`, `moz-extension://`, `safari-web-extension://` origins.
    pub allow_extensions: bool,
    /// When `true` and `Origin` is a browser extension, short-circuit immediately before
    /// `Sec-Fetch-Site` check (required by Chrome/Edge MV3 service-worker fetches).
    pub extension_skips_sec_fetch_site: bool,
    /// Require `http://` or `https://` scheme on non-extension origins.
    pub require_http_scheme: bool,
    /// Reject `Sec-Fetch-Site: cross-site`.
    pub reject_cross_site: bool,
}

impl OriginPolicy {
    /// Embedded loopback collector (`trove-ingest`): allows MV3 extensions, requires http(s)
    /// for web origins, rejects `Sec-Fetch-Site: cross-site`.
    pub const LOOPBACK_WITH_EXTENSIONS: Self = Self {
        allow_extensions: true,
        extension_skips_sec_fetch_site: true,
        require_http_scheme: true,
        reject_cross_site: true,
    };

    /// `trove-server` write/strict mode: allows extensions, requires http(s) for web origins,
    /// checks `Sec-Fetch-Site: cross-site`.
    pub const SERVER_STRICT: Self = Self {
        allow_extensions: true,
        extension_skips_sec_fetch_site: false,
        require_http_scheme: true,
        reject_cross_site: true,
    };

    /// `trove-server` read/relaxed mode: validates loopback `Origin` if present, does not block `Sec-Fetch-Site`.
    pub const SERVER_RELAXED: Self = Self {
        allow_extensions: true,
        extension_skips_sec_fetch_site: false,
        require_http_scheme: false,
        reject_cross_site: false,
    };

    /// `trove-mcp --http`: strict loopback http(s) origin only (no browser extensions), rejects `cross-site`.
    pub const MCP_STRICT: Self = Self {
        allow_extensions: false,
        extension_skips_sec_fetch_site: false,
        require_http_scheme: true,
        reject_cross_site: true,
    };
}

/// Validate `Origin` and `Sec-Fetch-Site` headers against loopback + bound port under `policy`.
pub fn origin_sec_fetch_allowed(
    origin: Option<&str>,
    sec_fetch_site: Option<&str>,
    bound_port: u16,
    policy: OriginPolicy,
) -> bool {
    if let Some(raw) = origin.map(str::trim).filter(|s| !s.is_empty()) {
        let lower = raw.to_ascii_lowercase();
        let is_ext = lower.starts_with("chrome-extension://")
            || lower.starts_with("moz-extension://")
            || lower.starts_with("safari-web-extension://");
        if is_ext {
            if !policy.allow_extensions {
                return false;
            }
            if policy.extension_skips_sec_fetch_site {
                return true;
            }
        } else {
            let Some((scheme, rest)) = lower.split_once("://") else {
                return false;
            };
            if policy.require_http_scheme && scheme != "http" && scheme != "https" {
                return false;
            }
            let hostport = rest.split('/').next().unwrap_or("");
            let Some((host, opt_port)) = parse_host_port(hostport) else {
                return false;
            };
            if !is_loopback_host_name(&host) {
                return false;
            }
            let effective_port = match opt_port {
                Some(p) => p,
                None if scheme == "http" => 80,
                None if scheme == "https" => 443,
                None => return false,
            };
            if effective_port != bound_port {
                return false;
            }
        }
    }
    if policy.reject_cross_site
        && sec_fetch_site
            .map(str::trim)
            .is_some_and(|s| s.eq_ignore_ascii_case("cross-site"))
    {
        return false;
    }
    true
}

/// Decode URL percent-encoded strings (`+` -> space, `%XX` -> byte, lossy UTF-8).
pub fn percent_decode(s: &str) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'+' {
            out.push(b' ');
            i += 1;
        } else if bytes[i] == b'%' && i + 2 < bytes.len() {
            if let (Some(hi), Some(lo)) = (
                (bytes[i + 1] as char).to_digit(16),
                (bytes[i + 2] as char).to_digit(16),
            ) {
                out.push(((hi << 4) | lo) as u8);
                i += 3;
                continue;
            }
            out.push(b'%');
            i += 1;
        } else {
            out.push(bytes[i]);
            i += 1;
        }
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn net_guard_loopback_origin_ct_eq_and_percent_decode() {
        assert!(ct_eq(b"secret", b"secret"));
        assert!(!ct_eq(b"secret", b"secreT"));
        assert!(!ct_eq(b"secret", b"short"));

        assert!(!loopback_host_allowed(None, None, None));
        assert!(!loopback_host_allowed(Some(""), Some(8775), None));
        assert!(!loopback_host_allowed(Some("evil.com:8775"), Some(8775), None));
        assert!(!loopback_host_allowed(Some("127.0.0.1:9999"), Some(8775), None));
        assert!(loopback_host_allowed(Some("127.0.0.1:8775"), Some(8775), None));
        assert!(loopback_host_allowed(Some("localhost"), Some(8775), None));
        assert!(loopback_host_allowed(Some("[::1]:8775"), Some(8775), None));
        assert!(loopback_host_allowed(Some("192.168.1.5:8080"), None, Some("192.168.1.5")));
        assert!(!loopback_host_allowed(Some("192.168.1.5:8080"), None, Some("0.0.0.0")));

        // Extension origins allowed in loopback collector, blocked in MCP_STRICT
        assert!(origin_sec_fetch_allowed(
            Some("chrome-extension://abcdef"),
            Some("cross-site"),
            8775,
            OriginPolicy::LOOPBACK_WITH_EXTENSIONS,
        ));
        assert!(!origin_sec_fetch_allowed(
            Some("chrome-extension://abcdef"),
            None,
            8775,
            OriginPolicy::MCP_STRICT,
        ));
        assert!(!origin_sec_fetch_allowed(
            Some("https://evil.com"),
            None,
            8775,
            OriginPolicy::SERVER_STRICT,
        ));
        assert!(!origin_sec_fetch_allowed(
            None,
            Some("cross-site"),
            8775,
            OriginPolicy::MCP_STRICT,
        ));
        assert!(origin_sec_fetch_allowed(
            Some("http://127.0.0.1:8775"),
            Some("same-origin"),
            8775,
            OriginPolicy::MCP_STRICT,
        ));
        assert!(origin_sec_fetch_allowed(
            None,
            Some("cross-site"),
            8775,
            OriginPolicy::SERVER_RELAXED,
        ));

        assert_eq!(percent_decode("hello+world%21%20%E4%B8%AD%E6%96%87"), "hello world! 中文");
        assert_eq!(percent_decode("bad%ZZpct"), "bad%ZZpct");

        // Portless loopback Origin must only match default port (80 for http, 443 for https)
        assert!(!origin_sec_fetch_allowed(
            Some("http://localhost"),
            None,
            8775,
            OriginPolicy::SERVER_STRICT,
        ));
        assert!(!origin_sec_fetch_allowed(
            Some("https://127.0.0.1"),
            None,
            8775,
            OriginPolicy::MCP_STRICT,
        ));
        assert!(origin_sec_fetch_allowed(
            Some("http://localhost"),
            None,
            80,
            OriginPolicy::SERVER_STRICT,
        ));
        assert!(origin_sec_fetch_allowed(
            Some("https://127.0.0.1"),
            None,
            443,
            OriginPolicy::MCP_STRICT,
        ));

        // Non-HTTP schemes must be rejected on SERVER_STRICT and MCP_STRICT
        assert!(!origin_sec_fetch_allowed(
            Some("foo://127.0.0.1:8775"),
            None,
            8775,
            OriginPolicy::SERVER_STRICT,
        ));
        assert!(!origin_sec_fetch_allowed(
            Some("foo://127.0.0.1:8775"),
            None,
            8775,
            OriginPolicy::MCP_STRICT,
        ));
    }
}
