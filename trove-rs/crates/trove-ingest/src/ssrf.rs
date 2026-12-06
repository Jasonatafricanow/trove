//! SSRF-safe outbound HTTP fetcher built on `ureq 3.x + native-tls`:
//! - Strict public IP validation (blocks loopback, RFC1918, CGNAT, link-local, ULA, multicast,
//!   reserved, IPv4-mapped/compatible IPv6, NAT64)
//! - Custom `CheckedPublicResolver` for IP pinning while preserving original hostname TLS SNI
//! - Manual redirect loop (max 5 hops) re-checking every hop
//! - Environment & macOS system proxy compatibility (bypassed for loopback/local test targets)
//! - `TROVE_ALLOW_PRIVATE_FETCH=1` test override

use std::fmt;
use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, ToSocketAddrs};
use std::sync::{LazyLock, Mutex};
use std::time::{Duration, Instant};
use ureq::config::Config;
use ureq::http::Uri;
use ureq::tls::{RootCerts, TlsConfig, TlsProvider};
use ureq::unversioned::resolver::{DefaultResolver, ResolvedSocketAddrs, Resolver};
use ureq::unversioned::transport::{DefaultConnector, NextTimeout};
use ureq::{Agent, Body, Error as UreqError, Proxy};

pub const USER_AGENT: &str = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 \
    (KHTML, like Gecko) Chrome/141.0.0.0 Safari/537.36";
pub const MAX_REDIRECTS: usize = 5;
pub const DEFAULT_TIMEOUT_SECS: u64 = 30;

#[derive(Debug)]
pub enum FetchError {
    Blocked(String),
    InvalidUrl(String),
    HttpStatus { status: u16, url: String },
    TooManyRedirects,
    Transport(String),
}

impl fmt::Display for FetchError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FetchError::Blocked(m) => write!(f, "SSRF 拦截：{m}"),
            FetchError::InvalidUrl(m) => write!(f, "非法 URL：{m}"),
            FetchError::HttpStatus { status, url } => write!(f, "HTTP {status} ({url})"),
            FetchError::TooManyRedirects => write!(f, "重定向次数超过上限（{MAX_REDIRECTS}）"),
            FetchError::Transport(m) => write!(f, "{m}"),
        }
    }
}

impl std::error::Error for FetchError {}

/// Runtime toggle for local loopback integration tests (`TROVE_ALLOW_PRIVATE_FETCH=1`).
pub fn allow_private_fetch() -> bool {
    std::env::var("TROVE_ALLOW_PRIVATE_FETCH").as_deref() == Ok("1")
}

/// Strict IPv4 public-routable check.
pub fn is_public_ipv4(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    // 0.0.0.0/8 (unspecified / "this" network)
    if o[0] == 0 {
        return false;
    }
    // 10.0.0.0/8 (RFC 1918 private)
    if o[0] == 10 {
        return false;
    }
    // 100.64.0.0/10 (RFC 6598 CGNAT / shared address space)
    if o[0] == 100 && (o[1] & 0xc0) == 64 {
        return false;
    }
    // 127.0.0.0/8 (loopback)
    if o[0] == 127 {
        return false;
    }
    // 169.254.0.0/16 (link-local + cloud metadata 169.254.169.254)
    if o[0] == 169 && o[1] == 254 {
        return false;
    }
    // 172.16.0.0/12 (RFC 1918 private)
    if o[0] == 172 && (o[1] & 0xf0) == 16 {
        return false;
    }
    // 192.0.0.0/24 (IETF protocol assignments) & 192.0.2.0/24 (TEST-NET-1)
    if o[0] == 192 && o[1] == 0 && (o[2] == 0 || o[2] == 2) {
        return false;
    }
    // 192.168.0.0/16 (RFC 1918 private)
    if o[0] == 192 && o[1] == 168 {
        return false;
    }
    // 198.18.0.0/15 (benchmarking)
    if o[0] == 198 && (o[1] == 18 || o[1] == 19) {
        return false;
    }
    // 198.51.100.0/24 (TEST-NET-2)
    if o[0] == 198 && o[1] == 51 && o[2] == 100 {
        return false;
    }
    // 203.0.113.0/24 (TEST-NET-3)
    if o[0] == 203 && o[1] == 0 && o[2] == 113 {
        return false;
    }
    // 224.0.0.0/4 (multicast) & 240.0.0.0/4 (reserved + 255.255.255.255 broadcast)
    if o[0] >= 224 {
        return false;
    }
    true
}

