//! Host-FS `roots` security boundary for controlled MCP 2.5 delivery (`export_to_root`)
//! and ingestion (`import_from_root`), plus pure-stdlib `collect_url` URL/SSRF validation.
//!
//! Security guarantees:
//! - Only paths strictly inside a whitelisted root (MCP client `roots/list` or CLI `--allow-root`)
//!   are permitted after full `realpath` / `canonicalize_best_effort` + `path_is_inside` check.
//! - Every path component (including existing symlinks & dangling symlinks) is checked to prevent
//!   symlink escape outside the allowed root.
//! - Sensitive system directories, `STATE_DIR`, active library internals, and any `.trovelib` /
//!   `.library` package internals are unconditionally denied (fail-closed).
//! - Executable extensions (`trove_types::is_rejected_executable_ext` + shell/script extensions)
//!   and executable binary/script magic headers (Mach-O, ELF, PE, `#!`) are rejected.
//! - Cloud-evicted files (`is_cloud_evicted_path`) are detected before I/O so iCloud hydration
//!   never silently stalls an MCP call.

use serde_json::Value;
use std::fs::{self, File};
use std::io::Read;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, ToSocketAddrs};
use std::path::{Component, Path, PathBuf};
use trove_core::net_guard::percent_decode;
use trove_core::platform::{
    canonicalize_best_effort, is_cloud_evicted_path, lexical_clean, path_is_inside, same_path,
};
use trove_types::{ext_code_lower, is_rejected_executable_ext, is_supported_creative_ext, norm_ext};

/// Extra script / macOS bundle / Windows shortcut extensions blocked on top of `trove_types` SSoT.
const EXTRA_BLOCKED_HOST_EXTS: &[&str] = &[
    "bash",
    "zsh",
    "csh",
    "fish",
    "ksh",
    "ps1",
    "psm1",
    "vbs",
    "vbe",
    "wsf",
    "wsh",
    "hta",
    "scr",
    "pif",
    "lnk",
    "com",
    "reg",
    "chm",
    "cpl",
    "msc",
    "scpt",
    "scptd",
    "applescript",
    "action",
    "workflow",
    "prefpane",
    "appex",
    "xpc",
    "framework",
    "bundle",
    "plugin",
    "mpkg",
    "tool",
];

/// Absolute system prefixes unconditionally forbidden as MCP roots or read/write targets.
const FORBIDDEN_SYSTEM_PREFIXES: &[&str] = &[
    "/System",
    "/Library",
    "/usr",
    "/bin",
    "/sbin",
    "/etc",
    "/private/etc",
    "/dev",
    "/proc",
    "/sys",
    "/var/root",
    "/private/var/root",
    "/var/db",
    "/private/var/db",
    "/Applications",
    "/Cores",
];

/// Sensitive paths under `$HOME` unconditionally forbidden as MCP roots or read/write targets.
const FORBIDDEN_HOME_SUBDIRS: &[&str] = &[
    ".ssh",
    ".gnupg",
    ".aws",
    ".kube",
    "Library/Keychains",
    "Library/Cookies",
    "Library/Safari",
    "Library/Mail",
    "Library/Messages",
    "Library/Accounts",
];

/// Parse a `file://` URI (as returned by MCP `roots/list`) into an absolute local `PathBuf`.
/// Rejects non-`file://` schemes, remote hosts, NUL bytes, and relative paths.
pub fn parse_file_uri(raw: &str) -> Result<PathBuf, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("root URI 不能为空".into());
    }
    let rest = trimmed
        .strip_prefix("file://")
        .or_else(|| trimmed.strip_prefix("FILE://"))
        .ok_or_else(|| format!("MCP root URI 仅支持本地 file:// 协议（收到 {trimmed:?}）"))?;

    let path_encoded = if rest.starts_with('/') {
        rest
    } else if let Some(after_local) = rest
        .strip_prefix("localhost/")
        .or_else(|| rest.strip_prefix("LOCALHOST/"))
    {
        // Re-include leading '/'
        let idx = rest.len() - after_local.len() - 1;
        &rest[idx..]
    } else {
        return Err(format!(
            "安全拒绝：MCP root URI 仅允许本机路径，拒绝远程主机（{trimmed:?}）"
        ));
    };

    let decoded = percent_decode(path_encoded);
    if decoded.contains('\0') {
        return Err("MCP root 路径包含非法 NUL 字节".into());
    }
    let p = PathBuf::from(decoded);
    if !p.is_absolute() {
        return Err(format!("MCP root 必须是绝对路径：{trimmed:?}"));
    }
    Ok(p)
}

