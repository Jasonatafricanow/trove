//! Unified `trove` CLI entry point for Raycast, Apple Shortcuts, shell pipelines, and automation.
//!
//! Subcommands:
//!   search    Query assets across `.trovelib`, In-Place, or Eagle `.library`
//!   semantic  Natural-language semantic search via running GUI ANE engine (with lexical fallback)
//!   collect   Collect a web URL or bookmark into the active library via loopback GUI / offline store
//!   action    List or execute any registered Trove write/query action (safe dry-run by default)
//!   open      Open a library, asset (`trove://item/<id>`), folder, or reveal file in Finder
//!   import    Import files or directory trees into a library
//!   export    Transcode/resize assets (incl. 10-bit HEIC/AVIF/HDR/animated) or anti-lock-in (`dir` / `eagle`)
//!   migrate   Convert Eagle `.library`, In-Place folder, or `.eaglepack` into `.trovelib`
//!   pack      Stream-pack a `.trovelib` (full or subset) into a `.trovepack` archive
//!   unpack    Stream-unpack & SHA-256 verify a `.trovepack` archive into `.trovelib`
//!   health    Run SQLite integrity, FK, sync-conflict, orphan-media, and optional SHA-256 bit-rot checks
//!   compact   Prune undo log, truncate WAL, and `VACUUM` a catalog database
//!   mcp       Launch the sibling `trove-mcp` MCP server (forwards all args)
//!   serve     Launch the sibling `trove-server` HTTP/SSE server (forwards all args)

use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::io::{Read, Write};
use std::net::{SocketAddr, TcpStream};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
use std::time::Duration;
use trove_core::platform::state_dir_default;
use trove_core::query::QueryParams;
use trove_core::Library;
use trove_migrate::{
    export_library_to_directory, export_trovelib_to_eagle, inspect_trovepack,
    pack_trovelib_to_trovepack, run_migrate_cli, unpack_trovepack_to_trovelib, DirExportOptions,
    EagleExportOptions, FileCopyMode, TrovePackOptions, TroveUnpackOptions,
};
use trove_store::{
    load_inplace_registry, probe_library, BitRotCheckOptions, InPlaceOpenOptions, LibraryKind,
    Store, VirtualAssetCreate,
};
use trove_write::actions::catalog::list_actions;
use trove_write::actions::dispatch::run_action_with_lib;
use trove_write::export::{
    execute_export_transform, normalize_color_profile, normalize_format, preview_export_transform,
    validate_out_dir, ExportOptions,
};
use trove_write::files::{import_files_with_lib, import_tree_with_lib};

const CLI_VERSION: &str = env!("CARGO_PKG_VERSION");

fn global_usage() -> &'static str {
    concat!(
        "trove — Unified CLI for Trove Native DAM\n",
        "\n",
        "Usage:\n",
        "  trove <command> [options]\n",
        "\n",
        "Library Discovery (automatic when <LIB> / --lib is omitted):\n",
        "  1. TROVE_LIBRARY env var\n",
        "  2. Running GUI discovery (STATE_DIR/ingest-runtime.json)\n",
        "  3. Last opened / recent libraries (library.txt, recent-libraries.json, inplace_registry.json)\n",
        "\n",
        "Commands:\n",
        "  search    Query assets in .trovelib / In-Place / Eagle .library\n",
        "  semantic  Natural-language semantic search via running GUI ANE (auto lexical fallback)\n",
        "  collect   Collect a web URL or bookmark into the active library\n",
        "  action    List or run any Trove action (safe dry-run preview unless --apply)\n",
        "  open      Open library, item, folder, or search in Trove GUI (or --reveal in Finder)\n",
        "  import    Import files or folder trees into a library\n",
        "  export    Export assets (original|jpeg|png|webp|heic|heic10|avif|heics) or full library (dir|eagle)\n",
        "  migrate   Migrate Eagle .library, In-Place folder, or .eaglepack to .trovelib\n",
        "  pack      Stream-pack .trovelib (full or subset) into .trovepack\n",
        "  unpack    Stream-unpack & verify .trovepack into .trovelib\n",
        "  health    Check catalog integrity, FKs, sync conflicts, orphan media & bit-rot (--verify-sha256)\n",
        "  compact   Prune undo log, truncate WAL, and VACUUM SQLite catalog\n",
        "  mcp       Start trove-mcp MCP server (forwards all trailing arguments)\n",
        "  serve     Start trove-server HTTP/SSE server (forwards all trailing arguments)\n",
        "\n",
        "Global Options:\n",
        "  -h, --help      Show help (use `trove <command> --help` for subcommand usage)\n",
        "  -V, --version   Show CLI version"
    )
}

#[derive(Debug)]
struct CliOutput {
    exit_code: u8,
    stdout: String,
    stderr: String,
}

impl CliOutput {
    fn ok(stdout: impl Into<String>) -> Self {
        Self {
            exit_code: 0,
            stdout: stdout.into(),
            stderr: String::new(),
        }
    }

    fn err(code: u8, msg: impl Into<String>, as_json: bool) -> Self {
        let m = msg.into();
        if as_json {
            Self {
                exit_code: code,
                stdout: json!({"ok": false, "error": m}).to_string(),
                stderr: String::new(),
            }
        } else {
            Self {
                exit_code: code,
                stdout: String::new(),
                stderr: m,
            }
        }
    }
}

fn take_val(
    args: &[String],
    idx: &mut usize,
    inline: Option<&str>,
    flag: &str,
) -> Result<String, String> {
    if let Some(v) = inline {
        if v.is_empty() {
            return Err(format!("error: {flag} requires a non-empty value"));
        }
        return Ok(v.to_string());
    }
    *idx += 1;
    match args.get(*idx) {
        Some(v) => Ok(v.clone()),
        None => Err(format!("error: {flag} requires a value")),
    }
}

fn split_flag(raw: &str) -> (&str, Option<&str>) {
    match raw.split_once('=') {
        Some((k, v)) if k.starts_with("--") => (k, Some(v)),
        _ => (raw, None),
    }
}

fn split_csv(raw: &str) -> Vec<String> {
    raw.split(',')
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .collect()
}

fn extract_count_field(val: &Value, key: &str) -> usize {
    let read_v = |v: &Value| -> Option<usize> {
        v.as_u64()
            .map(|n| n as usize)
            .or_else(|| v.as_array().map(|a| a.len()))
    };
    val.get(key)
        .and_then(read_v)
        .or_else(|| val.pointer(&format!("/result/{key}")).and_then(read_v))
        .or_else(|| val.get("count").and_then(|v| v.as_u64()).map(|n| n as usize))
        .or_else(|| val.pointer("/result/count").and_then(|v| v.as_u64()).map(|n| n as usize))
        .unwrap_or(0)
}

#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
struct CliRuntimeDiscovery {
    #[allow(dead_code)]
    #[serde(default)]
    pid: u32,
    #[serde(default = "default_loopback_host")]
    host: String,
    port: u16,
    #[serde(default)]
    library_path: Option<String>,
    #[allow(dead_code)]
    #[serde(default)]
    auth_required: bool,
    #[serde(default)]
    token: Option<String>,
}

fn default_loopback_host() -> String {
    "127.0.0.1".to_string()
}

fn read_runtime_discovery(state_dir: &Path) -> Option<CliRuntimeDiscovery> {
    let raw = std::fs::read(state_dir.join("ingest-runtime.json")).ok()?;
    serde_json::from_slice(&raw).ok()
}

fn looks_like_known_library(p: &Path, state_dir: &Path) -> bool {
    if !p.exists() {
        return false;
    }
    let probed = probe_library(p, Some(state_dir));
    matches!(
        probed.library_kind,
        LibraryKind::TroveManaged | LibraryKind::InPlace | LibraryKind::EagleLegacy
    )
}

/// Automatically discover the active library when `--lib` / `<LIB>` is omitted:
/// 1. Explicit path -> 2. `TROVE_LIBRARY` env -> 3. `STATE_DIR/ingest-runtime.json` (`libraryPath`)
/// -> 4. `STATE_DIR/library.txt` -> 5. `STATE_DIR/recent-libraries.json` -> 6. `STATE_DIR/inplace-registry.json`.
fn resolve_library_path(
    explicit: Option<PathBuf>,
    state_dir: Option<&Path>,
) -> Result<PathBuf, String> {
    if let Some(p) = explicit {
        return Ok(p);
    }
    let eff_state = state_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| state_dir_default(None));

    if let Ok(env_lib) = std::env::var("TROVE_LIBRARY") {
        let trimmed = env_lib.trim();
        if !trimmed.is_empty() {
            let cand = PathBuf::from(trimmed);
            if cand.exists() {
                return Ok(cand);
            }
        }
    }

    if let Some(disc) = read_runtime_discovery(&eff_state) {
        if let Some(lp) = disc.library_path.as_deref().map(str::trim).filter(|s| !s.is_empty()) {
            let cand = PathBuf::from(lp);
            if cand.exists() {
                return Ok(cand);
            }
        }
    }

    if let Ok(raw) = std::fs::read_to_string(eff_state.join("library.txt")) {
        if let Some(line) = raw.lines().map(str::trim).find(|s| !s.is_empty()) {
            let cand = PathBuf::from(line);
            if cand.exists() {
                return Ok(cand);
            }
        }
    }

    if let Ok(raw) = std::fs::read(eff_state.join("recent-libraries.json")) {
        if let Ok(Value::Array(entries)) = serde_json::from_slice::<Value>(&raw) {
            for ent in entries {
                if let Some(p_str) = ent
                    .get("path")
                    .or_else(|| ent.get("libraryPath"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    let cand = PathBuf::from(p_str);
                    if cand.exists() {
                        return Ok(cand);
                    }
                }
            }
        }
    }

    let reg = load_inplace_registry(&eff_state);
    if !reg.roots.is_empty() {
        let mut entries = reg.roots;
        entries.sort_by(|a, b| b.updated_at_ms.cmp(&a.updated_at_ms));
        for ent in entries {
            let cand = PathBuf::from(ent.abs_path.trim());
            if cand.exists() {
                return Ok(cand);
            }
        }
    }

    Err(
        "no library specified and auto-discovery found no active or recent library (pass --lib <PATH> or open a library in TroveNative.app)"
            .to_string(),
    )
}

fn parse_loopback_gui_url(raw: &str) -> Result<(String, u16), String> {
    let trimmed = raw.trim();
    let rest = trimmed
        .strip_prefix("http://")
        .or_else(|| trimmed.strip_prefix("HTTP://"))
        .ok_or_else(|| format!("--gui-url only accepts loopback http://127.0.0.1:<port> (got {raw:?})"))?;
    let hostport = rest.split('/').next().unwrap_or("").trim();
    let Some((host, Some(port))) = trove_core::net_guard::parse_host_port(hostport) else {
        return Err(format!("invalid --gui-url host:port: {raw:?}"));
    };
    if !matches!(host.as_str(), "127.0.0.1" | "localhost" | "[::1]") {
        return Err(format!("refusing non-loopback --gui-url host {host:?}"));
    }
    if port == 0 {
        return Err("--gui-url port cannot be 0".into());
    }
    Ok((host, port))
}

fn resolve_gui_endpoint(
    gui_url: Option<&str>,
    token_override: Option<&str>,
    state_dir: &Path,
) -> Result<(String, u16, Option<String>), String> {
    if let Some(raw) = gui_url {
        let (host, port) = parse_loopback_gui_url(raw)?;
        let tok = token_override
            .map(str::to_string)
            .or_else(|| read_runtime_discovery(state_dir).and_then(|d| d.token));
        return Ok((host, port, tok));
    }
    let Some(disc) = read_runtime_discovery(state_dir) else {
        return Err(format!(
            "TroveNative.app loopback endpoint not found ({})",
            state_dir.join("ingest-runtime.json").display()
        ));
    };
    let host = if matches!(disc.host.as_str(), "127.0.0.1" | "localhost" | "[::1]") {
        disc.host
    } else {
        "127.0.0.1".to_string()
    };
    if disc.port == 0 {
        return Err("invalid port 0 in ingest-runtime.json".into());
    }
    let tok = token_override.map(str::to_string).or(disc.token);
    Ok((host, disc.port, tok))
}