/// Strict IPv6 public-routable check (including IPv4-mapped, IPv4-compatible, and NAT64).
pub fn is_public_ipv6(ip: Ipv6Addr) -> bool {
    if let Some(v4) = ip.to_ipv4_mapped() {
        return is_public_ipv4(v4);
    }
    let seg = ip.segments();
    // Unspecified `::` and loopback `::1`
    if ip.is_unspecified() || ip.is_loopback() || ip.is_multicast() {
        return false;
    }
    // Deprecated IPv4-compatible `::a.b.c.d`
    if seg[0..6] == [0, 0, 0, 0, 0, 0] {
        let v4 = Ipv4Addr::new(
            (seg[6] >> 8) as u8,
            (seg[6] & 0xff) as u8,
            (seg[7] >> 8) as u8,
            (seg[7] & 0xff) as u8,
        );
        return is_public_ipv4(v4);
    }
    // NAT64 well-known prefix `64:ff9b::/96` & local-use `64:ff9b:1::/48`
    if seg[0] == 0x0064 && seg[1] == 0xff9b {
        if seg[2..6] == [0, 0, 0, 0] {
            let v4 = Ipv4Addr::new(
                (seg[6] >> 8) as u8,
                (seg[6] & 0xff) as u8,
                (seg[7] >> 8) as u8,
                (seg[7] & 0xff) as u8,
            );
            return is_public_ipv4(v4);
        }
        return false;
    }
    // ULA `fc00::/7`
    if (seg[0] & 0xfe00) == 0xfc00 {
        return false;
    }
    // Link-local unicast `fe80::/10` and deprecated site-local `fec0::/10`
    if (seg[0] & 0xffc0) == 0xfe80 || (seg[0] & 0xffc0) == 0xfec0 {
        return false;
    }
    // Documentation `2001:db8::/32`
    if seg[0] == 0x2001 && seg[1] == 0x0db8 {
        return false;
    }
    // Benchmarking `2001:2::/48`
    if seg[0] == 0x2001 && seg[1] == 0x0002 && seg[2] == 0 {
        return false;
    }
    // Only allow global unicast `2000::/3`
    (seg[0] & 0xe000) == 0x2000
}

pub fn is_public_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_public_ipv4(v4),
        IpAddr::V6(v6) => is_public_ipv6(v6),
    }
}

fn bare_host(raw_host: &str) -> &str {
    raw_host
        .strip_prefix('[')
        .and_then(|s| s.strip_suffix(']'))
        .unwrap_or(raw_host)
}

/// Detects BSD/legacy non-canonical IPv4 literals such as `127.1`, `127.0.1`,
/// decimal `2130706433`, hex `0x7f000001` / `0x7f.0.0.1`, or octal/leading-zero
/// `0177.0.0.1` / `017700000001` that `Ipv4Addr::from_str` rejects but OS resolvers
/// and HTTP proxies often accept as IPv4 addresses.
pub fn is_noncanonical_ipv4_literal(host: &str) -> bool {
    let s = bare_host(host).trim().trim_end_matches('.');
    if s.is_empty() || s.parse::<Ipv4Addr>().is_ok() {
        return false;
    }
    let parts: Vec<&str> = s.split('.').collect();
    if parts.is_empty() || parts.len() > 4 {
        return false;
    }
    parts.iter().all(|part| {
        if part.is_empty() {
            return false;
        }
        if let Some(hex) = part.strip_prefix("0x").or_else(|| part.strip_prefix("0X")) {
            !hex.is_empty() && hex.bytes().all(|b| b.is_ascii_hexdigit())
        } else {
            part.bytes().all(|b| b.is_ascii_digit())
        }
    })
}

fn is_local_hostname(host: &str) -> bool {
    let low = bare_host(host).trim().trim_end_matches('.').to_ascii_lowercase();
    if low == "localhost" || low.ends_with(".localhost") || low.ends_with(".local") {
        return true;
    }
    if is_noncanonical_ipv4_literal(&low) {
        return true;
    }
    if let Ok(ip) = low.parse::<IpAddr>() {
        return !is_public_ip(ip);
    }
    false
}

