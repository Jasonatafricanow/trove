//! Stdio JSON-RPC 2.0 driver and CLI argument parser for `trove-mcp` / `TroveNative --mcp`.

use serde_json::{json, Value};
use std::collections::VecDeque;
use std::io::{self, BufRead, BufWriter, Write};
use std::path::{Path, PathBuf};
use trove_core::is_valid_library_dir;
use trove_core::platform::state_dir_default;
use trove_store::{probe_library, LibraryKind};

use crate::http_transport;
use crate::semantic_client::{parse_loopback_gui_url, read_discovery};
use crate::{handle_msg, Session, Toolset};

fn is_roots_gated_tool_call(msg: &Value) -> bool {
    msg.get("method").and_then(|v| v.as_str()) == Some("tools/call")
        && matches!(
            msg.get("params")
                .and_then(|p| p.get("name"))
                .and_then(|v| v.as_str()),
            Some("export_to_root" | "import_from_root")
        )
}

fn try_consume_roots_response(
    sess: &mut Session,
    msg: &Value,
    pending_roots_id: &mut Option<String>,
) -> bool {
    let Some(obj) = msg.as_object() else {
        return false;
    };
    if obj.contains_key("method") {
        return false;
    }
    let id_matches = pending_roots_id.as_deref().is_some_and(|want| {
        obj.get("id").and_then(|v| v.as_str()) == Some(want)
    });
    if !id_matches {
        return false;
    }
    *pending_roots_id = None;
    if let Some(res) = obj.get("result") {
        sess.apply_roots_list_response(res);
    } else {
        // Error response to `roots/list` -> fail closed (empty dynamic client roots).
        sess.set_client_roots(Vec::new());
    }
    true
}

fn emit_roots_list_request<W: Write>(
    writer: &mut W,
    roots_seq: &mut u64,
    pending_roots_id: &mut Option<String>,
) {
    *roots_seq += 1;
    let req_id = format!("trove-roots-{}", *roots_seq);
    let req = json!({
        "jsonrpc": "2.0",
        "id": req_id,
        "method": "roots/list",
        "params": {},
    });
    if let Ok(s) = serde_json::to_string(&req) {
        let _ = writer.write_all(s.as_bytes());
        let _ = writer.write_all(b"\n");
        let _ = writer.flush();
        *pending_roots_id = Some(req_id);
    }
}

/// Drive the stdio JSON-RPC 2.0 loop over arbitrary `BufRead` / `Write` streams, including
/// bidirectional MCP `roots/list` requests and dynamic `notifications/roots/list_changed` refresh.
pub fn run_mcp_stdio_io<R: BufRead, W: Write>(sess: &mut Session, mut reader: R, mut writer: W) {
    let mut queued: VecDeque<String> = VecDeque::new();
    let mut pending_roots_id: Option<String> = None;
    let mut roots_seq: u64 = 0;

    loop {
        let line = if let Some(q) = queued.pop_front() {
            q
        } else {
            let mut buf = String::new();
            match reader.read_line(&mut buf) {
                Ok(0) | Err(_) => break,
                Ok(_) => buf,
            }
        };

        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }

        let parsed = match serde_json::from_str::<Value>(trimmed) {
            Ok(v) => v,
            Err(e) => {
                let err = json!({
                    "jsonrpc": "2.0",
                    "id": Value::Null,
                    "error": {"code": -32700, "message": format!("JSON 解析失败：{e}")}
                });
                let s = serde_json::to_string(&err).unwrap_or_else(|_| "{}".into());
                let _ = writer.write_all(s.as_bytes());
                let _ = writer.write_all(b"\n");
                let _ = writer.flush();
                continue;
            }
        };

        if try_consume_roots_response(sess, &parsed, &mut pending_roots_id) {
            continue;
        }

        // If a roots-gated tool is invoked while client roots are dirty, synchronously await the
        // client's `roots/list` response before executing (buffering any interleaved messages).
        if is_roots_gated_tool_call(&parsed) && sess.client_supports_roots && sess.roots_dirty {
            if pending_roots_id.is_none() {
                emit_roots_list_request(&mut writer, &mut roots_seq, &mut pending_roots_id);
            }
            while pending_roots_id.is_some() {
                let mut wait_line = String::new();
                match reader.read_line(&mut wait_line) {
                    Ok(0) | Err(_) => {
                        pending_roots_id = None;
                        break;
                    }
                    Ok(_) => {
                        let wt = wait_line.trim();
                        if wt.is_empty() {
                            continue;
                        }
                        if let Ok(wv) = serde_json::from_str::<Value>(wt) {
                            if try_consume_roots_response(sess, &wv, &mut pending_roots_id) {
                                break;
                            }
                        }
                        queued.push_back(wait_line);
                    }
                }
            }
        }

        let method = parsed
            .get("method")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let payload = handle_msg(sess, &parsed);
        if let Some(resp) = payload {
            let s = serde_json::to_string(&resp).unwrap_or_else(|_| "{}".into());
            let _ = writer.write_all(s.as_bytes());
            let _ = writer.write_all(b"\n");
            let _ = writer.flush();
        }

        // Proactively request `roots/list` once client finishes handshake or notifies roots changed.
        if matches!(
            method.as_str(),
            "notifications/initialized" | "notifications/roots/list_changed"
        ) && sess.client_supports_roots
            && sess.roots_dirty
            && pending_roots_id.is_none()
        {
            emit_roots_list_request(&mut writer, &mut roots_seq, &mut pending_roots_id);
        }
    }
}