/// Extract candidate local directory paths from an MCP `roots/list` result payload
/// (`{"roots": [{"uri": "file:///...", "name": "..."}]}`).
pub fn parse_roots_list_result(val: &Value) -> Vec<PathBuf> {
    let arr = val
        .get("roots")
        .and_then(|v| v.as_array())
        .or_else(|| val.get("result").and_then(|r| r.get("roots")).and_then(|v| v.as_array()));
    let Some(items) = arr else {
        return Vec::new();
    };
    let mut out: Vec<PathBuf> = Vec::with_capacity(items.len());
    for entry in items {
        let raw_uri = entry
            .get("uri")
            .and_then(|v| v.as_str())
            .or_else(|| entry.as_str());
        let Some(uri) = raw_uri.map(str::trim).filter(|s| !s.is_empty()) else {
            continue;
        };
        let parsed = if uri.starts_with("file://") || uri.starts_with("FILE://") {
            parse_file_uri(uri).ok()
        } else {
            let p = PathBuf::from(uri);
            (p.is_absolute() && !uri.contains('\0')).then_some(p)
        };
        if let Some(p) = parsed {
            if !out.iter().any(|existing| same_path(existing, &p)) {
                out.push(p);
            }
        }
    }
    out
}

/// Returns `true` if any component in `path` is a `.trovelib` or `.library` bundle package.
pub fn touches_library_bundle_path(path: &Path) -> bool {
    let cleaned = lexical_clean(path);
    let resolved = canonicalize_best_effort(path);
    for candidate in [cleaned.as_path(), resolved.as_path()] {
        for comp in candidate.components() {
            if let Component::Normal(os) = comp {
                let s = os.to_string_lossy();
                let low = s.to_ascii_lowercase();
                if low.ends_with(".trovelib") || low.ends_with(".library") {
                    return true;
                }
            }
        }
    }
    false
}

/// Returns `Some(reason)` if `path` falls inside a forbidden system, secret, `STATE_DIR`,
/// or Trove library directory.
pub fn forbidden_host_path_reason(
    path: &Path,
    lib_path: &Path,
    state_dir: &Path,
) -> Option<String> {
    let cleaned = lexical_clean(path);
    let resolved = canonicalize_best_effort(path);

    // Reject filesystem root `/` or exact `/Volumes`
    if resolved == Path::new("/") || cleaned == Path::new("/") {
        return Some("安全拒绝：禁止将文件系统根目录 `/` 作为 MCP 访问边界".into());
    }
    if same_path(&resolved, Path::new("/Volumes")) {
        return Some("安全拒绝：禁止将整个 `/Volumes` 挂载根作为 MCP 访问边界".into());
    }

    // Active library interior
    if path_is_inside(&resolved, lib_path) || path_is_inside(&cleaned, lib_path) {
        return Some("安全拒绝：禁止直接读写当前资源库内部目录".into());
    }

    // Any `.trovelib` or `.library` package interior (even another library on disk)
    if touches_library_bundle_path(path) {
        return Some("安全拒绝：禁止直接读写 `.trovelib` / `.library` 资源库包内部".into());
    }

    // Trove STATE_DIR internal state / locks / snapshots / tokens
    if path_is_inside(&resolved, state_dir) || path_is_inside(&cleaned, state_dir) {
        return Some("安全拒绝：禁止直接读写 Trove 内部状态目录 `STATE_DIR`".into());
    }

    // System prefixes
    for sys_prefix in FORBIDDEN_SYSTEM_PREFIXES {
        let sp = Path::new(sys_prefix);
        if path_is_inside(&resolved, sp) || path_is_inside(&cleaned, sp) {
            return Some(format!(
                "安全拒绝：禁止读写系统敏感目录 `{sys_prefix}`"
            ));
        }
    }

    // Sensitive `$HOME` subdirectories
    if let Ok(home) = std::env::var("HOME") {
        let home_trim = home.trim();
        if !home_trim.is_empty() {
            let home_path = Path::new(home_trim);
            for rel in FORBIDDEN_HOME_SUBDIRS {
                let sensitive = home_path.join(rel);
                if path_is_inside(&resolved, &sensitive) || path_is_inside(&cleaned, &sensitive) {
                    return Some(format!(
                        "安全拒绝：禁止读写用户隐私/凭证目录 `~/{rel}`"
                    ));
                }
            }
        }
    }

    None
}

