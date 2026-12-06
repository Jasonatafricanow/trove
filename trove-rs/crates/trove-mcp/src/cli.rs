//! Stdio JSON-RPC 2.0 driver and CLI argument parser for `trove-mcp` / `TroveNative --mcp`.

use serde_json::{json, Value};
use std::io::{self, BufRead, BufWriter, Write};
use std::path::{Path, PathBuf};
use trove_core::is_valid_library_dir;
use trove_core::platform::state_dir_default;
use trove_store::{probe_library, LibraryKind};

use crate::http_transport;
use crate::semantic_client::{parse_loopback_gui_url, read_discovery};
use crate::{handle_msg, Session};

/// Drive the stdio JSON-RPC 2.0 loop over arbitrary `BufRead` / `Write` streams.
pub fn run_mcp_stdio_io<R: BufRead, W: Write>(sess: &mut Session, reader: R, mut writer: W) {
    for line_res in reader.lines() {
        let Ok(line) = line_res else { break };
        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }
        let payload = match serde_json::from_str::<Value>(trimmed) {
            Ok(msg) => handle_msg(sess, &msg),
            Err(e) => Some(json!({
                "jsonrpc": "2.0",
                "id": Value::Null,
                "error": {"code": -32700, "message": format!("JSON 解析失败：{e}")}
            })),
        };
        if let Some(resp) = payload {
            let s = serde_json::to_string(&resp).unwrap_or_else(|_| "{}".into());
            let _ = writer.write_all(s.as_bytes());
            let _ = writer.write_all(b"\n");
            let _ = writer.flush();
        }
    }
}

fn mcp_usage() -> &'static str {
    concat!(
        "trove-mcp — Trove Native MCP 2.0 Server (stdio / Streamable HTTP)\n",
        "\n",
        "Usage:\n",
        "  trove-mcp [--lib <PATH>] [OPTIONS]\n",
        "  TroveNative --mcp [--lib <PATH>] [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --lib <PATH>         Path to .trovelib, In-Place folder, or Eagle .library\n",
        "                       (optional when TroveNative is running; auto-discovers active library)\n",
        "  --inplace            Open a plain directory as an In-Place library\n",
        "  --allow-write        Enable write actions (default: read-only)\n",
        "  --state-dir <DIR>    Override STATE_DIR (for In-Place libraries & discovery)\n",
        "  --cache-dir <DIR>    Override index cache directory\n",
        "  --gui-url <URL>      Loopback TroveNative GUI URL for semantic search bridge\n",
        "  --gui-token <TOK>    Auth token for the loopback GUI bridge\n",
        "  --http <ADDR>        Serve Streamable HTTP instead of stdio (e.g. 127.0.0.1:8775)\n",
        "  --token <SECRET>     Require X-Trove-Token / Bearer secret for --http\n",
        "  -V, --version        Show version and exit\n",
        "  -h, --help           Show this help message and exit"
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
/// `TroveNative --mcp ...`) and run the unified MCP 2.0 server (stdio default, or optional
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
    );
    eprintln!(
        "[mcp] Trove 资源库 {}（{}·{}）",
        resolved.display(),
        sess.library_mode_label(),
        if allow_write { "写操作已启用" } else { "只读" }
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