/// Validate URL scheme (`http`/`https`) and reject private/loopback literals, non-canonical
/// IPv4 literals (`127.1`, octal/hex/decimal), or local hostnames unless `allow_private` is true.
pub fn validate_url_target(url: &str, allow_private: bool) -> Result<Uri, FetchError> {
    let uri: Uri = url
        .trim()
        .parse()
        .map_err(|e| FetchError::InvalidUrl(format!("{e}")))?;
    let scheme = uri
        .scheme_str()
        .map(str::to_ascii_lowercase)
        .unwrap_or_default();
    if scheme != "http" && scheme != "https" {
        return Err(FetchError::InvalidUrl("只允许 http/https URL".into()));
    }
    let Some(auth) = uri.authority() else {
        return Err(FetchError::InvalidUrl("URL 缺少主机名".into()));
    };
    let host = bare_host(auth.host());
    if host.is_empty() {
        return Err(FetchError::InvalidUrl("URL 主机名为空".into()));
    }
    if !allow_private {
        let low = host.trim_end_matches('.').to_ascii_lowercase();
        if low == "localhost" || low.ends_with(".localhost") || low.ends_with(".local") {
            return Err(FetchError::Blocked(format!("拒绝访问本机/局域网主机：{host}")));
        }
        if is_noncanonical_ipv4_literal(&low) {
            return Err(FetchError::Blocked(format!(
                "拒绝访问非标准 IPv4 字面量：{host}"
            )));
        }
        if let Ok(ip) = low.parse::<IpAddr>() {
            if !is_public_ip(ip) {
                return Err(FetchError::Blocked(format!("拒绝访问非公网 IP：{ip}")));
            }
        }
    }
    Ok(uri)
}

fn uri_host_port(uri: &Uri) -> Option<(String, u16)> {
    let auth = uri.authority()?;
    let h = bare_host(auth.host())
        .trim_end_matches('.')
        .to_ascii_lowercase();
    let default_port = match uri.scheme_str() {
        Some("https") => 443,
        Some("socks4" | "socks4a" | "socks5" | "socks5h" | "socks") => 1080,
        _ => 80,
    };
    Some((h, auth.port_u16().unwrap_or(default_port)))
}

/// Resolve the target URI via DNS and verify EVERY returned IP satisfies `is_public_ip`
/// BEFORE routing through any HTTP/SOCKS proxy (blocks DNS rebinding / internal hostnames
/// even when system or env proxy is active).
pub fn resolve_and_validate_target_ips(
    uri: &Uri,
    allow_private: bool,
) -> Result<Vec<SocketAddr>, FetchError> {
    let Some((host, port)) = uri_host_port(uri) else {
        return Err(FetchError::InvalidUrl("URL 缺少主机名".into()));
    };
    if !allow_private && is_noncanonical_ipv4_literal(&host) {
        return Err(FetchError::Blocked(format!(
            "拒绝访问非标准 IPv4 字面量：{host}"
        )));
    }
    let addrs: Vec<SocketAddr> = (host.as_str(), port)
        .to_socket_addrs()
        .map_err(|e| FetchError::Transport(format!("DNS 解析失败（{host}）：{e}")))?
        .collect();
    if addrs.is_empty() {
        return Err(FetchError::Blocked(format!(
            "DNS 未返回有效地址：{host}"
        )));
    }
    if !allow_private {
        for sa in &addrs {
            if !is_public_ip(sa.ip()) {
                return Err(FetchError::Blocked(format!(
                    "拒绝访问内网地址：{host} -> {}",
                    sa.ip()
                )));
            }
        }
    }
    Ok(addrs)
}

/// Custom `ureq` resolver that resolves DNS once, rejects ANY non-public resolved IP (unless
/// `allow_private` is true, or dialing an explicitly configured local proxy *after* the target
/// host's own DNS IPs have already been resolved and validated public), and hands the pinned
/// `SocketAddr`s to `ureq` so TCP dials the checked IP while TLS preserves the original SNI.
#[derive(Debug, Clone)]
pub struct CheckedPublicResolver {
    allow_private: bool,
    proxy_authority: Option<(String, u16)>,
    target_authority: Option<(String, u16)>,
    target_ips_validated: bool,
}

impl CheckedPublicResolver {
    pub fn new(allow_private: bool, proxy_authority: Option<(String, u16)>) -> Self {
        Self {
            allow_private,
            proxy_authority,
            target_authority: None,
            target_ips_validated: false,
        }
    }

    pub fn with_validated_target(
        allow_private: bool,
        proxy_authority: Option<(String, u16)>,
        target_authority: Option<(String, u16)>,
        target_ips_validated: bool,
    ) -> Self {
        Self {
            allow_private,
            proxy_authority,
            target_authority,
            target_ips_validated,
        }
    }

    fn matches_proxy(&self, uri: &Uri) -> bool {
        let Some((ref ph, pp)) = self.proxy_authority else {
            return false;
        };
        let Some((h, port)) = uri_host_port(uri) else {
            return false;
        };
        h == *ph && port == pp
    }

    fn matches_target(&self, uri: &Uri) -> bool {
        let Some((ref th, tp)) = self.target_authority else {
            return false;
        };
        let Some((h, port)) = uri_host_port(uri) else {
            return false;
        };
        h == *th && port == tp
    }
}