/// Resolve and sanitize all active allowed roots from CLI `--allow-root` and MCP client `roots/list`.
/// Drops non-existent paths, non-directories, and any forbidden system/library paths.
pub fn effective_allowed_roots(
    cli_roots: &[PathBuf],
    client_roots: &[PathBuf],
    lib_path: &Path,
    state_dir: &Path,
) -> Vec<PathBuf> {
    let mut out: Vec<PathBuf> = Vec::new();
    for raw in cli_roots.iter().chain(client_roots.iter()) {
        if !raw.is_absolute() {
            continue;
        }
        let Ok(canon) = fs::canonicalize(raw) else {
            continue;
        };
        if !canon.is_dir() {
            continue;
        }
        if forbidden_host_path_reason(&canon, lib_path, state_dir).is_some() {
            continue;
        }
        if !out.iter().any(|existing| same_path(existing, &canon)) {
            out.push(canon);
        }
    }
    out
}

/// Defense-in-depth: walk every existing prefix along `candidate` checking that no symlink at or
/// beneath `root_canon` escapes `root_canon` or points into a forbidden directory.
/// (System ancestor symlinks strictly above `root_canon`, such as macOS `/var -> /private/var`
/// and `/tmp -> /private/tmp`, are permitted when `root_canon` itself lies inside their target.)
fn verify_no_symlink_escape(
    candidate: &Path,
    root_canon: &Path,
    lib_path: &Path,
    state_dir: &Path,
) -> Result<(), String> {
    let cleaned = lexical_clean(candidate);
    let mut accum = PathBuf::new();
    for comp in cleaned.components() {
        accum.push(comp.as_os_str());
        if let Ok(md) = fs::symlink_metadata(&accum) {
            if md.file_type().is_symlink() {
                let resolved = canonicalize_best_effort(&accum);
                // Allow OS ancestor symlinks leading into `root_canon` (e.g. `/var` -> `/private/var`).
                if path_is_inside(root_canon, &resolved) {
                    continue;
                }
                if !path_is_inside(&resolved, root_canon) {
                    return Err(format!(
                        "安全拒绝：检测到符号链接逃逸，路径 `{}` 指向允许根目录 `{}` 之外",
                        candidate.display(),
                        root_canon.display()
                    ));
                }
                if let Some(reason) = forbidden_host_path_reason(&resolved, lib_path, state_dir) {
                    return Err(reason);
                }
            }
        }
    }
    Ok(())
}

/// Validate that `candidate` lies strictly inside at least one allowed root after full
/// `realpath`/`canonicalize_best_effort` + `path_is_inside` + component-wise symlink inspection,
/// and does not fall in any forbidden system/library directory.
///
/// Returns `(canonicalized_path, matched_root_canon)`.
pub fn validate_path_in_roots(
    raw_candidate: &Path,
    allowed_roots: &[PathBuf],
    lib_path: &Path,
    state_dir: &Path,
) -> Result<(PathBuf, PathBuf), String> {
    if allowed_roots.is_empty() {
        return Err(
            "安全拒绝：未配置任何允许的根目录（请通过 MCP 客户端声明 `roots/list`，或在启动 trove-mcp 时传入 `--allow-root <DIR>`）"
                .into(),
        );
    }
    let raw_s = raw_candidate.to_string_lossy();
    if raw_s.trim().is_empty() || raw_s.contains('\0') {
        return Err("路径不能为空或包含非法 NUL 字节".into());
    }
    if !raw_candidate.is_absolute() {
        return Err(format!(
            "安全拒绝：必须使用绝对路径（或配合 root + sub_dir 指定），收到 {:?}",
            raw_candidate
        ));
    }

    let resolved = canonicalize_best_effort(raw_candidate);
    if let Some(reason) = forbidden_host_path_reason(&resolved, lib_path, state_dir) {
        return Err(reason);
    }
    if let Some(reason) = forbidden_host_path_reason(raw_candidate, lib_path, state_dir) {
        return Err(reason);
    }

    for root in allowed_roots {
        if path_is_inside(&resolved, root) {
            // Also verify no symlink along the raw candidate path jumped out and back or dangles outside.
            verify_no_symlink_escape(raw_candidate, root, lib_path, state_dir)?;
            // If raw_candidate's lexical path itself tries to traverse outside root (e.g. symlink inside root),
            // double check resolved target is strictly inside root.
            if !path_is_inside(&resolved, root) {
                return Err(format!(
                    "安全拒绝：路径 `{}` 解析后越界",
                    raw_candidate.display()
                ));
            }
            return Ok((resolved, root.clone()));
        }
    }

    Err(format!(
        "安全拒绝：路径 `{}` 不在任何已授权的 MCP roots / `--allow-root` 白名单目录内",
        raw_candidate.display()
    ))
}