fn post_loopback_json(
    host: &str,
    port: u16,
    path: &str,
    token: Option<&str>,
    body: &Value,
) -> Result<(u16, Value), String> {
    let connect_host = if host == "localhost" { "127.0.0.1" } else { host };
    let addr: SocketAddr = format!("{connect_host}:{port}")
        .parse()
        .map_err(|e| format!("invalid loopback address {connect_host}:{port}: {e}"))?;
    let mut stream = TcpStream::connect_timeout(&addr, Duration::from_secs(2))
        .map_err(|e| format!("failed connecting to Trove GUI at {connect_host}:{port}: {e}"))?;
    let _ = stream.set_read_timeout(Some(Duration::from_secs(20)));
    let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));

    let body_bytes = serde_json::to_vec(body).map_err(|e| format!("json encode: {e}"))?;
    let mut req = format!(
        "POST {path} HTTP/1.1\r\nHost: {connect_host}:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n",
        body_bytes.len()
    );
    if let Some(tok) = token.map(str::trim).filter(|s| !s.is_empty()) {
        let clean: String = tok.chars().filter(|&c| c != '\r' && c != '\n').collect();
        if !clean.is_empty() {
            req.push_str(&format!("X-Trove-Token: {clean}\r\n"));
        }
    }
    req.push_str("\r\n");

    let mut frame = Vec::with_capacity(req.len() + body_bytes.len());
    frame.extend_from_slice(req.as_bytes());
    frame.extend_from_slice(&body_bytes);

    stream
        .write_all(&frame)
        .and_then(|_| stream.flush())
        .map_err(|e| format!("loopback write failed: {e}"))?;

    let mut raw = Vec::new();
    let mut buf = [0u8; 8192];
    const MAX_RESP: usize = 8 * 1024 * 1024;
    loop {
        match stream.read(&mut buf) {
            Ok(0) => break,
            Ok(n) => {
                if raw.len().saturating_add(n) > MAX_RESP {
                    return Err("loopback HTTP response exceeded 8 MiB limit".into());
                }
                raw.extend_from_slice(&buf[..n]);
            }
            Err(e) => return Err(format!("loopback read failed: {e}")),
        }
    }
    let split_pos = raw
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .ok_or_else(|| "malformed HTTP response from Trove GUI".to_string())?;
    let header_str = std::str::from_utf8(&raw[..split_pos]).unwrap_or("");
    let status_code = header_str
        .lines()
        .next()
        .and_then(|l| l.split_whitespace().nth(1))
        .and_then(|s| s.parse::<u16>().ok())
        .unwrap_or(500);
    let body_slice = &raw[split_pos + 4..];
    let parsed = serde_json::from_slice::<Value>(body_slice)
        .unwrap_or_else(|_| json!({"raw": String::from_utf8_lossy(body_slice)}));
    Ok((status_code, parsed))
}

fn url_encode_component(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    for b in raw.as_bytes() {
        let keep = b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~');
        if keep {
            out.push(*b as char);
        } else {
            out.push_str(&format!("%{:02X}", b));
        }
    }
    out
}

fn open_store_auto(lib_path: &Path, state_dir: Option<&Path>) -> Result<Store, String> {
    let eff_state = state_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| state_dir_default(None));
    let probed = probe_library(lib_path, Some(&eff_state));
    match probed.library_kind {
        LibraryKind::TroveManaged => Store::open_managed(lib_path).map_err(|e| e.to_string()),
        LibraryKind::InPlace => Store::open_inplace_in_state_dir(
            lib_path,
            &eff_state,
            &InPlaceOpenOptions {
                initial_scan: Some(false),
                library_id: probed.library_id,
                ..Default::default()
            },
        )
        .map_err(|e| e.to_string()),
        LibraryKind::EagleLegacy => Err(
            "library is an Eagle legacy .library without a Trove SQLite catalog (migrate first or use supported Eagle subcommands)".to_string(),
        ),
        LibraryKind::PlainDir => Err(format!(
            "unrecognized library path (not .trovelib / registered In-Place): {}",
            lib_path.display()
        )),
    }
}

// ============================================================================
// Subcommand: search
// ============================================================================

fn cmd_search(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove search [LIB] [QUERY] [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --q <QUERY>          Full-text / operator search expression (tag:, ext:, star:, camera:, etc.)\n",
        "  --folder <ID>        Filter by folder ID (includes descendants)\n",
        "  --tag <TAG>          Filter by tag\n",
        "  --ext <EXT>          Filter by extension (e.g. png, jpg, mp4)\n",
        "  --sort <SORT>        Sort key (default: btime_desc; e.g. mtime_desc, name_asc, star_desc, size_desc)\n",
        "  --limit <N>          Maximum rows returned (default: 50)\n",
        "  --offset <N>         Pagination offset (default: 0)\n",
        "  --untagged           Only untagged items\n",
        "  --unfiled            Only items with no folders\n",
        "  --deleted            Only trashed items\n",
        "  --include-deleted    Include trashed items\n",
        "  --missing            Only items with missing source files\n",
        "  --state-dir <PATH>   Override STATE_DIR (for In-Place libraries & auto-discovery)\n",
        "  --json               Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut positionals: Vec<String> = Vec::new();
    let mut q: Option<String> = None;
    let mut folder: Option<String> = None;
    let mut tag: Option<String> = None;
    let mut ext: Option<String> = None;
    let mut sort = "btime_desc".to_string();
    let mut limit: usize = 50;
    let mut offset: usize = 0;
    let mut untagged = false;
    let mut unfiled = false;
    let mut deleted_only = false;
    let mut include_deleted = false;
    let mut missing = false;
    let mut state_dir: Option<PathBuf> = None;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--q" | "-q" => match take_val(args, &mut i, inline, "--q") {
                Ok(v) => q = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--folder" => match take_val(args, &mut i, inline, "--folder") {
                Ok(v) => folder = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--tag" => match take_val(args, &mut i, inline, "--tag") {
                Ok(v) => tag = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--ext" => match take_val(args, &mut i, inline, "--ext") {
                Ok(v) => ext = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--sort" => match take_val(args, &mut i, inline, "--sort") {
                Ok(v) => sort = v,
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--limit" => match take_val(args, &mut i, inline, "--limit") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => limit = n,
                    Err(_) => return CliOutput::err(2, format!("invalid --limit '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--offset" => match take_val(args, &mut i, inline, "--offset") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => offset = n,
                    Err(_) => return CliOutput::err(2, format!("invalid --offset '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--untagged" => untagged = true,
            "--unfiled" => unfiled = true,
            "--deleted" => deleted_only = true,
            "--include-deleted" => include_deleted = true,
            "--missing" => missing = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') => {
                positionals.push(other.to_string());
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));
    match positionals.as_slice() {
        [] => {}
        [p0] => {
            if lib_path.is_none() {
                let p = Path::new(p0);
                if looks_like_known_library(p, &eff_state)
                    || q.is_some()
                    || p0.ends_with(".trovelib")
                    || p0.ends_with(".library")
                {
                    lib_path = Some(PathBuf::from(p0));
                } else {
                    q = Some(p0.clone());
                }
            } else if q.is_none() {
                q = Some(p0.clone());
            } else {
                return CliOutput::err(2, format!("unexpected argument '{p0}'\n\n{usage}"), as_json);
            }
        }
        [p0, p1] if lib_path.is_none() && q.is_none() => {
            lib_path = Some(PathBuf::from(p0));
            q = Some(p1.clone());
        }
        _ => {
            return CliOutput::err(
                2,
                format!("too many positional arguments\n\n{usage}"),
                as_json,
            );
        }
    }

    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };

    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
    };

    let qp = QueryParams {
        folder: folder.as_deref(),
        tag: tag.as_deref(),
        ext: ext.as_deref(),
        q: q.as_deref(),
        sort: &sort,
        offset,
        limit: Some(limit),
        include_deleted,
        deleted_only,
        untagged,
        unfiled,
        ids: None,
        missing,
        conditions: None,
        need_bytes: true,
        mcp_context: false,
        count_only: false,
    };

    let (items, total, total_bytes) = lib.query_ex(&qp);
    if as_json {
        let rows: Vec<Value> = items
            .iter()
            .map(|r| {
                json!({
                    "id": r.id,
                    "name": r.name,
                    "ext": r.ext,
                    "size": r.size,
                    "width": r.width,
                    "height": r.height,
                    "star": r.star,
                    "triage": r.triage,
                    "tags": r.tags,
                    "folders": r.folders,
                    "url": r.url,
                    "annotation": r.annotation,
                    "btime": r.btime,
                    "mtime": r.mtime,
                    "isDeleted": r.is_deleted,
                    "path": r.original.as_ref().map(|p| p.to_string_lossy().into_owned()),
                })
            })
            .collect();
        let out = json!({
            "ok": true,
            "total": total,
            "returned": rows.len(),
            "offset": offset,
            "totalBytes": total_bytes,
            "items": rows,
        });
        CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
    } else {
        let mut lines = Vec::with_capacity(items.len() + 1);
        lines.push(format!(
            "Found {total} items (showing {}..{} of {total}, {total_bytes} bytes):",
            offset.min(total),
            (offset + items.len()).min(total)
        ));
        for r in &items {
            let p_str = r
                .original
                .as_ref()
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_else(|| "-".to_string());
            lines.push(format!(
                "{}\t{}\t{}\t★{}\t[{}]\t{}",
                r.id,
                r.name,
                r.ext,
                r.star.unwrap_or(0),
                r.tags.join(","),
                p_str
            ));
        }
        CliOutput::ok(lines.join("\n"))
    }
}

// ============================================================================
// Subcommand: import
// ============================================================================

fn cmd_import(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove import [LIB] <PATH>... [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --folder <ID>        Target folder ID\n",
        "  --tags <t1,t2,...>   Comma-separated tags to attach\n",
        "  --move               Move source files instead of copying\n",
        "  --tree               Import a directory recursively preserving subfolder hierarchy\n",
        "  --force              Bypass Eagle 41595/vnode write-guard (opt-in override)\n",
        "  --dry-run            Preview import without modifying the library\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --json               Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut positionals: Vec<String> = Vec::new();
    let mut folder_id: Option<String> = None;
    let mut tags: Vec<String> = Vec::new();
    let mut move_src = false;
    let mut tree_mode = false;
    let mut force = false;
    let mut dry_run = false;
    let mut state_dir: Option<PathBuf> = None;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--folder" => match take_val(args, &mut i, inline, "--folder") {
                Ok(v) => folder_id = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--tags" => match take_val(args, &mut i, inline, "--tags") {
                Ok(v) => tags.extend(split_csv(&v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--move" => move_src = true,
            "--tree" => tree_mode = true,
            "--force" => force = true,
            "--dry-run" => dry_run = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') => {
                positionals.push(other.to_string());
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));
    let sources: Vec<String> = if lib_path.is_none() {
        if let Some(first) = positionals.first() {
            if looks_like_known_library(Path::new(first), &eff_state)
                || first.ends_with(".trovelib")
                || first.ends_with(".library")
            {
                lib_path = Some(PathBuf::from(first));
                positionals[1..].to_vec()
            } else {
                positionals
            }
        } else {
            Vec::new()
        }
    } else {
        positionals
    };

    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };
    if sources.is_empty() {
        return CliOutput::err(2, format!("missing source file/directory path(s)\n\n{usage}"), as_json);
    }

    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
    };

    if dry_run {
        let missing: Vec<&String> = sources.iter().filter(|p| !Path::new(p).exists()).collect();
        if !missing.is_empty() {
            return CliOutput::err(
                1,
                format!("source path(s) do not exist: {:?}", missing),
                as_json,
            );
        }
        let preview = json!({
            "ok": true,
            "dryRun": true,
            "library": lib_p.to_string_lossy(),
            "tree": tree_mode,
            "move": move_src,
            "folder": folder_id,
            "tags": tags,
            "paths": sources,
        });
        return if as_json {
            CliOutput::ok(serde_json::to_string_pretty(&preview).unwrap_or_default())
        } else {
            CliOutput::ok(format!(
                "[dry-run] Would import {} source path(s) into '{}'",
                sources.len(),
                lib_p.display()
            ))
        };
    }

    let tags_slice: Option<&[String]> = if tags.is_empty() { None } else { Some(&tags) };
    let result = if tree_mode {
        if sources.len() != 1 {
            return CliOutput::err(
                2,
                "--tree requires exactly one source directory path",
                as_json,
            );
        }
        import_tree_with_lib(
            &lib_p,
            Some(&lib),
            Path::new(&sources[0]),
            folder_id.as_deref(),
            tags_slice,
            None,
            force,
            move_src,
            false,
        )
    } else {
        import_files_with_lib(
            &lib_p,
            Some(&lib),
            &sources,
            folder_id.as_deref(),
            tags_slice,
            None,
            force,
            move_src,
            false,
            None,
        )
    };

    match result {
        Ok(val) => {
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&val).unwrap_or_default())
            } else {
                let imported = extract_count_field(&val, "imported");
                CliOutput::ok(format!("Imported {imported} item(s) into '{}'", lib_p.display()))
            }
        }
        Err(e) => CliOutput::err(1, format!("import failed: {e}"), as_json),
    }
}