fn mcp_usage() -> &'static str {
    concat!(
        "trove-mcp — Trove Native MCP 2.5 Server (stdio / Streamable HTTP)\n",
        "\n",
        "Usage:\n",
        "  trove-mcp [--lib <PATH>] [OPTIONS]\n",
        "  TroveNative --mcp [--lib <PATH>] [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>             Path to .trovelib, In-Place folder, or Eagle .library\n",
        "                           (optional when TroveNative is running; auto-discovers active library)\n",
        "  --inplace                Open a plain directory as an In-Place library\n",
        "  --allow-write            Enable write actions (default: read-only)\n",
        "  --toolset <TIER>         Tool surface tier: core | curate | full (default: full)\n",
        "  --allow-root <DIR>       Whitelist a host directory for export_to_root / import_from_root\n",
        "                           (repeatable; complements MCP client roots/list)\n",
        "  --state-dir <DIR>        Override STATE_DIR (for In-Place libraries & discovery)\n",
        "  --cache-dir <DIR>        Override index cache directory\n",
        "  --gui-url <URL>          Loopback TroveNative GUI URL for semantic/collect bridge\n",
        "  --gui-token <TOK>        Auth token for the loopback GUI bridge\n",
        "  --http <ADDR>            Serve Streamable HTTP instead of stdio (e.g. 127.0.0.1:8775)\n",
        "  --token <SECRET>         Require X-Trove-Token / Bearer secret for --http\n",
        "  -V, --version            Show version and exit\n",
        "  -h, --help               Show this help message and exit"
    )
}

/// Match `--flag value` or `--flag=value` and advance `idx` accordingly.
/// Returns `Ok(Some(val))` if matched, `Ok(None)` if not this flag, or `Err(msg)` if missing value.
fn take_flag_value<'a>(
    args: &'a [String],
    idx: &mut usize,
    flag: &str,
) -> Result<Option<&'a str>, String> {
    let arg = args[*idx].as_str();
    if arg == flag {
        if *idx + 1 < args.len() {
            *idx += 2;
            Ok(Some(args[*idx - 1].as_str()))
        } else {
            Err(format!("参数 {flag} 缺少必需的值"))
        }
    } else if let Some(rest) = arg.strip_prefix(flag).and_then(|s| s.strip_prefix('=')) {
        if rest.is_empty() {
            Err(format!("参数 {flag} 缺少必需的值"))
        } else {
            *idx += 1;
            Ok(Some(rest))
        }
    } else {
        Ok(None)
    }
}