/// Resolve an export destination directory from either `out_dir` (absolute) or `root` + optional
/// relative `sub_dir`. Verifies containment inside allowed roots and rejects symlink escapes.
pub fn resolve_export_dir_in_roots(
    out_dir_opt: Option<&str>,
    root_opt: Option<&str>,
    sub_dir_opt: Option<&str>,
    allowed_roots: &[PathBuf],
    lib_path: &Path,
    state_dir: &Path,
) -> Result<(PathBuf, PathBuf), String> {
    let raw_target: PathBuf = if let Some(od) = out_dir_opt.map(str::trim).filter(|s| !s.is_empty()) {
        let base = PathBuf::from(od);
        if let Some(sub) = sub_dir_opt.map(str::trim).filter(|s| !s.is_empty()) {
            let rel = validate_relative_sub_dir(sub)?;
            base.join(rel)
        } else {
            base
        }
    } else if let Some(r) = root_opt.map(str::trim).filter(|s| !s.is_empty()) {
        let base = if r.starts_with("file://") || r.starts_with("FILE://") {
            parse_file_uri(r)?
        } else {
            PathBuf::from(r)
        };
        if let Some(sub) = sub_dir_opt.map(str::trim).filter(|s| !s.is_empty()) {
            let rel = validate_relative_sub_dir(sub)?;
            base.join(rel)
        } else {
            base
        }
    } else if allowed_roots.len() == 1 {
        let base = allowed_roots[0].clone();
        if let Some(sub) = sub_dir_opt.map(str::trim).filter(|s| !s.is_empty()) {
            let rel = validate_relative_sub_dir(sub)?;
            base.join(rel)
        } else {
            base
        }
    } else {
        return Err("export_to_root 需要指定 out_dir（或 root + 可选 sub_dir）".into());
    };

    let (resolved, matched_root) =
        validate_path_in_roots(&raw_target, allowed_roots, lib_path, state_dir)?;
    if resolved.exists() && !resolved.is_dir() {
        return Err(format!(
            "export_to_root：目标路径已存在但不是目录：{}",
            resolved.display()
        ));
    }
    Ok((resolved, matched_root))
}

fn validate_relative_sub_dir(sub: &str) -> Result<PathBuf, String> {
    if sub.contains('\0') {
        return Err("sub_dir 包含非法 NUL 字节".into());
    }
    let p = Path::new(sub);
    if p.is_absolute() {
        return Err(format!("sub_dir 必须是相对路径，收到 {sub:?}"));
    }
    let mut clean = PathBuf::new();
    for comp in p.components() {
        match comp {
            Component::Normal(s) => clean.push(s),
            Component::CurDir => {}
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(format!("安全拒绝：sub_dir 禁止包含 `..` 或根路径（收到 {sub:?}）"));
            }
        }
    }
    Ok(clean)
}

/// Returns `true` if the extension is rejected by either the `trove_types` SSoT executable
/// blacklist or the extra MCP host-safety script/bundle blacklist.
#[inline]
pub fn is_blocked_executable_ext(ext: &str) -> bool {
    let n = norm_ext(ext);
    if n.is_empty() {
        return false;
    }
    is_rejected_executable_ext(&n)
        || EXTRA_BLOCKED_HOST_EXTS
            .iter()
            .any(|&b| b.eq_ignore_ascii_case(&n))
}