// ============================================================================
// Subcommand: export
// ============================================================================

fn cmd_export(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove export [LIB] --out <DIR> [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>               Target library (auto-discovered if omitted)\n",
        "  --out <DIR>                Destination directory (must lie outside the library)\n",
        "  --format <FMT>             original (default) | jpeg | png | webp | heic | heic10 | avif | heics | dir | eagle\n",
        "                             ('dir' exports .trovelib, In-Place, or Eagle .library to folder tree + .xmp;\n",
        "                              'eagle' exports .trovelib to Eagle .library)\n",
        "  --ids <id1,id2,...>        Explicit comma-separated item IDs to export\n",
        "  --folder <ID>              Export items matching folder ID\n",
        "  --tag <TAG>                Export items matching tag\n",
        "  --q <QUERY>                Export items matching search query\n",
        "  --all                      Export all active items\n",
        "  --max-size <PX>            Max longest edge in pixels (aspect-preserving downscale)\n",
        "  --quality <1..100>         Encoder quality for lossy formats\n",
        "  --preserve-folders         Mirror folder hierarchy in output directory\n",
        "  --strip-metadata           Strip EXIF/GPS/AI metadata during image transcode\n",
        "  --color-profile <PROF>     preserve (default) | srgb | p3\n",
        "  --template <FMT>           Filename template ({name}, {date}, {camera}, {seq}, {w}, {h}, {id})\n",
        "  --no-xmp                   Disable .xmp sidecar generation for `--format dir`\n",
        "  --include-deleted          Include trashed items (for `--format dir`)\n",
        "  --mode <MODE>              File placement mode for dir/eagle export: clonefile|hardlink|copy\n",
        "  --dry-run                  Preview export without writing files\n",
        "  --state-dir <PATH>         Override STATE_DIR\n",
        "  --json                     Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut out_dir: Option<PathBuf> = None;
    let mut format = "original".to_string();
    let mut ids: Vec<String> = Vec::new();
    let mut folder: Option<String> = None;
    let mut tag: Option<String> = None;
    let mut q: Option<String> = None;
    let mut export_all = false;
    let mut max_size: Option<u32> = None;
    let mut quality: Option<u8> = None;
    let mut preserve_folders = false;
    let mut strip_metadata = false;
    let mut color_profile = "preserve".to_string();
    let mut template: Option<String> = None;
    let mut write_xmp = true;
    let mut include_deleted = false;
    let mut file_mode = FileCopyMode::CloneFile;
    let mut dry_run = false;
    let mut state_dir: Option<PathBuf> = None;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--out" | "-o" => match take_val(args, &mut i, inline, "--out") {
                Ok(v) => out_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--format" | "-f" => match take_val(args, &mut i, inline, "--format") {
                Ok(v) => format = v.to_ascii_lowercase(),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--ids" => match take_val(args, &mut i, inline, "--ids") {
                Ok(v) => ids.extend(split_csv(&v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--folder" => match take_val(args, &mut i, inline, "--folder") {
                Ok(v) => folder = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--tag" => match take_val(args, &mut i, inline, "--tag") {
                Ok(v) => tag = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--q" => match take_val(args, &mut i, inline, "--q") {
                Ok(v) => q = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--max-size" => match take_val(args, &mut i, inline, "--max-size") {
                Ok(v) => match v.parse::<u32>() {
                    Ok(n) => max_size = Some(n),
                    Err(_) => return CliOutput::err(2, format!("invalid --max-size '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--quality" => match take_val(args, &mut i, inline, "--quality") {
                Ok(v) => match v.parse::<u8>() {
                    Ok(n) => quality = Some(n),
                    Err(_) => return CliOutput::err(2, format!("invalid --quality '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--color-profile" => match take_val(args, &mut i, inline, "--color-profile") {
                Ok(v) => color_profile = v,
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--template" => match take_val(args, &mut i, inline, "--template") {
                Ok(v) => template = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--mode" => match take_val(args, &mut i, inline, "--mode") {
                Ok(v) => match FileCopyMode::parse(&v) {
                    Some(m) => file_mode = m,
                    None => return CliOutput::err(2, format!("invalid --mode '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--all" => export_all = true,
            "--preserve-folders" => preserve_folders = true,
            "--strip-metadata" => strip_metadata = true,
            "--no-xmp" => write_xmp = false,
            "--include-deleted" => include_deleted = true,
            "--dry-run" => dry_run = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') && lib_path.is_none() => {
                lib_path = Some(PathBuf::from(other));
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let Some(out_p) = out_dir else {
        return CliOutput::err(2, format!("--out is required\n\n{usage}"), as_json);
    };
    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };

    // Anti-lock-in whole-library exports: `--format dir` and `--format eagle`
    if format == "dir" || format == "directory" {
        let opts = DirExportOptions {
            file_mode,
            write_xmp_sidecars: write_xmp,
            include_deleted,
            dry_run,
        };
        return match export_library_to_directory(&lib_p, &out_p, opts, state_dir.as_deref()) {
            Ok(rep) => {
                if as_json {
                    CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
                } else {
                    CliOutput::ok(format!(
                        "Exported directory '{}' -> '{}' ({} items, {} xmp sidecars, {} missing) in {} ms",
                        rep.src_path,
                        rep.dst_path,
                        rep.exported_items,
                        rep.xmp_written,
                        rep.missing_files,
                        rep.elapsed_ms
                    ))
                }
            }
            Err(e) => CliOutput::err(1, format!("directory export failed: {e}"), as_json),
        };
    }

    if format == "eagle" || format == "eagle-library" {
        let opts = EagleExportOptions { file_mode, dry_run };
        return match export_trovelib_to_eagle(&lib_p, &out_p, opts) {
            Ok(rep) => {
                if as_json {
                    CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
                } else {
                    CliOutput::ok(format!(
                        "Exported Eagle .library '{}' -> '{}' ({} items, {} folders, {} tags) in {} ms",
                        rep.src_path,
                        rep.dst_path,
                        rep.exported_items,
                        rep.folders_exported,
                        rep.tags_exported,
                        rep.elapsed_ms
                    ))
                }
            }
            Err(e) => CliOutput::err(1, format!("Eagle export failed: {e}"), as_json),
        };
    }

    // Standard per-asset transcode/resize export
    let norm_fmt = match normalize_format(&format) {
        Ok(f) => f,
        Err(e) => return CliOutput::err(2, e.to_string(), as_json),
    };
    let norm_prof = match normalize_color_profile(&color_profile) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, e.to_string(), as_json),
    };

    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
    };

    if ids.is_empty() {
        if export_all || folder.is_some() || tag.is_some() || q.is_some() {
            let qp = QueryParams {
                folder: folder.as_deref(),
                tag: tag.as_deref(),
                ext: None,
                q: q.as_deref(),
                sort: "btime_desc",
                offset: 0,
                limit: None,
                include_deleted,
                deleted_only: false,
                untagged: false,
                unfiled: false,
                ids: None,
                missing: false,
                conditions: None,
                need_bytes: false,
                mcp_context: false,
                count_only: false,
            };
            let (rows, _) = lib.query(&qp);
            ids = rows.into_iter().map(|r| r.id.clone()).collect();
        } else {
            return CliOutput::err(
                2,
                "specify items to export via --ids, --folder, --tag, --q, or --all (or use --format dir|eagle)",
                as_json,
            );
        }
    }

    if ids.is_empty() {
        return CliOutput::err(1, "no items matched export selection", as_json);
    }

    let abs_out = if out_p.is_absolute() {
        out_p
    } else {
        std::env::current_dir()
            .unwrap_or_else(|_| PathBuf::from("."))
            .join(&out_p)
    };
    if !dry_run && !abs_out.exists() {
        if let Err(e) = std::fs::create_dir_all(&abs_out) {
            return CliOutput::err(1, format!("failed creating --out directory: {e}"), as_json);
        }
    }
    let validated_out = if dry_run && !abs_out.exists() {
        abs_out
    } else {
        match validate_out_dir(&lib_p, &abs_out.to_string_lossy()) {
            Ok(p) => p,
            Err(e) => return CliOutput::err(2, e.to_string(), as_json),
        }
    };

    let opts = ExportOptions {
        out_dir: validated_out,
        ids,
        format: norm_fmt,
        max_size,
        quality,
        preserve_folders,
        force: !dry_run,
        strip_metadata,
        color_profile: norm_prof,
        keep_original_format_on_resize: true,
        filename_template: template,
    };

    if dry_run {
        match preview_export_transform(&lib_p, Some(&lib), &opts, false) {
            Ok(lines) => {
                if as_json {
                    CliOutput::ok(
                        serde_json::to_string_pretty(&json!({
                            "ok": true,
                            "dryRun": true,
                            "preview": lines,
                        }))
                        .unwrap_or_default(),
                    )
                } else {
                    CliOutput::ok(lines.join("\n"))
                }
            }
            Err(e) => CliOutput::err(1, format!("export preview failed: {e}"), as_json),
        }
    } else {
        match execute_export_transform(&lib_p, Some(&lib), &opts, false) {
            Ok(val) => {
                if as_json {
                    CliOutput::ok(serde_json::to_string_pretty(&val).unwrap_or_default())
                } else {
                    let count = extract_count_field(&val, "exported");
                    CliOutput::ok(format!("Exported {count} asset(s) to '{}'", opts.out_dir.display()))
                }
            }
            Err(e) => CliOutput::err(1, format!("export failed: {e}"), as_json),
        }
    }
}

// ============================================================================
// Subcommand: migrate
// ============================================================================

fn cmd_migrate(args: &[String]) -> CliOutput {
    let out = run_migrate_cli(args, "trove migrate");
    CliOutput {
        exit_code: out.exit_code,
        stdout: out.stdout,
        stderr: out.stderr,
    }
}

// ============================================================================
// Subcommand: pack / unpack
// ============================================================================

fn cmd_pack(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove pack --from <SRC.trovelib> --to <OUT.trovepack> [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --from <PATH>        Source .trovelib package\n",
        "  --to <PATH>          Destination .trovepack archive file\n",
        "  --ids <id1,id2,...>  Pack only specified item IDs\n",
        "  --folder <ID>        Pack only items inside folder subtree\n",
        "  --compress-media     DEFLATE-compress media payloads (default: store media uncompressed)\n",
        "  --dry-run            Inspect pack counts without writing archive\n",
        "  --json               Emit JSON output"
    );

    let mut from: Option<PathBuf> = None;
    let mut to: Option<PathBuf> = None;
    let mut opts = TrovePackOptions::default();
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--from" => match take_val(args, &mut i, inline, "--from") {
                Ok(v) => from = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--to" => match take_val(args, &mut i, inline, "--to") {
                Ok(v) => to = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--ids" => match take_val(args, &mut i, inline, "--ids") {
                Ok(v) => {
                    let parsed = split_csv(&v);
                    opts.item_ids.get_or_insert_with(Vec::new).extend(parsed);
                }
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--folder" => match take_val(args, &mut i, inline, "--folder") {
                Ok(v) => opts.folder_id = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--compress-media" => opts.compress_media = true,
            "--dry-run" => opts.dry_run = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') && from.is_none() => {
                from = Some(PathBuf::from(other));
            }
            other if !other.starts_with('-') && to.is_none() => {
                to = Some(PathBuf::from(other));
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let (Some(src), Some(dst)) = (from, to) else {
        return CliOutput::err(2, format!("both --from and --to are required\n\n{usage}"), as_json);
    };

    match pack_trovelib_to_trovepack(&src, &dst, opts) {
        Ok(rep) => {
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
            } else {
                CliOutput::ok(format!(
                    "Packed '{}' -> '{}' ({} items, {} entries, {} bytes archive) in {} ms",
                    rep.src_path,
                    rep.dst_path,
                    rep.item_count,
                    rep.entry_count,
                    rep.archive_bytes,
                    rep.elapsed_ms
                ))
            }
        }
        Err(e) => CliOutput::err(1, format!("pack failed: {e}"), as_json),
    }
}

fn cmd_unpack(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove unpack --from <IN.trovepack> [--to <DST.trovelib>] [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --from <PATH>        Source .trovepack archive\n",
        "  --to <PATH>          Destination .trovelib package (required unless --inspect)\n",
        "  --merge              Merge unpacked assets into an existing .trovelib\n",
        "  --inspect            Only inspect trovepack.json manifest without extracting\n",
        "  --dry-run            Validate archive and SHA-256 without writing destination\n",
        "  --json               Emit JSON output"
    );

    let mut from: Option<PathBuf> = None;
    let mut to: Option<PathBuf> = None;
    let mut opts = TroveUnpackOptions::default();
    let mut inspect_only = false;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--from" => match take_val(args, &mut i, inline, "--from") {
                Ok(v) => from = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--to" => match take_val(args, &mut i, inline, "--to") {
                Ok(v) => to = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--merge" => opts.merge_into_existing = true,
            "--inspect" => inspect_only = true,
            "--dry-run" => opts.dry_run = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') && from.is_none() => {
                from = Some(PathBuf::from(other));
            }
            other if !other.starts_with('-') && to.is_none() => {
                to = Some(PathBuf::from(other));
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let Some(src) = from else {
        return CliOutput::err(2, format!("--from is required\n\n{usage}"), as_json);
    };

    if inspect_only {
        return match inspect_trovepack(&src) {
            Ok(m) => {
                if as_json {
                    CliOutput::ok(serde_json::to_string_pretty(&m).unwrap_or_default())
                } else {
                    CliOutput::ok(format!(
                        "TrovePack '{}' (library={}, id={}, items={}, folders={}, files={}, sha256_verified={})",
                        src.display(),
                        m.library_name,
                        m.library_id,
                        m.item_count,
                        m.folder_count,
                        m.files_extracted,
                        m.sha256_verified
                    ))
                }
            }
            Err(e) => CliOutput::err(1, format!("inspect failed: {e}"), as_json),
        };
    }

    let Some(dst) = to else {
        return CliOutput::err(2, format!("--to is required (or pass --inspect)\n\n{usage}"), as_json);
    };

    match unpack_trovepack_to_trovelib(&src, &dst, opts) {
        Ok(rep) => {
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
            } else {
                CliOutput::ok(format!(
                    "Unpacked '{}' -> '{}' ({} items, {} files extracted, {} SHA-256 verified) in {} ms",
                    rep.src_path,
                    rep.dst_path,
                    rep.item_count,
                    rep.files_extracted,
                    rep.sha256_verified,
                    rep.elapsed_ms
                ))
            }
        }
        Err(e) => CliOutput::err(1, format!("unpack failed: {e}"), as_json),
    }
}

// ============================================================================
// Subcommand: health & compact
// ============================================================================

fn cmd_health(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove health [LIB] [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --verify-sha256      Run incremental SHA-256 bit-rot check on local CAS-hashed assets\n",
        "  --sample <N>         Maximum assets to verify per pass (implies --verify-sha256)\n",
        "  --after <ASSET_ID>   Resume bit-rot cursor strictly after this asset ID (implies --verify-sha256)\n",
        "  --max-bytes <N>      Byte budget cap for bit-rot pass (implies --verify-sha256)\n",
        "  --state-dir <PATH>   Override STATE_DIR (for In-Place libraries & auto-discovery)\n",
        "  --json               Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut state_dir: Option<PathBuf> = None;
    let mut verify_sha256 = false;
    let mut sample_limit: Option<usize> = None;
    let mut after_asset_id: Option<String> = None;
    let mut max_bytes: Option<u64> = None;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--verify-sha256" => verify_sha256 = true,
            "--sample" => match take_val(args, &mut i, inline, "--sample") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => {
                        sample_limit = Some(n);
                        verify_sha256 = true;
                    }
                    Err(_) => return CliOutput::err(2, format!("invalid --sample '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--after" => match take_val(args, &mut i, inline, "--after") {
                Ok(v) => {
                    after_asset_id = Some(v);
                    verify_sha256 = true;
                }
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--max-bytes" => match take_val(args, &mut i, inline, "--max-bytes") {
                Ok(v) => match v.parse::<u64>() {
                    Ok(n) => {
                        max_bytes = Some(n);
                        verify_sha256 = true;
                    }
                    Err(_) => return CliOutput::err(2, format!("invalid --max-bytes '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--json" => as_json = true,
            other if !other.starts_with('-') && lib_path.is_none() => {
                lib_path = Some(PathBuf::from(other));
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));
    let probed = probe_library(&lib_p, Some(&eff_state));

    let bit_rot_opts = if verify_sha256 {
        Some(BitRotCheckOptions {
            verify_sha256: true,
            sample_limit,
            after_asset_id,
            max_bytes,
        })
    } else {
        None
    };

    match probed.library_kind {
        LibraryKind::TroveManaged | LibraryKind::InPlace => {
            let store = match open_store_auto(&lib_p, state_dir.as_deref()) {
                Ok(s) => s,
                Err(e) => return CliOutput::err(1, e, as_json),
            };
            match store.health_check_ex(bit_rot_opts.as_ref()) {
                Ok(rep) => {
                    let exit = if rep.ok { 0 } else { 1 };
                    if as_json {
                        CliOutput {
                            exit_code: exit,
                            stdout: serde_json::to_string_pretty(&rep).unwrap_or_default(),
                            stderr: String::new(),
                        }
                    } else {
                        let mut line = format!(
                            "Health [{}]: ok={}, schema=v{}, assets={}, missing={}, orphan_media={}, fk_violations={}, db={} bytes, freelist={} bytes, conflicts={}",
                            store.library_id(),
                            rep.ok,
                            rep.schema_version,
                            rep.asset_count,
                            rep.missing_assets,
                            rep.orphan_media_count,
                            rep.foreign_key_violations,
                            rep.db_size_bytes,
                            rep.freelist_bytes,
                            rep.sync_conflict_files.len()
                        );
                        if let Some(br) = rep.bit_rot.as_ref() {
                            line.push_str(&format!(
                                ", bit_rot=(checked={}, corrupted={}, skipped_cloud={}, skipped_no_hash={}, full_pass={}, next_cursor={})",
                                br.checked,
                                br.corrupted.len(),
                                br.skipped_cloud_evicted,
                                br.skipped_no_hash,
                                br.completed_full_pass,
                                br.next_cursor_asset_id.as_deref().unwrap_or("-")
                            ));
                        }
                        CliOutput {
                            exit_code: exit,
                            stdout: line,
                            stderr: String::new(),
                        }
                    }
                }
                Err(e) => CliOutput::err(1, format!("health check failed: {e}"), as_json),
            }
        }
        LibraryKind::EagleLegacy => {
            let lib = match Library::open(&lib_p, None) {
                Ok(l) => l,
                Err(e) => return CliOutput::err(1, format!("failed opening Eagle library: {e}"), as_json),
            };
            let missing_assets = lib
                .records
                .iter()
                .filter(|r| !r.is_deleted && r.original.as_ref().map(|p| !p.exists()).unwrap_or(true))
                .count();
            let rep = json!({
                "ok": true,
                "kind": "eagle_legacy",
                "assetCount": lib.records.len(),
                "folderCount": lib.flat_folders.len(),
                "missingAssets": missing_assets,
            });
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
            } else {
                CliOutput::ok(format!(
                    "Health [eagle_legacy]: ok=true, assets={}, folders={}, missing={}",
                    lib.records.len(),
                    lib.flat_folders.len(),
                    missing_assets
                ))
            }
        }
        LibraryKind::PlainDir => {
            CliOutput::err(1, format!("unrecognized library path: {}", lib_p.display()), as_json)
        }
    }
}

fn cmd_compact(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove compact [LIB] [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --state-dir <PATH>   Override STATE_DIR (for In-Place libraries & auto-discovery)\n",
        "  --dry-run            Inspect reclaimable freelist & undo size without compacting\n",
        "  --json               Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
    let mut state_dir: Option<PathBuf> = None;
    let mut dry_run = false;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--dry-run" => dry_run = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') && lib_path.is_none() => {
                lib_path = Some(PathBuf::from(other));
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };

    if dry_run {
        let store = match open_store_auto(&lib_p, state_dir.as_deref()) {
            Ok(s) => s,
            Err(e) => return CliOutput::err(1, e, as_json),
        };
        return match store.health_check() {
            Ok(h) => {
                let preview = json!({
                    "ok": true,
                    "dryRun": true,
                    "dbSizeBytes": h.db_size_bytes,
                    "freelistBytes": h.freelist_bytes,
                    "undoEntries": h.undo_entries,
                    "undoBytes": h.undo_bytes,
                });
                if as_json {
                    CliOutput::ok(serde_json::to_string_pretty(&preview).unwrap_or_default())
                } else {
                    CliOutput::ok(format!(
                        "[dry-run] Catalog is {} bytes ({} freelist bytes, {} undo entries / {} bytes)",
                        h.db_size_bytes, h.freelist_bytes, h.undo_entries, h.undo_bytes
                    ))
                }
            }
            Err(e) => CliOutput::err(1, format!("compact dry-run failed: {e}"), as_json),
        };
    }

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));
    let probed = probe_library(&lib_p, Some(&eff_state));
    if probed.has_sync_conflict {
        return CliOutput::err(
            1,
            "compact refused: cloud sync conflict detected (library is in read-only protection mode)",
            as_json,
        );
    }
    if probed.library_kind == LibraryKind::TroveManaged {
        if let Err(e) = trove_write::guard::ensure_writable(&lib_p, false) {
            return CliOutput::err(1, format!("compact refused: {e}"), as_json);
        }
    }
    let _write_lock = match trove_write::guard::acquire_write_lock_in(
        &eff_state,
        &lib_p,
        trove_write::guard::DEFAULT_LOCK_TIMEOUT,
    ) {
        Ok(lock) => lock,
        Err(e) => return CliOutput::err(1, format!("compact refused: {e}"), as_json),
    };

    let mut store = match open_store_auto(&lib_p, state_dir.as_deref()) {
        Ok(s) => s,
        Err(e) => return CliOutput::err(1, e, as_json),
    };
    if store.has_sync_conflict() {
        return CliOutput::err(
            1,
            format!(
                "compact refused: sync conflict files detected ({})",
                store.sync_conflict_files().join(", ")
            ),
            as_json,
        );
    }
    if !store.is_writable() {
        return CliOutput::err(
            1,
            "compact refused: library is read-only or offline",
            as_json,
        );
    }
    if std::fs::metadata(store.db_path())
        .map(|m| m.permissions().readonly())
        .unwrap_or(false)
    {
        return CliOutput::err(
            1,
            format!("compact refused: catalog database is read-only ({})", store.db_path().display()),
            as_json,
        );
    }

    match store.compact() {
        Ok(rep) => {
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&rep).unwrap_or_default())
            } else {
                CliOutput::ok(format!(
                    "Compacted '{}': {} -> {} bytes (freed {} bytes, pruned {} undo entries)",
                    lib_p.display(),
                    rep.before_bytes,
                    rep.after_bytes,
                    rep.freed_bytes,
                    rep.pruned_undo_entries
                ))
            }
        }
        Err(e) => CliOutput::err(1, format!("compact failed: {e}"), as_json),
    }
}

// ============================================================================
// Subcommand: collect
// ============================================================================

fn validate_http_url(raw: &str) -> Result<String, String> {
    let trimmed = raw.trim();
    let lower = trimmed.to_ascii_lowercase();
    let rest = if lower.starts_with("https://") {
        &trimmed[8..]
    } else if lower.starts_with("http://") {
        &trimmed[7..]
    } else {
        return Err(format!("collect only accepts http:// or https:// URLs (got {raw:?})"));
    };
    let host = rest.split(['/', '?', '#']).next().unwrap_or("").trim();
    if host.is_empty() || host.contains(char::is_whitespace) {
        return Err(format!("invalid URL host: {raw:?}"));
    }
    Ok(trimmed.to_string())
}

fn default_title_for_url(url: &str) -> String {
    let without_scheme = url
        .split_once("://")
        .map(|(_, r)| r)
        .unwrap_or(url);
    let trimmed = without_scheme.trim_end_matches('/');
    let seg = trimmed
        .rsplit('/')
        .next()
        .unwrap_or(trimmed)
        .split(['?', '#'])
        .next()
        .unwrap_or(trimmed);
    if !seg.is_empty() {
        seg.to_string()
    } else {
        trimmed.to_string()
    }
}

fn cmd_collect(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove collect <URL> [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (used for offline --bookmark fallback; auto-discovered if omitted)\n",
        "  --name <TITLE>       Optional title / display name\n",
        "  --folder <ID>        Target folder ID\n",
        "  --tags <t1,t2,...>   Comma-separated tags\n",
        "  --note <TEXT>        Optional annotation / note\n",
        "  --bookmark           Save as lightweight virtual web bookmark (supports offline store fallback)\n",
        "  --gui-url <URL>      Override loopback GUI endpoint (http://127.0.0.1:<port>)\n",
        "  --token <TOKEN>      Override X-Trove-Token for loopback GUI endpoint\n",
        "  --dry-run            Validate URL & endpoint without writing\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --json               Emit JSON output"
    );

    let mut url: Option<String> = None;
    let mut lib_path: Option<PathBuf> = None;
    let mut title: Option<String> = None;
    let mut folder_id: Option<String> = None;
    let mut tags: Vec<String> = Vec::new();
    let mut note: Option<String> = None;
    let mut bookmark = false;
    let mut gui_url: Option<String> = None;
    let mut token: Option<String> = None;
    let mut dry_run = false;
    let mut state_dir: Option<PathBuf> = None;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--name" | "--title" => match take_val(args, &mut i, inline, flag) {
                Ok(v) => title = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--folder" => match take_val(args, &mut i, inline, "--folder") {
                Ok(v) => folder_id = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--tags" => match take_val(args, &mut i, inline, "--tags") {
                Ok(v) => tags.extend(split_csv(&v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--note" | "--annotation" => match take_val(args, &mut i, inline, flag) {
                Ok(v) => note = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--gui-url" => match take_val(args, &mut i, inline, "--gui-url") {
                Ok(v) => gui_url = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--token" => match take_val(args, &mut i, inline, "--token") {
                Ok(v) => token = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--bookmark" => bookmark = true,
            "--dry-run" => dry_run = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') && url.is_none() => {
                url = Some(other.to_string());
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let Some(raw_url) = url else {
        return CliOutput::err(2, format!("missing <URL>\n\n{usage}"), as_json);
    };
    let clean_url = match validate_http_url(&raw_url) {
        Ok(u) => u,
        Err(e) => return CliOutput::err(2, e, as_json),
    };
    let eff_title = title
        .clone()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| default_title_for_url(&clean_url));

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));
    let endpoint = resolve_gui_endpoint(gui_url.as_deref(), token.as_deref(), &eff_state);

    if dry_run {
        let preview = json!({
            "ok": true,
            "dryRun": true,
            "url": clean_url,
            "title": eff_title,
            "bookmark": bookmark,
            "folderId": folder_id,
            "tags": tags,
            "annotation": note,
            "guiEndpoint": endpoint.as_ref().ok().map(|(h, p, _)| format!("http://{h}:{p}")),
            "offlineFallbackAvailable": bookmark,
        });
        return if as_json {
            CliOutput::ok(serde_json::to_string_pretty(&preview).unwrap_or_default())
        } else {
            CliOutput::ok(format!(
                "[dry-run] Would collect '{}' ({})",
                clean_url,
                if bookmark { "web_bookmark" } else { "media_url" }
            ))
        };
    }

    let mut gui_err: Option<String> = None;
    if let Ok((host, port, tok)) = endpoint {
        let (api_path, body) = if bookmark {
            (
                "/api/collect/asset",
                json!({
                    "kind": "web_bookmark",
                    "title": eff_title,
                    "url": clean_url,
                    "annotation": note,
                    "folderId": folder_id,
                    "tags": tags,
                }),
            )
        } else {
            (
                "/api/collect",
                json!({
                    "items": [{
                        "url": clean_url,
                        "title": title,
                        "tags": tags,
                        "annotation": note,
                    }],
                    "folderId": folder_id,
                    "tags": tags,
                }),
            )
        };
        match post_loopback_json(&host, port, api_path, tok.as_deref(), &body) {
            Ok((code, resp)) if (200..300).contains(&code) => {
                if as_json {
                    let out = json!({
                        "ok": true,
                        "mode": "gui_loopback",
                        "endpoint": format!("http://{host}:{port}{api_path}"),
                        "result": resp.get("data").unwrap_or(&resp),
                    });
                    return CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default());
                } else {
                    let data = resp.get("data").unwrap_or(&resp);
                    let id = data
                        .get("id")
                        .or_else(|| data.pointer("/ids/0"))
                        .and_then(Value::as_str)
                        .unwrap_or("-");
                    return CliOutput::ok(format!("Collected '{}' via Trove GUI (id={id})", clean_url));
                }
            }
            Ok((code, resp)) => {
                let msg = resp
                    .get("message")
                    .or_else(|| resp.get("error"))
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("Trove GUI returned HTTP {code}"));
                return CliOutput::err(1, format!("collect failed: {msg}"), as_json);
            }
            Err(e) => {
                gui_err = Some(e);
            }
        }
    } else if let Err(e) = endpoint {
        gui_err = Some(e);
    }

    if !bookmark {
        return CliOutput::err(
            1,
            format!(
                "collect requires running TroveNative.app loopback endpoint ({}); pass --bookmark to save an offline virtual bookmark directly to the catalog",
                gui_err.unwrap_or_else(|| "endpoint unavailable".into())
            ),
            as_json,
        );
    }

    // Offline virtual bookmark fallback directly into the catalog
    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(1, format!("offline bookmark fallback failed: {e}"), as_json),
    };
    let probed = probe_library(&lib_p, Some(&eff_state));
    if probed.has_sync_conflict {
        return CliOutput::err(
            1,
            "collect refused: cloud sync conflict detected (library is read-only)",
            as_json,
        );
    }
    let _write_lock = match trove_write::guard::acquire_write_lock_in(
        &eff_state,
        &lib_p,
        trove_write::guard::DEFAULT_LOCK_TIMEOUT,
    ) {
        Ok(lock) => lock,
        Err(e) => return CliOutput::err(1, format!("collect refused: {e}"), as_json),
    };
    let mut store = match open_store_auto(&lib_p, state_dir.as_deref()) {
        Ok(s) => s,
        Err(e) => return CliOutput::err(1, e, as_json),
    };
    if !store.is_writable() || store.has_sync_conflict() {
        return CliOutput::err(1, "collect refused: library is read-only or conflicted", as_json);
    }
    let req = VirtualAssetCreate {
        id: None,
        payload_kind: "web_bookmark".to_string(),
        name: eff_title.clone(),
        ext: Some("url".to_string()),
        mime: Some("text/uri-list".to_string()),
        schema_version: Some(1),
        body_text: clean_url.clone(),
        body_json: Some(json!({"url": clean_url, "title": eff_title}).to_string()),
        preview_text: Some(clean_url.clone()),
        url: Some(clean_url.clone()),
        annotation: note.clone(),
        tags: tags.clone(),
        folder_ids: folder_id.into_iter().collect(),
        ..Default::default()
    };
    match store.create_virtual_asset(req, "CLI 离线收藏书签") {
        Ok((created_id, _rep)) => {
            if as_json {
                let out = json!({
                    "ok": true,
                    "mode": "offline_bookmark",
                    "id": created_id,
                    "name": eff_title,
                    "url": clean_url,
                    "library": lib_p.to_string_lossy(),
                });
                CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
            } else {
                CliOutput::ok(format!(
                    "Saved offline web bookmark '{}' (id={}) into '{}'",
                    eff_title,
                    created_id,
                    lib_p.display()
                ))
            }
        }
        Err(e) => CliOutput::err(1, format!("offline bookmark failed: {e}"), as_json),
    }
}

// ============================================================================
// Subcommand: semantic
// ============================================================================

fn cmd_semantic(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove semantic <QUERY> [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library for metadata enrichment & lexical fallback (auto-discovered if omitted)\n",
        "  --negative <TEXT>    Negative visual/semantic prompt to suppress\n",
        "  --limit <N>          Maximum results (default: 24)\n",
        "  --gui-url <URL>      Override loopback GUI endpoint (http://127.0.0.1:<port>)\n",
        "  --token <TOKEN>      Override X-Trove-Token for loopback GUI endpoint\n",
        "  --no-fallback        Fail instead of falling back to local lexical search when GUI/ANE is offline\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --json               Emit JSON output"
    );

    let mut query: Option<String> = None;
    let mut lib_path: Option<PathBuf> = None;
    let mut negative: Option<String> = None;
    let mut limit: usize = 24;
    let mut gui_url: Option<String> = None;
    let mut token: Option<String> = None;
    let mut no_fallback = false;
    let mut state_dir: Option<PathBuf> = None;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--q" | "-q" => match take_val(args, &mut i, inline, "--q") {
                Ok(v) => query = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--negative" | "--neg" => match take_val(args, &mut i, inline, flag) {
                Ok(v) => negative = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--limit" => match take_val(args, &mut i, inline, "--limit") {
                Ok(v) => match v.parse::<usize>() {
                    Ok(n) => limit = n.clamp(1, 500),
                    Err(_) => return CliOutput::err(2, format!("invalid --limit '{v}'"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--gui-url" => match take_val(args, &mut i, inline, "--gui-url") {
                Ok(v) => gui_url = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--token" => match take_val(args, &mut i, inline, "--token") {
                Ok(v) => token = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--no-fallback" => no_fallback = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') => {
                if let Some(existing) = query.as_mut() {
                    existing.push(' ');
                    existing.push_str(other);
                } else {
                    query = Some(other.to_string());
                }
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let Some(q_str) = query.map(|s| s.trim().to_string()).filter(|s| !s.is_empty()) else {
        return CliOutput::err(2, format!("missing <QUERY>\n\n{usage}"), as_json);
    };

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));

    // Try live GUI ANE semantic endpoint first
    let fallback_reason: String = match resolve_gui_endpoint(
        gui_url.as_deref(),
        token.as_deref(),
        &eff_state,
    ) {
        Ok((host, port, tok)) => {
            let payload = json!({
                "query": q_str,
                "negativeQuery": negative.as_deref().map(str::trim).filter(|s| !s.is_empty()),
                "limit": limit,
            });
            match post_loopback_json(
                &host,
                port,
                "/api/ai/semantic-search",
                tok.as_deref(),
                &payload,
            ) {
                Ok((200, parsed)) => {
                    let data = parsed.get("data").unwrap_or(&parsed);
                    if data.get("ok").and_then(Value::as_bool) != Some(false) {
                        let raw_items = data
                            .get("items")
                            .and_then(Value::as_array)
                            .or_else(|| parsed.as_array())
                            .cloned()
                            .unwrap_or_default();
                        let lib_opt = resolve_library_path(lib_path.clone(), state_dir.as_deref())
                            .ok()
                            .and_then(|p| Library::open_auto(&p, state_dir.as_deref(), None).ok());

                        let mut enriched: Vec<Value> = Vec::with_capacity(raw_items.len());
                        let mut lines: Vec<String> = Vec::with_capacity(raw_items.len() + 1);
                        let model = data
                            .get("model")
                            .and_then(Value::as_str)
                            .map(str::to_string);
                        let indexed_count = data.get("indexedCount").and_then(Value::as_u64);
                        lines.push(format!(
                            "Semantic ANE results for '{}' ({} hits, model={}):",
                            q_str,
                            raw_items.len(),
                            model.as_deref().unwrap_or("ane")
                        ));
                        for ent in &raw_items {
                            let Some(id) = ent.get("id").and_then(Value::as_str) else {
                                continue;
                            };
                            let score = ent.get("score").and_then(Value::as_f64).unwrap_or(0.0);
                            if let Some(rec) = lib_opt
                                .as_ref()
                                .and_then(|l| l.id_to_idx.get(id).and_then(|&idx| l.records.get(idx)))
                            {
                                let p_str = rec
                                    .original
                                    .as_ref()
                                    .map(|p| p.to_string_lossy().into_owned());
                                enriched.push(json!({
                                    "id": id,
                                    "score": score,
                                    "name": rec.name,
                                    "ext": rec.ext,
                                    "tags": rec.tags,
                                    "path": p_str,
                                }));
                                lines.push(format!(
                                    "{:.4}\t{}\t{}\t{}\t{}",
                                    score,
                                    id,
                                    rec.name,
                                    rec.ext,
                                    p_str.as_deref().unwrap_or("-")
                                ));
                            } else {
                                enriched.push(json!({"id": id, "score": score}));
                                lines.push(format!("{:.4}\t{}", score, id));
                            }
                        }
                        if as_json {
                            let out = json!({
                                "ok": true,
                                "mode": "semantic_ane",
                                "query": q_str,
                                "negativeQuery": negative,
                                "model": model,
                                "indexedCount": indexed_count,
                                "total": enriched.len(),
                                "items": enriched,
                            });
                            return CliOutput::ok(
                                serde_json::to_string_pretty(&out).unwrap_or_default(),
                            );
                        } else {
                            return CliOutput::ok(lines.join("\n"));
                        }
                    } else {
                        data.get("message")
                            .and_then(Value::as_str)
                            .unwrap_or("semantic search returned ok=false")
                            .to_string()
                    }
                }
                Ok((code, parsed)) => parsed
                    .get("message")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("GUI semantic endpoint returned HTTP {code}")),
                Err(e) => e,
            }
        }
        Err(e) => e,
    };

    if no_fallback {
        return CliOutput::err(
            1,
            format!("semantic search unavailable (and --no-fallback set): {fallback_reason}"),
            as_json,
        );
    }

    // Graceful local lexical fallback
    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => {
            return CliOutput::err(
                1,
                format!("semantic search unavailable ({fallback_reason}) and library auto-discovery failed: {e}"),
                as_json,
            )
        }
    };
    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
    };
    let qp = QueryParams {
        folder: None,
        tag: None,
        ext: None,
        q: Some(&q_str),
        sort: "btime_desc",
        offset: 0,
        limit: Some(limit),
        include_deleted: false,
        deleted_only: false,
        untagged: false,
        unfiled: false,
        ids: None,
        missing: false,
        conditions: None,
        need_bytes: false,
        mcp_context: false,
        count_only: false,
    };
    let (items, total, _) = lib.query_ex(&qp);
    if as_json {
        let rows: Vec<Value> = items
            .iter()
            .map(|r| {
                json!({
                    "id": r.id,
                    "name": r.name,
                    "ext": r.ext,
                    "tags": r.tags,
                    "path": r.original.as_ref().map(|p| p.to_string_lossy().into_owned()),
                })
            })
            .collect();
        let out = json!({
            "ok": true,
            "mode": "lexical_fallback",
            "fallbackReason": fallback_reason,
            "query": q_str,
            "total": total,
            "returned": rows.len(),
            "items": rows,
        });
        CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
    } else {
        let mut lines = Vec::with_capacity(items.len() + 1);
        lines.push(format!(
            "Semantic ANE unavailable ({fallback_reason}); lexical fallback found {total} item(s):"
        ));
        for r in &items {
            lines.push(format!(
                "{}\t{}\t{}\t[{}]",
                r.id,
                r.name,
                r.ext,
                r.tags.join(",")
            ));
        }
        CliOutput::ok(lines.join("\n"))
    }
}

// ============================================================================
// Subcommand: action
// ============================================================================

fn parse_cli_param_value(raw: &str) -> Value {
    let t = raw.trim();
    if matches!(t, "true" | "false" | "null")
        || t.starts_with('[')
        || t.starts_with('{')
        || t.starts_with('"')
        || t.parse::<i64>().is_ok()
        || t.parse::<f64>().is_ok()
    {
        if let Ok(v) = serde_json::from_str::<Value>(t) {
            return v;
        }
    }
    Value::String(raw.to_string())
}

fn cmd_action(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove action [LIB] <ACTION> [OPTIONS]\n",
        "       trove action --list [--json]\n",
        "\n",
        "Options:\n",
        "  --list               List all registered Trove domain actions\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --params <JSON>      JSON object of action parameters\n",
        "  --param <KEY=VAL>    Repeatable parameter entry (JSON literal or string)\n",
        "  --apply              Execute action (default is safe dry-run preview)\n",
        "  --force              Inject force=true into parameters\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --json               Emit JSON output"
    );

    let mut list_only = false;
    let mut lib_path: Option<PathBuf> = None;
    let mut positionals: Vec<String> = Vec::new();
    let mut params_map: Map<String, Value> = Map::new();
    let mut apply = false;
    let mut force = false;
    let mut state_dir: Option<PathBuf> = None;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--list" => list_only = true,
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--params" => match take_val(args, &mut i, inline, "--params") {
                Ok(v) => match serde_json::from_str::<Value>(&v) {
                    Ok(Value::Object(map)) => {
                        for (k, val) in map {
                            params_map.insert(k, val);
                        }
                    }
                    Ok(_) => return CliOutput::err(2, "--params must be a JSON object", as_json),
                    Err(e) => return CliOutput::err(2, format!("invalid --params JSON: {e}"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--param" | "-p" => match take_val(args, &mut i, inline, "--param") {
                Ok(v) => match v.split_once('=') {
                    Some((k, val)) if !k.trim().is_empty() => {
                        params_map.insert(k.trim().to_string(), parse_cli_param_value(val));
                    }
                    _ => return CliOutput::err(2, format!("--param must be KEY=VALUE (got {v:?})"), as_json),
                },
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--apply" => apply = true,
            "--force" => force = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') => positionals.push(other.to_string()),
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    if list_only {
        let actions = list_actions();
        if as_json {
            let out = json!({"ok": true, "count": actions.len(), "actions": actions});
            return CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default());
        } else {
            let mut lines = Vec::with_capacity(actions.len() + 1);
            lines.push(format!("Registered Trove actions ({}):", actions.len()));
            for a in &actions {
                let name = a.get("name").and_then(Value::as_str).unwrap_or("");
                let desc = a.get("description").and_then(Value::as_str).unwrap_or("");
                let mutates = a.get("mutates").and_then(Value::as_bool).unwrap_or(false);
                lines.push(format!(
                    "  {name:<26} [{}]  {desc}",
                    if mutates { "write" } else { "read " }
                ));
            }
            return CliOutput::ok(lines.join("\n"));
        }
    }

    let action_name: String = match positionals.as_slice() {
        [a] => a.clone(),
        [lib_pos, a] if lib_path.is_none() => {
            lib_path = Some(PathBuf::from(lib_pos));
            a.clone()
        }
        [] => return CliOutput::err(2, format!("missing <ACTION> (or pass --list)\n\n{usage}"), as_json),
        _ => return CliOutput::err(2, format!("too many positional arguments\n\n{usage}"), as_json),
    };

    if force {
        params_map.insert("force".to_string(), Value::Bool(true));
    }

    let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
        Ok(p) => p,
        Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
    };
    let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
        Ok(l) => l,
        Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
    };

    let dry_run = !apply;
    match run_action_with_lib(&action_name, &lib_p, Some(&lib), Some(&params_map), dry_run) {
        Ok(val) => {
            if as_json {
                CliOutput::ok(serde_json::to_string_pretty(&val).unwrap_or_default())
            } else if dry_run {
                let preview = val
                    .get("preview")
                    .and_then(Value::as_array)
                    .map(|arr| {
                        arr.iter()
                            .filter_map(Value::as_str)
                            .collect::<Vec<_>>()
                            .join("\n")
                    })
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| serde_json::to_string_pretty(&val).unwrap_or_default());
                CliOutput::ok(format!(
                    "[dry-run] action '{action_name}' (pass --apply to commit):\n{preview}"
                ))
            } else {
                CliOutput::ok(format!(
                    "Executed action '{action_name}': {}",
                    serde_json::to_string(&val).unwrap_or_default()
                ))
            }
        }
        Err(e) => CliOutput::err(1, format!("action '{action_name}' failed: {e}"), as_json),
    }
}