impl Resolver for CheckedPublicResolver {
    fn resolve(
        &self,
        uri: &Uri,
        config: &Config,
        timeout: NextTimeout,
    ) -> Result<ResolvedSocketAddrs, UreqError> {
        let host = uri
            .authority()
            .map(|a| a.host())
            .unwrap_or("<unknown>");
        if !self.allow_private && is_noncanonical_ipv4_literal(host) {
            return Err(UreqError::Io(io::Error::new(
                io::ErrorKind::PermissionDenied,
                format!("拒绝访问非标准 IPv4 字面量：{host}"),
            )));
        }
        let addrs = DefaultResolver::default().resolve(uri, config, timeout)?;
        if self.allow_private {
            return Ok(addrs);
        }
        // Only allow connecting to a local/private proxy endpoint when:
        // 1. The target URI's own DNS IPs were ALREADY resolved & verified public before routing,
        // 2. `uri` is strictly the proxy dial URI (not the target authority itself, and no path/query).
        // Otherwise NEVER skip IP validation even if `matches_proxy(uri)` is true.
        if self.matches_proxy(uri)
            && self.target_ips_validated
            && !self.matches_target(uri)
            && uri.path_and_query().map(|pq| pq.as_str()).unwrap_or("/") == "/"
        {
            return Ok(addrs);
        }
        for sa in addrs.iter() {
            if !is_public_ip(sa.ip()) {
                return Err(UreqError::Io(io::Error::new(
                    io::ErrorKind::PermissionDenied,
                    format!("拒绝访问内网地址：{host} -> {}", sa.ip()),
                )));
            }
        }
        Ok(addrs)
    }
}

#[derive(Clone)]
struct CachedSystemProxy {
    at: Instant,
    http_proxy: Option<String>,
    https_proxy: Option<String>,
    socks_proxy: Option<String>,
    exceptions: Vec<String>,
}

static SYS_PROXY_CACHE: LazyLock<Mutex<Option<CachedSystemProxy>>> =
    LazyLock::new(|| Mutex::new(None));

#[cfg(target_os = "macos")]
mod macos_proxy_api {
    use std::ffi::{c_void, CStr};
    use std::os::raw::c_char;

    type CFTypeRef = *const c_void;
    type CFDictionaryRef = *const c_void;
    type CFStringRef = *const c_void;
    type CFNumberRef = *const c_void;
    type CFArrayRef = *const c_void;
    type CFIndex = isize;
    type CFTypeID = usize;