/// Inspect file magic bytes to detect Mach-O, ELF, PE/MZ, or `#!` executable scripts regardless of
/// filename extension.
pub fn has_executable_magic(path: &Path) -> bool {
    let Ok(mut f) = File::open(path) else {
        return false;
    };
    let mut hdr = [0u8; 16];
    let Ok(n) = f.read(&mut hdr) else {
        return false;
    };
    if n < 2 {
        return false;
    }
    // Shebang script (`#!`)
    if hdr[0] == b'#' && hdr[1] == b'!' {
        return true;
    }
    if n >= 4 {
        // ELF
        if &hdr[0..4] == b"\x7FELF" {
            return true;
        }
        // Mach-O 32/64 & Universal Fat binary
        let magic = u32::from_be_bytes([hdr[0], hdr[1], hdr[2], hdr[3]]);
        if matches!(
            magic,
            0xFEED_FACE
                | 0xFEED_FACF
                | 0xCEFA_EDFE
                | 0xCFFA_EDFE
                | 0xCAFE_BABE
                | 0xBEBA_FECA
                | 0xCAFE_BABF
                | 0xBFBA_FECA
        ) {
            return true;
        }
    }
    // Windows PE/MZ header check (`MZ` + valid PE offset or DOS stub signature)
    if hdr[0] == b'M' && hdr[1] == b'Z' && n >= 4 {
        let ext_low = path
            .extension()
            .and_then(|s| s.to_str())
            .map(norm_ext)
            .unwrap_or_default();
        if ext_low.is_empty() || is_blocked_executable_ext(&ext_low) || ext_low == "sys" {
            return true;
        }
    }
    false
}

/// Check a single file candidate for `import_from_root`:
/// 1. Strict `realpath` + `path_is_inside` inside allowed roots (anti-symlink escape)
/// 2. Not cloud-evicted (`is_cloud_evicted_path`)
/// 3. Regular file (not FIFO/device/directory)
/// 4. Not blocked executable extension or executable binary/script magic
pub fn validate_import_file_in_roots(
    raw_file: &Path,
    allowed_roots: &[PathBuf],
    lib_path: &Path,
    state_dir: &Path,
) -> Result<PathBuf, String> {
    let (resolved, _root) = validate_path_in_roots(raw_file, allowed_roots, lib_path, state_dir)?;

    // Check cloud eviction BEFORE opening/reading bytes so we never trigger silent iCloud download.
    if is_cloud_evicted_path(raw_file) || is_cloud_evicted_path(&resolved) {
        return Err(format!(
            "文件仅存于云端（尚未下载到本地），拒绝导入：{}",
            raw_file.display()
        ));
    }

    let md = fs::metadata(&resolved)
        .map_err(|e| format!("无法访问文件 `{}`：{e}", raw_file.display()))?;
    if !md.is_file() {
        return Err(format!("不是常规文件：{}", raw_file.display()));
    }

    let ext = resolved
        .extension()
        .and_then(|s| s.to_str())
        .map(norm_ext)
        .unwrap_or_default();
    if is_blocked_executable_ext(&ext) {
        return Err(format!(
            "安全拒绝：禁止导入可执行/脚本/安装包文件（.{ext}）：{}",
            raw_file.display()
        ));
    }
    if has_executable_magic(&resolved) {
        return Err(format!(
            "安全拒绝：检测到可执行二进制或脚本文件头，拒绝导入：{}",
            raw_file.display()
        ));
    }

    Ok(resolved)
}

// ============================================================================
// Pure-Stdlib `collect_url` URL / SSRF / 184-Extension SSoT Guards (Zero `ureq`)
// ============================================================================

/// Runtime override for local loopback integration tests (aligned with `trove-ingest::ssrf`).
pub fn allow_private_fetch() -> bool {
    std::env::var("TROVE_ALLOW_PRIVATE_FETCH").as_deref() == Ok("1")
}