// ============================================================================
// Subcommand: open
// ============================================================================

fn cmd_open(args: &[String]) -> CliOutput {
    let usage = concat!(
        "Usage: trove open [TARGET] [OPTIONS]\n",
        "\n",
        "Targets:\n",
        "  (omitted)            Open the active/specified library in TroveNative.app\n",
        "  trove://...          Open a trove:// deep link directly\n",
        "  <ASSET_ID>           Open an asset in Lightbox (or reveal original file with --reveal)\n",
        "  --folder <ID>        Open a folder scope (trove://scope/folder/<id>)\n",
        "  --tag <NAME>         Open a tag scope (trove://scope/tag/<name>)\n",
        "  --scope <NAME>       Open a built-in scope (all|inbox|unfiled|untagged|missing|trash|...)\n",
        "  --settings[=<TAB>]   Open Settings window (trove://settings[/<tab>])\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Target library (auto-discovered if omitted)\n",
        "  --reveal             Reveal library or asset file in Finder (`open -R`)\n",
        "  --dry-run            Print resolved deep link or path without launching\n",
        "  --state-dir <PATH>   Override STATE_DIR\n",
        "  --json               Emit JSON output"
    );

    let mut target: Option<String> = None;
    let mut lib_path: Option<PathBuf> = None;
    let mut folder: Option<String> = None;
    let mut tag: Option<String> = None;
    let mut scope: Option<String> = None;
    let mut settings_tab: Option<String> = None;
    let mut reveal = false;
    let mut dry_run = false;
    let mut state_dir: Option<PathBuf> = None;
    let mut as_json = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].clone();
        let (flag, inline) = split_flag(&raw);
        match flag {
            "-h" | "--help" => return CliOutput::ok(usage),
            "--lib" => match take_val(args, &mut i, inline, "--lib") {
                Ok(v) => lib_path = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--folder" => match take_val(args, &mut i, inline, "--folder") {
                Ok(v) => folder = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--tag" => match take_val(args, &mut i, inline, "--tag") {
                Ok(v) => tag = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--scope" => match take_val(args, &mut i, inline, "--scope") {
                Ok(v) => scope = Some(v),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--settings" => {
                settings_tab = Some(inline.unwrap_or("").trim().to_string());
            }
            "--state-dir" => match take_val(args, &mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(e) => return CliOutput::err(2, e, as_json),
            },
            "--reveal" | "-R" => reveal = true,
            "--dry-run" => dry_run = true,
            "--json" => as_json = true,
            other if !other.starts_with('-') && target.is_none() => {
                target = Some(other.to_string());
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));

    // Resolve either a Finder path (`reveal = true`) or a `trove://` deep link.
    let (launch_mode, resolved_target, resolved_path): (&str, String, Option<String>) =
        if let Some(raw_t) = target.as_deref().filter(|s| s.starts_with("trove://")) {
            if reveal {
                return CliOutput::err(2, "--reveal cannot be combined with a trove:// URL", as_json);
            }
            ("deeplink", raw_t.to_string(), None)
        } else if let Some(tab) = settings_tab {
            if reveal {
                return CliOutput::err(2, "--reveal cannot be combined with --settings", as_json);
            }
            let url = if tab.is_empty() {
                "trove://settings".to_string()
            } else {
                format!("trove://settings/{}", url_encode_component(&tab))
            };
            ("deeplink", url, None)
        } else if let Some(fid) = folder {
            if reveal {
                return CliOutput::err(2, "--reveal cannot be combined with --folder", as_json);
            }
            (
                "deeplink",
                format!("trove://scope/folder/{}", url_encode_component(&fid)),
                None,
            )
        } else if let Some(tname) = tag {
            if reveal {
                return CliOutput::err(2, "--reveal cannot be combined with --tag", as_json);
            }
            (
                "deeplink",
                format!("trove://scope/tag/{}", url_encode_component(&tname)),
                None,
            )
        } else if let Some(sc) = scope {
            if reveal {
                return CliOutput::err(2, "--reveal cannot be combined with --scope", as_json);
            }
            (
                "deeplink",
                format!("trove://scope/{}", url_encode_component(&sc)),
                None,
            )
        } else if let Some(t) = target {
            if lib_path.is_none() && looks_like_known_library(Path::new(&t), &eff_state) {
                let abs = std::fs::canonicalize(&t).unwrap_or_else(|_| PathBuf::from(&t));
                let s = abs.to_string_lossy().into_owned();
                if reveal {
                    ("reveal", s.clone(), Some(s))
                } else {
                    (
                        "deeplink",
                        format!("trove://open?path={}", url_encode_component(&s)),
                        Some(s),
                    )
                }
            } else if reveal {
                let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
                    Ok(p) => p,
                    Err(e) => return CliOutput::err(2, e, as_json),
                };
                let lib = match Library::open_auto(&lib_p, state_dir.as_deref(), None) {
                    Ok(l) => l,
                    Err(e) => return CliOutput::err(1, format!("failed opening library: {e}"), as_json),
                };
                let Some(rec) = lib.id_to_idx.get(&t).and_then(|&idx| lib.records.get(idx)) else {
                    return CliOutput::err(1, format!("asset not found: {t}"), as_json);
                };
                let Some(orig) = rec.original.as_ref().filter(|p| p.exists()) else {
                    return CliOutput::err(
                        1,
                        format!("asset '{t}' has no local original file to reveal"),
                        as_json,
                    );
                };
                let s = orig.to_string_lossy().into_owned();
                ("reveal", s.clone(), Some(s))
            } else {
                // Check if target matches a folder ID in the active library; otherwise open as item
                let mut url = format!("trove://item/{}", url_encode_component(&t));
                let mut item_path = None;
                if let Ok(lib_p) = resolve_library_path(lib_path, state_dir.as_deref()) {
                    if let Ok(lib) = Library::open_auto(&lib_p, state_dir.as_deref(), None) {
                        if let Some(rec) = lib.id_to_idx.get(&t).and_then(|&idx| lib.records.get(idx)) {
                            item_path = rec
                                .original
                                .as_ref()
                                .map(|p| p.to_string_lossy().into_owned());
                        } else if lib.flat_folders.iter().any(|f| f.id == t) {
                            url = format!("trove://scope/folder/{}", url_encode_component(&t));
                        }
                    }
                }
                ("deeplink", url, item_path)
            }
        } else {
            let lib_p = match resolve_library_path(lib_path, state_dir.as_deref()) {
                Ok(p) => p,
                Err(e) => return CliOutput::err(2, format!("{e}\n\n{usage}"), as_json),
            };
            let abs = std::fs::canonicalize(&lib_p).unwrap_or(lib_p);
            let s = abs.to_string_lossy().into_owned();
            if reveal {
                ("reveal", s.clone(), Some(s))
            } else {
                (
                    "deeplink",
                    format!("trove://open?path={}", url_encode_component(&s)),
                    Some(s),
                )
            }
        };

    if dry_run {
        if as_json {
            let out = json!({
                "ok": true,
                "dryRun": true,
                "mode": launch_mode,
                "target": resolved_target,
                "path": resolved_path,
            });
            return CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default());
        } else {
            return CliOutput::ok(resolved_target);
        }
    }

    let mut cmd = Command::new("open");
    if launch_mode == "reveal" {
        cmd.arg("-R");
    }
    cmd.arg(&resolved_target);
    match cmd.status() {
        Ok(st) if st.success() => {
            if as_json {
                let out = json!({
                    "ok": true,
                    "mode": launch_mode,
                    "target": resolved_target,
                    "path": resolved_path,
                });
                CliOutput::ok(serde_json::to_string_pretty(&out).unwrap_or_default())
            } else {
                CliOutput::ok(format!("Opened ({launch_mode}): {resolved_target}"))
            }
        }
        Ok(st) => CliOutput::err(
            1,
            format!("`open` exited with status {:?} for '{}'", st.code(), resolved_target),
            as_json,
        ),
        Err(e) => CliOutput::err(1, format!("failed executing `open`: {e}"), as_json),
    }
}