    const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
    const K_CF_NUMBER_SINT64_TYPE: CFIndex = 4;

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFRelease(cf: CFTypeRef);
        fn CFGetTypeID(cf: CFTypeRef) -> CFTypeID;
        fn CFStringGetTypeID() -> CFTypeID;
        fn CFNumberGetTypeID() -> CFTypeID;
        fn CFArrayGetTypeID() -> CFTypeID;
        fn CFStringCreateWithBytes(
            alloc: CFTypeRef,
            bytes: *const u8,
            num_bytes: CFIndex,
            encoding: u32,
            is_external_representation: u8,
        ) -> CFStringRef;
        fn CFStringGetCString(
            the_string: CFStringRef,
            buffer: *mut c_char,
            buffer_size: CFIndex,
            encoding: u32,
        ) -> u8;
        fn CFNumberGetValue(number: CFNumberRef, the_type: CFIndex, value_ptr: *mut c_void) -> u8;
        fn CFDictionaryGetValue(the_dict: CFDictionaryRef, key: CFTypeRef) -> CFTypeRef;
        fn CFArrayGetCount(the_array: CFArrayRef) -> CFIndex;
        fn CFArrayGetValueAtIndex(the_array: CFArrayRef, idx: CFIndex) -> CFTypeRef;
    }

    #[link(name = "CFNetwork", kind = "framework")]
    extern "C" {
        fn CFNetworkCopySystemProxySettings() -> CFDictionaryRef;
    }

    unsafe fn cf_key(name: &str) -> CFStringRef {
        CFStringCreateWithBytes(
            std::ptr::null(),
            name.as_bytes().as_ptr(),
            name.len() as CFIndex,
            K_CF_STRING_ENCODING_UTF8,
            0,
        )
    }

    unsafe fn cf_to_string(v: CFTypeRef) -> Option<String> {
        if v.is_null() || CFGetTypeID(v) != CFStringGetTypeID() {
            return None;
        }
        let mut buf = [0u8; 512];
        let ok = CFStringGetCString(
            v,
            buf.as_mut_ptr() as *mut c_char,
            buf.len() as CFIndex,
            K_CF_STRING_ENCODING_UTF8,
        );
        if ok == 0 {
            return None;
        }
        CStr::from_ptr(buf.as_ptr() as *const c_char)
            .to_str()
            .ok()
            .map(str::to_string)
    }

    unsafe fn cf_to_i64(v: CFTypeRef) -> Option<i64> {
        if v.is_null() || CFGetTypeID(v) != CFNumberGetTypeID() {
            return None;
        }
        let mut out: i64 = 0;
        if CFNumberGetValue(v, K_CF_NUMBER_SINT64_TYPE, &mut out as *mut i64 as *mut c_void) != 0 {
            Some(out)
        } else {
            None
        }
    }

    unsafe fn dict_get_i64(dict: CFDictionaryRef, key: &str) -> Option<i64> {
        let k = cf_key(key);
        if k.is_null() {
            return None;
        }
        let v = CFDictionaryGetValue(dict, k);
        CFRelease(k);
        cf_to_i64(v)
    }

    unsafe fn dict_get_str(dict: CFDictionaryRef, key: &str) -> Option<String> {
        let k = cf_key(key);
        if k.is_null() {
            return None;
        }
        let v = CFDictionaryGetValue(dict, k);
        CFRelease(k);
        cf_to_string(v)
    }

    unsafe fn dict_get_str_list(dict: CFDictionaryRef, key: &str) -> Vec<String> {
        let k = cf_key(key);
        if k.is_null() {
            return Vec::new();
        }
        let v = CFDictionaryGetValue(dict, k);
        CFRelease(k);
        if v.is_null() || CFGetTypeID(v) != CFArrayGetTypeID() {
            return Vec::new();
        }
        let n = CFArrayGetCount(v).max(0) as usize;
        let mut out = Vec::with_capacity(n);
        for i in 0..n {
            let elem = CFArrayGetValueAtIndex(v, i as CFIndex);
            if let Some(s) = cf_to_string(elem) {
                let t = s.trim();
                if !t.is_empty() {
                    out.push(t.to_string());
                }
            }
        }
        out
    }

    pub fn query_system_proxy() -> (Option<String>, Option<String>, Option<String>, Vec<String>) {
        unsafe {
            let dict = CFNetworkCopySystemProxySettings();
            if dict.is_null() {
                return (None, None, None, Vec::new());
            }
            let parse_one = |en: &str, host_k: &str, port_k: &str, scheme: &str| -> Option<String> {
                if dict_get_i64(dict, en).unwrap_or(0) != 1 {
                    return None;
                }
                let h = dict_get_str(dict, host_k)?;
                let h = h.trim();
                let p = dict_get_i64(dict, port_k).unwrap_or(0);
                if h.is_empty() || p <= 0 || p > 65535 {
                    return None;
                }
                Some(format!("{scheme}://{h}:{p}"))
            };
            let http_p = parse_one("HTTPEnable", "HTTPProxy", "HTTPPort", "http");
            let https_p = parse_one("HTTPSEnable", "HTTPSProxy", "HTTPSPort", "http");
            let socks_p = parse_one("SOCKSEnable", "SOCKSProxy", "SOCKSPort", "socks5h");
            let exceptions = dict_get_str_list(dict, "ExceptionsList");
            CFRelease(dict);
            (http_p, https_p, socks_p, exceptions)
        }
    }
}

#[cfg(target_os = "macos")]
fn read_macos_system_proxy() -> (Option<String>, Option<String>, Option<String>, Vec<String>) {
    {
        let g = SYS_PROXY_CACHE.lock().unwrap_or_else(|e| e.into_inner());
        if let Some(ref c) = *g {
            if c.at.elapsed() < Duration::from_secs(30) {
                return (
                    c.http_proxy.clone(),
                    c.https_proxy.clone(),
                    c.socks_proxy.clone(),
                    c.exceptions.clone(),
                );
            }
        }
    }
    let (http_p, https_p, socks_p, exceptions) = macos_proxy_api::query_system_proxy();

    let mut g = SYS_PROXY_CACHE.lock().unwrap_or_else(|e| e.into_inner());
    *g = Some(CachedSystemProxy {
        at: Instant::now(),
        http_proxy: http_p.clone(),
        https_proxy: https_p.clone(),
        socks_proxy: socks_p.clone(),
        exceptions: exceptions.clone(),
    });
    (http_p, https_p, socks_p, exceptions)
}

#[cfg(not(target_os = "macos"))]
fn read_macos_system_proxy() -> (Option<String>, Option<String>, Option<String>, Vec<String>) {
    (None, None, None, Vec::new())
}