/// Strict IPv4 public-routable check (1:1 parity with `trove-ingest/src/ssrf.rs`).
pub fn is_public_ipv4(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    if o[0] == 0 || o[0] == 10 || o[0] == 127 || o[0] >= 224 {
        return false;
    }
    if o[0] == 100 && (o[1] & 0xc0) == 64 {
        return false;
    }
    if o[0] == 169 && o[1] == 254 {
        return false;
    }
    if o[0] == 172 && (o[1] & 0xf0) == 16 {
        return false;
    }
    if o[0] == 192 && o[1] == 0 && (o[2] == 0 || o[2] == 2) {
        return false;
    }
    if o[0] == 192 && o[1] == 168 {
        return false;
    }
    if o[0] == 198 && (o[1] == 18 || o[1] == 19) {
        return false;
    }
    if o[0] == 198 && o[1] == 51 && o[2] == 100 {
        return false;
    }
    if o[0] == 203 && o[1] == 0 && o[2] == 113 {
        return false;
    }
    true
}

/// Strict IPv6 public-routable check (blocks loopback, ULA, link-local, multicast,
/// IPv4-mapped/compatible, NAT64 `64:ff9b::/96`, and documentation `2001:db8::/32`).
pub fn is_public_ipv6(ip: Ipv6Addr) -> bool {
    if let Some(v4) = ip.to_ipv4_mapped() {
        return is_public_ipv4(v4);
    }
    let seg = ip.segments();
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
    // Link-local `fe80::/10` & deprecated site-local `fec0::/10`
    if (seg[0] & 0xffc0) == 0xfe80 || (seg[0] & 0xffc0) == 0xfec0 {
        return false;
    }
    // Documentation `2001:db8::/32`
    if seg[0] == 0x2001 && seg[1] == 0x0db8 {
        return false;
    }
    true
}

#[inline]
pub fn is_public_ip(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v4) => is_public_ipv4(v4),
        IpAddr::V6(v6) => is_public_ipv6(v6),
    }
}

/// Extract `(scheme_lower, host_lower, port, path_str, query_opt)` from an `http(s)://` URL.
/// Rejects non-http(s) schemes, control chars, userinfo (`user:pass@`), and invalid ports.
pub fn parse_http_url_parts(raw: &str) -> Result<(&'static str, String, u16, String, Option<String>), String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("URL 不能为空".into());
    }
    if trimmed.len() > 8192 {
        return Err("URL 过长（上限 8192 字符）".into());
    }
    if trimmed.chars().any(|c| c.is_control() || c.is_whitespace()) {
        return Err("URL 包含非法空白或控制字符".into());
    }
    let (scheme, default_port, rest) = if let Some(r) = trimmed
        .strip_prefix("https://")
        .or_else(|| trimmed.strip_prefix("HTTPS://"))
    {
        ("https", 443u16, r)
    } else if let Some(r) = trimmed
        .strip_prefix("http://")
        .or_else(|| trimmed.strip_prefix("HTTP://"))
    {
        ("http", 80u16, r)
    } else {
        return Err(format!(
            "安全拒绝：collect_url 仅允许 http:// 或 https:// 协议（收到 {trimmed:?}）"
        ));
    };

    let without_frag = rest.split('#').next().unwrap_or(rest);
    let (authority_and_path, query) = match without_frag.split_once('?') {
        Some((ap, q)) => (ap, Some(q.to_string())),
        None => (without_frag, None),
    };
    let (authority, path_str) = match authority_and_path.find('/') {
        Some(idx) => (&authority_and_path[..idx], &authority_and_path[idx..]),
        None => (authority_and_path, "/"),
    };
    if authority.is_empty() {
        return Err(format!("URL 缺少主机名：{trimmed:?}"));
    }
    if authority.contains('@') {
        return Err("安全拒绝：collect_url 禁止 URL 携带内嵌凭证（user:pass@）".into());
    }

    let (host, port) = if authority.starts_with('[') {
        let Some(end_bracket) = authority.find(']') else {
            return Err(format!("IPv6 主机格式非法：{authority:?}"));
        };
        let host_inner = &authority[1..end_bracket];
        let after = &authority[end_bracket + 1..];
        let port = if after.is_empty() {
            default_port
        } else if let Some(p_str) = after.strip_prefix(':') {
            p_str
                .parse::<u16>()
                .ok()
                .filter(|&p| p > 0)
                .ok_or_else(|| format!("URL 端口非法：{after:?}"))?
        } else {
            return Err(format!("URL 主机格式非法：{authority:?}"));
        };
        (host_inner.to_ascii_lowercase(), port)
    } else if let Some((h, p_str)) = authority.rsplit_once(':') {
        let port = p_str
            .parse::<u16>()
            .ok()
            .filter(|&p| p > 0)
            .ok_or_else(|| format!("URL 端口非法：{p_str:?}"))?;
        (h.to_ascii_lowercase(), port)
    } else {
        (authority.to_ascii_lowercase(), default_port)
    };

    if host.is_empty() || host.contains('\\') {
        return Err(format!("URL 主机名非法：{authority:?}"));
    }

    Ok((scheme, host, port, path_str.to_string(), query))
}