// ============================================================================
// Subcommand: mcp / serve (exec sibling binaries)
// ============================================================================

fn resolve_sibling_bin(name: &str) -> PathBuf {
    if let Ok(cur) = std::env::current_exe() {
        if let Some(dir) = cur.parent() {
            let cand = dir.join(name);
            if cand.is_file() {
                return cand;
            }
            #[cfg(windows)]
            {
                let cand_exe = dir.join(format!("{name}.exe"));
                if cand_exe.is_file() {
                    return cand_exe;
                }
            }
        }
    }
    PathBuf::from(name)
}

fn exec_sibling(bin_name: &str, args: &[String]) -> CliOutput {
    let bin = resolve_sibling_bin(bin_name);
    match Command::new(&bin).args(args).status() {
        Ok(st) => CliOutput {
            exit_code: st.code().unwrap_or(1) as u8,
            stdout: String::new(),
            stderr: String::new(),
        },
        Err(e) => CliOutput::err(
            1,
            format!(
                "failed launching '{}' ({}): {e}",
                bin_name,
                bin.display()
            ),
            false,
        ),
    }
}

fn run_cli(args: &[String]) -> CliOutput {
    if args.is_empty() {
        return CliOutput {
            exit_code: 2,
            stdout: String::new(),
            stderr: global_usage().to_string(),
        };
    }

    match args[0].as_str() {
        "-h" | "--help" | "help" => CliOutput::ok(global_usage()),
        "-V" | "--version" | "version" => CliOutput::ok(format!("trove {CLI_VERSION}")),
        "search" => cmd_search(&args[1..]),
        "semantic" => cmd_semantic(&args[1..]),
        "collect" => cmd_collect(&args[1..]),
        "action" => cmd_action(&args[1..]),
        "open" => cmd_open(&args[1..]),
        "import" => cmd_import(&args[1..]),
        "export" => cmd_export(&args[1..]),
        "migrate" => cmd_migrate(&args[1..]),
        "pack" => cmd_pack(&args[1..]),
        "unpack" => cmd_unpack(&args[1..]),
        "health" => cmd_health(&args[1..]),
        "compact" => cmd_compact(&args[1..]),
        "mcp" => exec_sibling("trove-mcp", &args[1..]),
        "serve" => exec_sibling("trove-server", &args[1..]),
        other => CliOutput::err(
            2,
            format!("unknown subcommand '{other}'\n\n{}", global_usage()),
            false,
        ),
    }
}

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let out = run_cli(&args);
    if !out.stdout.is_empty() {
        println!("{}", out.stdout);
    }
    if !out.stderr.is_empty() {
        eprintln!("{}", out.stderr);
    }
    ExitCode::from(out.exit_code)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn tmp_dir(tag: &str) -> PathBuf {
        let ns = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let p = std::env::temp_dir().join(format!("trove_cli_{tag}_{}_{ns}", std::process::id()));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        p
    }

    fn svec(items: &[&str]) -> Vec<String> {
        items.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn unified_cli_end_to_end_import_search_pack_unpack_export_health_compact() {
        let base = tmp_dir("e2e");
        let lib_dir = base.join("Demo.trovelib");
        let _s = Store::create_managed(&lib_dir, "CLI Demo").unwrap();
        drop(_s);

        // Create sample assets on disk outside library
        let inbox = base.join("inbox");
        fs::create_dir_all(&inbox).unwrap();
        let img1 = inbox.join("alpha.png");
        let img2 = inbox.join("beta.jpg");
        // Valid 1x1 PNG
        fs::write(
            &img1,
            b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc```\x00\x00\x00\x05\x00\x01\x0d\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82",
        )
        .unwrap();
        fs::write(&img2, b"\xFF\xD8\xFF\xD9").unwrap();

        // 1. `trove import`
        let r_imp = run_cli(&svec(&[
            "import",
            lib_dir.to_str().unwrap(),
            img1.to_str().unwrap(),
            img2.to_str().unwrap(),
            "--tags",
            "Hero,UI",
            "--json",
        ]));
        assert_eq!(r_imp.exit_code, 0, "import stderr={}", r_imp.stderr);

        // 2. `trove search --json`
        let r_search = run_cli(&svec(&[
            "search",
            lib_dir.to_str().unwrap(),
            "--tag",
            "Hero",
            "--json",
        ]));
        assert_eq!(r_search.exit_code, 0, "search stderr={}", r_search.stderr);
        let sv: Value = serde_json::from_str(&r_search.stdout).unwrap();
        assert_eq!(sv["ok"], true);
        assert_eq!(sv["total"], 2);

        // 3. `trove health --json`
        let r_health = run_cli(&svec(&["health", lib_dir.to_str().unwrap(), "--json"]));
        assert_eq!(r_health.exit_code, 0);
        let hv: Value = serde_json::from_str(&r_health.stdout).unwrap();
        assert_eq!(hv["ok"], true);
        assert_eq!(hv["assetCount"], 2);

        // 4. `trove compact --json`
        let r_compact = run_cli(&svec(&["compact", lib_dir.to_str().unwrap(), "--json"]));
        assert_eq!(r_compact.exit_code, 0, "compact stderr={}", r_compact.stderr);

        // 5. `trove pack` + `trove unpack --inspect` + `trove unpack`
        let pack_file = base.join("Demo.trovepack");
        let r_pack = run_cli(&svec(&[
            "pack",
            "--from",
            lib_dir.to_str().unwrap(),
            "--to",
            pack_file.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_pack.exit_code, 0, "pack stdout={} stderr={}", r_pack.stdout, r_pack.stderr);

        let r_insp = run_cli(&svec(&[
            "unpack",
            "--from",
            pack_file.to_str().unwrap(),
            "--inspect",
            "--json",
        ]));
        assert_eq!(r_insp.exit_code, 0);
        let iv: Value = serde_json::from_str(&r_insp.stdout).unwrap();
        assert_eq!(iv["itemCount"], 2);

        let unpacked = base.join("Unpacked.trovelib");
        let r_unp = run_cli(&svec(&[
            "unpack",
            "--from",
            pack_file.to_str().unwrap(),
            "--to",
            unpacked.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_unp.exit_code, 0, "unpack stdout={} stderr={}", r_unp.stdout, r_unp.stderr);

        // 6. `trove export --format dir` & `--format eagle` & `--format original --all`
        let dir_out = base.join("DirExport");
        let r_exp_dir = run_cli(&svec(&[
            "export",
            unpacked.to_str().unwrap(),
            "--out",
            dir_out.to_str().unwrap(),
            "--format",
            "dir",
            "--json",
        ]));
        assert_eq!(r_exp_dir.exit_code, 0, "dir export: {}", r_exp_dir.stdout);
        assert!(dir_out.join("trove-export-manifest.json").is_file());

        let eagle_out = base.join("EagleExport.library");
        let r_exp_eagle = run_cli(&svec(&[
            "export",
            unpacked.to_str().unwrap(),
            "--out",
            eagle_out.to_str().unwrap(),
            "--format",
            "eagle",
            "--json",
        ]));
        assert_eq!(r_exp_eagle.exit_code, 0, "eagle export: {}", r_exp_eagle.stdout);
        assert!(eagle_out.join("metadata.json").is_file());

        let asset_out = base.join("AssetExport");
        let r_exp_orig = run_cli(&svec(&[
            "export",
            unpacked.to_str().unwrap(),
            "--out",
            asset_out.to_str().unwrap(),
            "--format",
            "original",
            "--all",
            "--json",
        ]));
        assert_eq!(r_exp_orig.exit_code, 0, "orig export: {}", r_exp_orig.stdout);

        // 7. `trove migrate` (Eagle -> .trovelib)
        let remigrated = base.join("ReMigrated.trovelib");
        let r_mig = run_cli(&svec(&[
            "migrate",
            "--from",
            eagle_out.to_str().unwrap(),
            "--to",
            remigrated.to_str().unwrap(),
            "--verify-sha256",
            "--json",
        ]));
        assert_eq!(r_mig.exit_code, 0, "migrate: {}", r_mig.stdout);
        let mv: Value = serde_json::from_str(&r_mig.stdout).unwrap();
        assert_eq!(mv["migratedItems"], 2);

        // 8. `--version` and `--help`
        assert_eq!(run_cli(&svec(&["--version"])).exit_code, 0);
        assert_eq!(run_cli(&svec(&["--help"])).exit_code, 0);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave1a_cli_text_counts_force_flag_and_compact_sync_conflict_guard() {
        let base = tmp_dir("wave1a_cli");
        let lib_dir = base.join("Wave1A.trovelib");
        let state_dir = base.join("state");
        fs::create_dir_all(&state_dir).unwrap();
        let _s = Store::create_managed(&lib_dir, "Wave1A").unwrap();
        drop(_s);

        // 1. Help text documents explicit opt-in --force on import
        let r_help = run_cli(&svec(&["import", "--help"]));
        assert_eq!(r_help.exit_code, 0);
        assert!(
            r_help.stdout.contains("--force"),
            "import --help should document --force: {}",
            r_help.stdout
        );

        // 2. Text-mode import prints real imported count (not 0 item(s))
        let inbox = base.join("inbox");
        fs::create_dir_all(&inbox).unwrap();
        let img1 = inbox.join("one.png");
        let img2 = inbox.join("two.png");
        let png_1x1 = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc```\x00\x00\x00\x05\x00\x01\x0d\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82";
        fs::write(&img1, png_1x1).unwrap();
        fs::write(&img2, png_1x1).unwrap();

        let r_imp_txt = run_cli(&svec(&[
            "import",
            lib_dir.to_str().unwrap(),
            img1.to_str().unwrap(),
            img2.to_str().unwrap(),
            "--state-dir",
            state_dir.to_str().unwrap(),
        ]));
        assert_eq!(r_imp_txt.exit_code, 0, "stderr={}", r_imp_txt.stderr);
        assert!(
            r_imp_txt.stdout.contains("Imported 2 item(s)"),
            "expected 'Imported 2 item(s)' in stdout, got: {}",
            r_imp_txt.stdout
        );

        // 3. Text-mode export prints real exported count (not 0 item(s))
        let out_dir = base.join("out_txt");
        let r_exp_txt = run_cli(&svec(&[
            "export",
            lib_dir.to_str().unwrap(),
            "--out",
            out_dir.to_str().unwrap(),
            "--format",
            "original",
            "--all",
            "--state-dir",
            state_dir.to_str().unwrap(),
        ]));
        assert_eq!(r_exp_txt.exit_code, 0, "stderr={}", r_exp_txt.stderr);
        assert!(
            r_exp_txt.stdout.contains("Exported 2 asset(s)"),
            "expected 'Exported 2 asset(s)' in stdout, got: {}",
            r_exp_txt.stdout
        );

        // 4. extract_count_field handles int, array, and nested /result/<field>
        assert_eq!(extract_count_field(&json!({"imported": 3}), "imported"), 3);
        assert_eq!(
            extract_count_field(&json!({"imported": ["A", "B"]}), "imported"),
            2
        );
        assert_eq!(
            extract_count_field(&json!({"result": {"exported": 4}}), "exported"),
            4
        );

        // 5. Sync-conflict file triggers write guard on both `compact` and `import` (default force=false)
        let conflict_file = lib_dir.join("catalog.sqlite-conflict-20260101");
        fs::write(&conflict_file, b"conflict").unwrap();

        let r_compact = run_cli(&svec(&[
            "compact",
            lib_dir.to_str().unwrap(),
            "--state-dir",
            state_dir.to_str().unwrap(),
        ]));
        assert_ne!(
            r_compact.exit_code, 0,
            "compact must refuse when sync conflict file exists"
        );

        let img3 = inbox.join("three.png");
        fs::write(&img3, png_1x1).unwrap();
        let r_imp_blocked = run_cli(&svec(&[
            "import",
            lib_dir.to_str().unwrap(),
            img3.to_str().unwrap(),
            "--state-dir",
            state_dir.to_str().unwrap(),
        ]));
        assert_ne!(
            r_imp_blocked.exit_code, 0,
            "import without --force must respect write guard on sync conflict"
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave2_cli_auto_discovery_health_bitrot_action_open_semantic_and_collect() {
        use std::net::TcpListener;
        use std::thread;

        let base = tmp_dir("wave2_cli");
        let lib_dir = base.join("AutoLib.trovelib");
        let state_dir = base.join("state");
        fs::create_dir_all(&state_dir).unwrap();
        let _s = Store::create_managed(&lib_dir, "AutoLib").unwrap();
        drop(_s);

        // Seed 1 image via explicit import
        let inbox = base.join("inbox");
        fs::create_dir_all(&inbox).unwrap();
        let png_1x1 = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc```\x00\x00\x00\x05\x00\x01\x0d\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82";
        let src_img = inbox.join("sunset_neon.png");
        fs::write(&src_img, png_1x1).unwrap();

        // Write `recent-libraries.json` so CLI auto-discovers library without `<LIB>` / `--lib`!
        fs::write(
            state_dir.join("recent-libraries.json"),
            serde_json::to_vec(&json!([{"path": lib_dir.to_string_lossy()}])).unwrap(),
        )
        .unwrap();

        // 1. Auto-discovered `trove import` (omitting <LIB>!)
        let r_imp = run_cli(&svec(&[
            "import",
            src_img.to_str().unwrap(),
            "--tags",
            "Cyberpunk",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_imp.exit_code, 0, "auto import failed: {} {}", r_imp.stdout, r_imp.stderr);
        let imp_v: Value = serde_json::from_str(&r_imp.stdout).unwrap();
        let asset_id = imp_v["ids"][0].as_str().unwrap().to_string();

        // 2. Auto-discovered `trove search "sunset"` (positional query, no <LIB>!)
        let r_s = run_cli(&svec(&[
            "search",
            "sunset",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_s.exit_code, 0, "auto search failed: {} {}", r_s.stdout, r_s.stderr);
        let sv: Value = serde_json::from_str(&r_s.stdout).unwrap();
        assert_eq!(sv["total"], json!(1));
        assert_eq!(sv["items"][0]["id"], json!(asset_id));

        // 3. `trove action --list` + safe dry-run default vs `--apply`
        let r_list = run_cli(&svec(&["action", "--list", "--json"]));
        assert_eq!(r_list.exit_code, 0);
        let lv: Value = serde_json::from_str(&r_list.stdout).unwrap();
        assert_eq!(lv["count"], json!(57));

        let r_dry = run_cli(&svec(&[
            "action",
            "item.update",
            "--param",
            &format!("id={asset_id}"),
            "--param",
            "star=5",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_dry.exit_code, 0, "dry action failed: {}", r_dry.stdout);
        let dv: Value = serde_json::from_str(&r_dry.stdout).unwrap();
        assert_eq!(dv["dry_run"], json!(true));

        let r_apply = run_cli(&svec(&[
            "action",
            "item.update",
            "--param",
            &format!("id={asset_id}"),
            "--param",
            "star=5",
            "--apply",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_apply.exit_code, 0, "apply action failed: {}", r_apply.stdout);
        let r_chk = run_cli(&svec(&[
            "search",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        let cv: Value = serde_json::from_str(&r_chk.stdout).unwrap();
        assert_eq!(cv["items"][0]["star"], json!(5));

        // 4. `trove open --dry-run` (library, asset ID, --tag, --settings, --reveal)
        let r_open_lib = run_cli(&svec(&[
            "open",
            "--dry-run",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_open_lib.exit_code, 0);
        let ol: Value = serde_json::from_str(&r_open_lib.stdout).unwrap();
        assert!(ol["target"].as_str().unwrap().starts_with("trove://open?path="));

        let r_open_item = run_cli(&svec(&[
            "open",
            &asset_id,
            "--dry-run",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_open_item.exit_code, 0);
        let oi: Value = serde_json::from_str(&r_open_item.stdout).unwrap();
        assert_eq!(oi["target"], json!(format!("trove://item/{asset_id}")));

        let r_open_rev = run_cli(&svec(&[
            "open",
            &asset_id,
            "--reveal",
            "--dry-run",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_open_rev.exit_code, 0);
        let orev: Value = serde_json::from_str(&r_open_rev.stdout).unwrap();
        assert_eq!(orev["mode"], json!("reveal"));
        assert!(Path::new(orev["target"].as_str().unwrap()).is_file());

        let r_open_set = run_cli(&svec(&["open", "--settings=general", "--dry-run"]));
        assert_eq!(r_open_set.exit_code, 0);
        assert_eq!(r_open_set.stdout, "trove://settings/general");

        // 5. `trove semantic` offline lexical fallback + `--no-fallback` error
        let r_sem_fb = run_cli(&svec(&[
            "semantic",
            "sunset",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_sem_fb.exit_code, 0, "semantic fallback failed: {}", r_sem_fb.stdout);
        let sfb: Value = serde_json::from_str(&r_sem_fb.stdout).unwrap();
        assert_eq!(sfb["mode"], json!("lexical_fallback"));
        assert_eq!(sfb["total"], json!(1));

        let r_sem_nofb = run_cli(&svec(&[
            "semantic",
            "sunset",
            "--no-fallback",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_ne!(r_sem_nofb.exit_code, 0);

        // 6. `trove collect --bookmark` offline fallback creates real virtual web_bookmark
        let r_bm_off = run_cli(&svec(&[
            "collect",
            "https://example.com/design-system",
            "--bookmark",
            "--name",
            "Design System",
            "--tags",
            "Ref,Web",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_bm_off.exit_code, 0, "offline bookmark failed: {}", r_bm_off.stdout);
        let bmv: Value = serde_json::from_str(&r_bm_off.stdout).unwrap();
        assert_eq!(bmv["mode"], json!("offline_bookmark"));
        assert!(bmv["id"].as_str().is_some_and(|s| !s.is_empty()));

        // 7. Mock loopback GUI server + `ingest-runtime.json` -> tests `semantic` ANE + `collect` HTTP + discovery
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let asset_id_srv = asset_id.clone();
        let server_handle = thread::spawn(move || {
            for _ in 0..2 {
                let (mut stream, _) = listener.accept().unwrap();
                let mut buf = [0u8; 4096];
                let n = stream.read(&mut buf).unwrap();
                let req_str = String::from_utf8_lossy(&buf[..n]).into_owned();
                assert!(
                    req_str.contains("X-Trove-Token: tok-w2"),
                    "expected X-Trove-Token header, got: {req_str}"
                );
                let body = if req_str.starts_with("POST /api/ai/semantic-search ") {
                    json!({
                        "ok": true,
                        "data": {
                            "model": "siglip2-base",
                            "indexedCount": 1,
                            "items": [{"id": asset_id_srv, "score": 0.94}]
                        }
                    })
                    .to_string()
                } else {
                    json!({
                        "ok": true,
                        "data": {"imported": 1, "ids": ["COL_99"]}
                    })
                    .to_string()
                };
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    body.len(),
                    body
                );
                stream.write_all(resp.as_bytes()).unwrap();
            }
        });

        fs::write(
            state_dir.join("ingest-runtime.json"),
            serde_json::to_vec(&json!({
                "pid": std::process::id(),
                "host": "127.0.0.1",
                "port": port,
                "libraryPath": lib_dir.to_string_lossy(),
                "authRequired": true,
                "token": "tok-w2",
                "updatedAtMs": 1_700_000_000_000i64
            }))
            .unwrap(),
        )
        .unwrap();

        let r_sem_ane = run_cli(&svec(&[
            "semantic",
            "neon skyline",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_sem_ane.exit_code, 0, "semantic ANE failed: {}", r_sem_ane.stdout);
        let sane: Value = serde_json::from_str(&r_sem_ane.stdout).unwrap();
        assert_eq!(
            sane["mode"],
            json!("semantic_ane"),
            "expected semantic_ane, got: {sane}"
        );
        assert_eq!(sane["items"][0]["id"], json!(asset_id));
        assert_eq!(sane["items"][0]["name"], json!("sunset_neon"));

        let r_col_gui = run_cli(&svec(&[
            "collect",
            "https://example.com/poster.png",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_col_gui.exit_code, 0, "gui collect failed: {}", r_col_gui.stdout);
        let cgv: Value = serde_json::from_str(&r_col_gui.stdout).unwrap();
        assert_eq!(cgv["mode"], json!("gui_loopback"));
        server_handle.join().unwrap();

        // 8. `trove health --verify-sha256` passes clean, then detects silent 1-byte bit-rot!
        let r_hc_ok = run_cli(&svec(&[
            "health",
            "--verify-sha256",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_hc_ok.exit_code, 0, "clean bit-rot check failed: {}", r_hc_ok.stdout);
        let hok: Value = serde_json::from_str(&r_hc_ok.stdout).unwrap();
        assert_eq!(hok["bitRot"]["checked"], json!(1));
        assert_eq!(hok["bitRot"]["corrupted"], json!([]));

        // Flip 1 byte in stored media file
        let media_path = PathBuf::from(orev["target"].as_str().unwrap());
        let mut flipped = fs::read(&media_path).unwrap();
        flipped[10] ^= 0xFF;
        fs::write(&media_path, &flipped).unwrap();

        let r_hc_rot = run_cli(&svec(&[
            "health",
            "--verify-sha256",
            "--state-dir",
            state_dir.to_str().unwrap(),
            "--json",
        ]));
        assert_eq!(r_hc_rot.exit_code, 1, "bit-rot check must exit 1 on corruption");
        let hrot: Value = serde_json::from_str(&r_hc_rot.stdout).unwrap();
        assert_eq!(hrot["ok"], json!(false));
        assert_eq!(hrot["bitRot"]["corrupted"].as_array().unwrap().len(), 1);

        let _ = fs::remove_dir_all(&base);
    }
}