fn host_matches_proxy_exception(host: &str, exceptions: &[String]) -> bool {
    let h = bare_host(host).trim().trim_end_matches('.').to_ascii_lowercase();
    if h.is_empty() {
        return false;
    }
    for raw in exceptions {
        let pat = raw.trim().to_ascii_lowercase();
        if pat.is_empty() {
            continue;
        }
        if pat == "*" || pat == h {
            return true;
        }
        if let Some(suf) = pat.strip_prefix("*.") {
            if h == suf || h.ends_with(&format!(".{suf}")) {
                return true;
            }
        } else if let Some(suf) = pat.strip_prefix('.') {
            if h == suf || h.ends_with(&format!(".{suf}")) {
                return true;
            }
        } else if let Some((net, mask_s)) = pat.split_once('/') {
            if let Ok(bits) = mask_s.parse::<u32>() {
                if let Ok(IpAddr::V4(ip)) = h.parse::<IpAddr>() {
                    let parts: Vec<u8> = net.split('.').filter_map(|p| p.parse::<u8>().ok()).collect();
                    if !parts.is_empty() && parts.len() <= 4 && bits <= 32 {
                        let mut oct = [0u8; 4];
                        for (i, &b) in parts.iter().enumerate() {
                            oct[i] = b;
                        }
                        let mask = if bits == 0 { 0u32 } else { u32::MAX << (32 - bits) };
                        let net_u = u32::from_be_bytes(oct) & mask;
                        let ip_u = u32::from_be_bytes(ip.octets()) & mask;
                        if net_u == ip_u {
                            return true;
                        }
                    }
                }
            }
        }
    }
    false
}

fn proxy_authority_from_url(proxy_url: &str) -> Option<(String, u16)> {
    let uri: Uri = proxy_url.parse().ok()?;
    let auth = uri.authority()?;
    let h = bare_host(auth.host()).to_ascii_lowercase();
    let default_p = match uri.scheme_str() {
        Some("https") => 443,
        Some("socks4" | "socks4a" | "socks5" | "socks5h" | "socks") => 1080,
        _ => 80,
    };
    Some((h, auth.port_u16().unwrap_or(default_p)))
}

fn resolve_proxy_for_uri(target: &Uri) -> (Option<Proxy>, Option<(String, u16)>) {
    // Never send local/loopback targets through an external/system proxy.
    let target_host = target.authority().map(|a| a.host()).unwrap_or("");
    if !target_host.is_empty() && is_local_hostname(target_host) {
        return (None, None);
    }
    // 1. Environment variables (HTTPS_PROXY / HTTP_PROXY / ALL_PROXY / NO_PROXY)
    if let Some(p) = Proxy::try_from_env() {
        let auth = proxy_authority_from_url(&p.uri().to_string());
        return (Some(p), auth);
    }
    // 2. macOS System Proxy via native CFNetworkCopySystemProxySettings (zero scutil fork!)
    let (http_p, https_p, socks_p, exceptions) = read_macos_system_proxy();
    if !target_host.is_empty() && host_matches_proxy_exception(target_host, &exceptions) {
        return (None, None);
    }
    let is_https = target
        .scheme_str()
        .is_some_and(|s| s.eq_ignore_ascii_case("https"));
    let chosen = if is_https {
        https_p.or(http_p).or(socks_p)
    } else {
        http_p.or(https_p).or(socks_p)
    };
    if let Some(raw) = chosen {
        if let Ok(p) = Proxy::new(&raw) {
            let auth = proxy_authority_from_url(&raw);
            return (Some(p), auth);
        }
    }
    (None, None)
}

/// Resolve a `Location` header value relative to `base`.
pub fn resolve_redirect_url(base: &Uri, location: &str) -> Result<String, FetchError> {
    let loc = location.trim();
    if loc.is_empty() {
        return Err(FetchError::InvalidUrl("空的 Location 重定向头".into()));
    }
    if loc.starts_with("http://") || loc.starts_with("https://") {
        return Ok(loc.to_string());
    }
    let scheme = base.scheme_str().unwrap_or("https");
    let auth = base
        .authority()
        .ok_or_else(|| FetchError::InvalidUrl("基础 URL 缺少主机名".into()))?;
    if let Some(rest) = loc.strip_prefix("//") {
        return Ok(format!("{scheme}://{rest}"));
    }
    if loc.starts_with('/') {
        return Ok(format!("{scheme}://{auth}{loc}"));
    }
    let base_path = base.path();
    let dir = match base_path.rfind('/') {
        Some(idx) => &base_path[..=idx],
        None => "/",
    };
    Ok(format!("{scheme}://{auth}{dir}{loc}"))
}

pub struct CheckedResponse {
    pub final_url: String,
    pub status: u16,
    pub content_type: String,
    pub content_length: Option<u64>,
    pub body: Body,
}