/// Validate a remote URL for `collect_url` (zero `ureq`, pure stdlib + `trove_types` 184-ext SSoT):
/// - Strict `http://` or `https://` scheme
/// - Literal IP / localhost / `.local` / DNS public-IP SSRF guard (respects `TROVE_ALLOW_PRIVATE_FETCH=1`)
/// - Extension executable blacklist + `trove_types` 184-extension SSoT check when explicit extension present
///
/// `resolve_dns`: when `true` (used for real execution, and optionally preview), resolves hostname
/// via `ToSocketAddrs` and rejects any non-public resolved IP.
pub fn validate_collect_url(raw_url: &str, resolve_dns: bool) -> Result<String, String> {
    let (_scheme, host, port, path_str, query) = parse_http_url_parts(raw_url)?;
    let allow_priv = allow_private_fetch();

    if !allow_priv {
        if host == "localhost"
            || host.ends_with(".localhost")
            || host.ends_with(".local")
            || host.ends_with(".internal")
            || host == "metadata.google.internal"
        {
            return Err(format!("SSRF 拦截：禁止采集本机或内网主机 {host:?}"));
        }
        if let Ok(ip) = host.parse::<IpAddr>() {
            if !is_public_ip(ip) {
                return Err(format!("SSRF 拦截：禁止采集私有/回环/保留 IP `{ip}`"));
            }
        } else if resolve_dns {
            if let Ok(addrs) = (host.as_str(), port).to_socket_addrs() {
                let mut saw_any = false;
                for sa in addrs {
                    saw_any = true;
                    if !is_public_ip(sa.ip()) {
                        return Err(format!(
                            "SSRF 拦截：域名 `{host}` 解析到私有/保留 IP `{}`",
                            sa.ip()
                        ));
                    }
                }
                if !saw_any {
                    return Err(format!("无法解析域名 `{host}`"));
                }
            }
        }
    }

    // Check explicit path extension against executable blacklist & 184-ext creative SSoT.
    if let Some(last_seg) = path_str.rsplit('/').next().filter(|s| !s.is_empty()) {
        if let Some((_, raw_ext)) = last_seg.rsplit_once('.') {
            let ext = norm_ext(raw_ext);
            if !ext.is_empty() && ext.len() <= 16 && ext.chars().all(|c| c.is_ascii_alphanumeric()) {
                if is_blocked_executable_ext(&ext) {
                    return Err(format!(
                        "安全拒绝：禁止通过 collect_url 下载可执行/脚本文件（.{ext}）"
                    ));
                }
                // Allow standard creative extensions (184-ext SSoT) and common web page / CDN endpoints
                // (e.g. `.html`, `.htm`, `.php`? No, reject `.php`/`.asp`? Keep `.html`/`.htm` or creative exts!).
                let allowed_ext = ext_code_lower(&ext) > 0
                    || is_supported_creative_ext(&ext)
                    || matches!(ext.as_str(), "jpeg" | "jpg" | "png" | "webp" | "avif" | "heic" | "gif");
                if !allowed_ext {
                    return Err(format!(
                        "安全拒绝：扩展名 `.{ext}` 不在 Trove 184 项支持的创意媒体白名单内"
                    ));
                }
            }
        }
    }

    // Also inspect `format=` / `fm=` query params against executable blacklist.
    if let Some(ref qs) = query {
        for pair in qs.split('&') {
            if let Some((k, v)) = pair.split_once('=') {
                if matches!(k.to_ascii_lowercase().as_str(), "format" | "fm" | "ext") {
                    let ext = norm_ext(v);
                    if is_blocked_executable_ext(&ext) {
                        return Err(format!(
                            "安全拒绝：URL 查询参数包含被禁可执行扩展名 `.{ext}`"
                        ));
                    }
                }
            }
        }
    }

    Ok(raw_url.trim().to_string())
}