/// Parse CLI arguments (`argv[0..]` — supports `trove-mcp ...`, `trove mcp ...`, and
/// `TroveNative --mcp ...`) and run the unified MCP 2.5 server (stdio default, or optional
/// Streamable HTTP via `--http 127.0.0.1:<port>`). Returns exit code (`0` on clean EOF / `--version` / `--help`).
pub fn run_mcp_stdio_from_args(args: &[String]) -> i32 {
    let mut lib_pos: Option<String> = None;
    let mut lib_opt: Option<String> = None;
    let mut cache_dir: Option<PathBuf> = None;
    let mut state_dir: Option<PathBuf> = None;
    let mut gui_url: Option<String> = None;
    let mut gui_token: Option<String> = None;
    let mut http_bind: Option<String> = None;
    let mut http_token: Option<String> = std::env::var("TROVE_MCP_TOKEN")
        .ok()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let mut toolset = Toolset::Full;
    let mut allow_roots: Vec<PathBuf> = Vec::new();
    let mut inplace = false;
    let mut allow_write = false;

    let mut i = if args.is_empty() { 0 } else { 1 };
    while i < args.len() {
        let arg = args[i].as_str();
        if arg == "-h" || arg == "--help" {
            println!("{}", mcp_usage());
            return 0;
        } else if arg == "--version" || arg == "-V" {
            println!("{}", env!("CARGO_PKG_VERSION"));
            return 0;
        } else if arg == "--mcp" {
            i += 1;
        } else if arg == "--allow-write" {
            allow_write = true;
            i += 1;
        } else if arg == "--inplace" {
            inplace = true;
            i += 1;
        } else {
            macro_rules! try_opt {
                ($flag:literal, $assign:expr) => {
                    match take_flag_value(args, &mut i, $flag) {
                        Ok(Some(v)) => {
                            $assign(v);
                            continue;
                        }
                        Ok(None) => {}
                        Err(e) => {
                            eprintln!("[mcp] {e}\n\n{}", mcp_usage());
                            return 2;
                        }
                    }
                };
            }
            try_opt!("--lib", |v: &str| lib_opt = Some(v.to_string()));
            try_opt!("--cache-dir", |v: &str| cache_dir = Some(PathBuf::from(v)));
            try_opt!("--state-dir", |v: &str| state_dir = Some(PathBuf::from(v)));
            try_opt!("--gui-url", |v: &str| gui_url = Some(v.to_string()));
            try_opt!("--gui-token", |v: &str| gui_token = Some(v.to_string()));
            try_opt!("--http", |v: &str| http_bind = Some(v.to_string()));
            try_opt!("--token", |v: &str| {
                let t = v.trim();
                http_token = (!t.is_empty()).then(|| t.to_string());
            });
            match take_flag_value(args, &mut i, "--toolset") {
                Ok(Some(v)) => match Toolset::parse(v) {
                    Ok(ts) => {
                        toolset = ts;
                        continue;
                    }
                    Err(e) => {
                        eprintln!("[mcp] {e}\n\n{}", mcp_usage());
                        return 2;
                    }
                },
                Ok(None) => {}
                Err(e) => {
                    eprintln!("[mcp] {e}\n\n{}", mcp_usage());
                    return 2;
                }
            }
            match take_flag_value(args, &mut i, "--allow-root") {
                Ok(Some(v)) => {
                    let raw = PathBuf::from(v.trim());
                    let abs = if raw.is_absolute() {
                        raw
                    } else {
                        std::env::current_dir()
                            .map(|c| c.join(&raw))
                            .unwrap_or(raw)
                    };
                    let canon = std::fs::canonicalize(&abs).unwrap_or(abs);
                    allow_roots.push(canon);
                    continue;
                }
                Ok(None) => {}
                Err(e) => {
                    eprintln!("[mcp] {e}\n\n{}", mcp_usage());
                    return 2;
                }
            }

            if !arg.starts_with('-') && lib_pos.is_none() {
                lib_pos = Some(arg.to_string());
                i += 1;
            } else {
                eprintln!("[mcp] 未知参数：{arg}\n\n{}", mcp_usage());
                return 2;
            }
        }
    }

    if let Some(ref u) = gui_url {
        if let Err(e) = parse_loopback_gui_url(u) {
            eprintln!("[mcp] {e}");
            return 2;
        }
    }

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));

    // If `--lib` was omitted, try discovering the active library from `STATE_DIR/ingest-runtime.json`.
    let discovered_lib = if lib_opt.is_none() && lib_pos.is_none() {
        read_discovery(&eff_state)
            .and_then(|d| d.library_path)
            .filter(|s| !s.trim().is_empty())
    } else {
        None
    };

    let Some(lib_raw) = lib_opt.or(lib_pos).or(discovered_lib) else {
        eprintln!(
            "[mcp] 缺少资源库路径：请通过 --lib <库目录> 指定，或先启动 TroveNative 以自动发现当前打开的库。\n\n{}",
            mcp_usage()
        );
        return 2;
    };

    let lib_path = Path::new(&lib_raw);
    let probed_inplace =
        probe_library(lib_path, Some(&eff_state)).library_kind == LibraryKind::InPlace;
    let valid = is_valid_library_dir(lib_path) || probed_inplace || (inplace && lib_path.is_dir());
    if !valid {
        eprintln!("[mcp] 不是有效的 Trove/Eagle/原位资源库：{lib_raw}");
        return 2;
    }

    let resolved = std::fs::canonicalize(lib_path).unwrap_or_else(|_| lib_path.to_path_buf());
    let mut sess = Session::new(
        resolved.clone(),
        cache_dir,
        state_dir,
        inplace || probed_inplace,
        allow_write,
        gui_url,
        gui_token,
    )
    .with_toolset(toolset)
    .with_allow_roots(allow_roots);
    eprintln!(
        "[mcp] Trove 资源库 {}（{}·{}·toolset={}·roots={}）",
        resolved.display(),
        sess.library_mode_label(),
        if allow_write { "写操作已启用" } else { "只读" },
        sess.toolset.as_str(),
        sess.allow_roots.len(),
    );

    if let Some(bind_addr) = http_bind {
        if let Err(e) = http_transport::serve_streamable_http(
            &bind_addr,
            http_token.as_deref(),
            move |msg| handle_msg(&mut sess, msg),
        ) {
            eprintln!("[mcp] HTTP 传输启动失败：{e}");
            return 1;
        }
        return 0;
    }

    let stdin = io::stdin();
    let stdout = io::stdout();
    let out = BufWriter::new(stdout.lock());
    run_mcp_stdio_io(&mut sess, stdin.lock(), out);
    0
}