/// Fetch `url` with strict SSRF protection, IP pinning (TLS SNI preserved), manual per-hop
/// redirect re-checking (max 5 hops), and environment/system proxy compatibility.
pub fn fetch_checked(
    url: &str,
    referer: Option<&str>,
    timeout_secs: u64,
) -> Result<CheckedResponse, FetchError> {
    let allow_private = allow_private_fetch();
    let timeout = Duration::from_secs(timeout_secs.max(1));
    let mut cur_url = url.trim().to_string();
    let mut cur_referer = referer.map(str::to_string);

    for hop in 0..=MAX_REDIRECTS {
        let uri = validate_url_target(&cur_url, allow_private)?;
        // Always resolve and validate target host DNS IPs against `is_public_ip` BEFORE
        // deciding to route through any HTTP/SOCKS proxy (closes proxy SSRF bypass).
        let target_ips_validated = if !allow_private {
            let _ = resolve_and_validate_target_ips(&uri, false)?;
            true
        } else {
            false
        };
        let (proxy_opt, proxy_auth) = resolve_proxy_for_uri(&uri);
        let target_auth = uri_host_port(&uri);

        let tls = TlsConfig::builder()
            .provider(TlsProvider::NativeTls)
            .root_certs(RootCerts::PlatformVerifier)
            .use_sni(true)
            .build();

        let mut cfg_b = Config::builder()
            .tls_config(tls)
            .max_redirects(0)
            .http_status_as_error(false)
            .timeout_global(Some(timeout))
            .timeout_connect(Some(Duration::from_secs(10.min(timeout_secs.max(1)))));
        if let Some(p) = proxy_opt {
            cfg_b = cfg_b.proxy(Some(p));
        }
        let cfg = cfg_b.build();
        let resolver = CheckedPublicResolver::with_validated_target(
            allow_private,
            proxy_auth,
            target_auth,
            target_ips_validated,
        );
        let agent = Agent::with_parts(cfg, DefaultConnector::default(), resolver);

        let mut req = agent
            .get(&cur_url)
            .header("User-Agent", USER_AGENT)
            .header("Accept", "*/*");
        if let Some(ref rf) = cur_referer {
            req = req.header("Referer", rf.as_str());
        }

        let resp = req.call().map_err(|e| match e {
            UreqError::Io(ref io_err) if io_err.kind() == io::ErrorKind::PermissionDenied => {
                FetchError::Blocked(io_err.to_string())
            }
            other => FetchError::Transport(other.to_string()),
        })?;

        let status = resp.status().as_u16();
        if matches!(status, 301 | 302 | 303 | 307 | 308) {
            if hop >= MAX_REDIRECTS {
                return Err(FetchError::TooManyRedirects);
            }
            let loc = resp
                .headers()
                .get("location")
                .and_then(|v| v.to_str().ok())
                .ok_or_else(|| FetchError::InvalidUrl("重定向响应缺少 Location 头".into()))?;
            let next_url = resolve_redirect_url(&uri, loc)?;
            let next_uri = validate_url_target(&next_url, allow_private)?;
            // Strip Referer on HTTPS -> HTTP downgrade
            if uri
                .scheme_str()
                .is_some_and(|s| s.eq_ignore_ascii_case("https"))
                && next_uri
                    .scheme_str()
                    .is_some_and(|s| s.eq_ignore_ascii_case("http"))
            {
                cur_referer = None;
            }
            cur_url = next_url;
            continue;
        }

        if !(200..300).contains(&status) {
            return Err(FetchError::HttpStatus {
                status,
                url: cur_url,
            });
        }

        let content_type = resp
            .headers()
            .get("content-type")
            .and_then(|v| v.to_str().ok())
            .unwrap_or("")
            .split(';')
            .next()
            .unwrap_or("")
            .trim()
            .to_ascii_lowercase();
        let content_length = resp
            .headers()
            .get("content-length")
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.trim().parse::<u64>().ok());

        return Ok(CheckedResponse {
            final_url: cur_url,
            status,
            content_type,
            content_length,
            body: resp.into_body(),
        });
    }

    Err(FetchError::TooManyRedirects)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn public_ip_blocks_private_loopback_link_local_cgnat_ula_multicast_mapped() {
        let blocked = [
            "0.0.0.0",
            "127.0.0.1",
            "127.255.255.254",
            "10.0.0.1",
            "172.16.0.1",
            "172.31.255.255",
            "192.168.1.1",
            "100.64.0.1",
            "100.127.255.254",
            "169.254.169.254",
            "224.0.0.1",
            "240.0.0.1",
            "255.255.255.255",
            "::",
            "::1",
            "fc00::1",
            "fd12:3456::1",
            "fe80::1",
            "ff02::1",
            "::ffff:127.0.0.1",
            "::ffff:10.0.0.1",
            "::ffff:169.254.169.254",
            "64:ff9b::127.0.0.1",
            "2001:db8::1",
        ];
        for s in blocked {
            let ip: IpAddr = s.parse().unwrap();
            assert!(!is_public_ip(ip), "expected blocked IP: {s}");
        }

        let allowed = [
            "1.1.1.1",
            "8.8.8.8",
            "93.184.216.34",
            "100.63.255.255",
            "100.128.0.1",
            "172.15.255.255",
            "172.32.0.1",
            "2606:4700:4700::1111",
            "::ffff:8.8.8.8",
        ];
        for s in allowed {
            let ip: IpAddr = s.parse().unwrap();
            assert!(is_public_ip(ip), "expected public IP: {s}");
        }
    }

    #[test]
    fn validate_url_rejects_local_and_non_http() {
        assert!(validate_url_target("file:///etc/passwd", false).is_err());
        assert!(validate_url_target("http://127.0.0.1:8770/api/health", false).is_err());
        assert!(validate_url_target("http://localhost:8770/api/health", false).is_err());
        assert!(validate_url_target("http://169.254.169.254/latest/meta-data", false).is_err());
        assert!(validate_url_target("http://[::ffff:127.0.0.1]/a.png", false).is_err());
        assert!(validate_url_target("https://i.pinimg.com/originals/a.jpg", false).is_ok());
        assert!(validate_url_target("http://127.0.0.1:18080/test.png", true).is_ok());
    }

    #[test]
    fn redirect_url_resolution() {
        let base: Uri = "https://example.com/a/b/img.png".parse().unwrap();
        assert_eq!(
            resolve_redirect_url(&base, "/orig/x.png").unwrap(),
            "https://example.com/orig/x.png"
        );
        assert_eq!(
            resolve_redirect_url(&base, "c.png").unwrap(),
            "https://example.com/a/b/c.png"
        );
        assert_eq!(
            resolve_redirect_url(&base, "//cdn.example.com/x.png").unwrap(),
            "https://cdn.example.com/x.png"
        );
    }

    #[test]
    fn validate_url_rejects_noncanonical_ipv4_and_trailing_dot_private_ip() {
        let bad = [
            "http://127.1/secret",
            "http://127.0.1/secret",
            "http://2130706433/secret",
            "http://0x7f000001/secret",
            "http://0x7f.0.0.1/secret",
            "http://0177.0.0.1/secret",
            "http://017700000001/secret",
            "http://127.00.00.01/secret",
            "http://127.0.0.1./secret",
            "http://169.254.43518/latest/meta-data",
            "http://0/secret",
            "http://[::ffff:7f00:1]/secret",
        ];
        for url in bad {
            assert!(
                matches!(validate_url_target(url, false), Err(FetchError::Blocked(_))),
                "expected SSRF block for {url}"
            );
        }
        assert!(validate_url_target("https://8.8.8.8/img.png", false).is_ok());
        assert!(validate_url_target("https://12345.example.com/a.jpg", false).is_ok());
    }

    #[test]
    fn checked_resolver_never_bypasses_validation_on_proxy_match_without_prevalidation() {
        use ureq::unversioned::transport::NextTimeout;
        let cfg = Config::builder().build();
        let timeout = NextTimeout {
            after: ureq::unversioned::transport::time::Duration::NotHappening,
            reason: ureq::Timeout::Global,
            per_read: None,
            per_write: None,
        };

        // Direct construction without pre-validated target MUST NOT bypass even when URI matches proxy
        let resolver = CheckedPublicResolver::new(false, Some(("127.0.0.1".into(), 7890)));
        let target_uri: Uri = "http://127.0.0.1:7890/admin".parse().unwrap();
        let err = resolver.resolve(&target_uri, &cfg, timeout).unwrap_err();
        assert!(
            matches!(err, UreqError::Io(ref io_e) if io_e.kind() == io::ErrorKind::PermissionDenied),
            "expected PermissionDenied when targeting proxy authority directly, got {err}"
        );

        // Even with target_ips_validated=true, targeting the proxy authority itself MUST be blocked
        let resolver_same = CheckedPublicResolver::with_validated_target(
            false,
            Some(("127.0.0.1".into(), 7890)),
            Some(("127.0.0.1".into(), 7890)),
            true,
        );
        let err2 = resolver_same.resolve(&target_uri, &cfg, timeout).unwrap_err();
        assert!(
            matches!(err2, UreqError::Io(ref io_e) if io_e.kind() == io::ErrorKind::PermissionDenied),
            "expected PermissionDenied when target == proxy authority, got {err2}"
        );

        // Pre-validation rejects localhost / loopback DNS resolution BEFORE proxy routing
        let loopback_uri: Uri = "http://localhost:8770/api/health".parse().unwrap();
        assert!(matches!(
            resolve_and_validate_target_ips(&loopback_uri, false),
            Err(FetchError::Blocked(_))
        ));
    }
}
