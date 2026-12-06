//! Unified `trove` CLI entry point for Raycast, Apple Shortcuts, shell pipelines, and automation.
//!
//! Subcommands:
//!   search   Query assets across `.trovelib`, In-Place, or Eagle `.library`
//!   import   Import files or directory trees into a library
//!   export   Transcode/resize assets or anti-lock-in export (`dir` / `eagle`)
//!   migrate  Convert Eagle `.library`, In-Place folder, or `.eaglepack` into `.trovelib`
//!   pack     Stream-pack a `.trovelib` (full or subset) into a `.trovepack` archive
//!   unpack   Stream-unpack & SHA-256 verify a `.trovepack` archive into `.trovelib`
//!   health   Run SQLite integrity, FK, sync-conflict, and orphan-media health checks
//!   compact  Prune undo log, truncate WAL, and `VACUUM` a catalog database
//!   mcp      Launch the sibling `trove-mcp` MCP 2.0 server (forwards all args)
//!   serve    Launch the sibling `trove-server` HTTP/SSE server (forwards all args)

use serde_json::{json, Value};
use std::path::{Path, PathBuf};
use std::process::{Command, ExitCode};
use trove_core::platform::state_dir_default;
use trove_core::query::QueryParams;
use trove_core::Library;
use trove_migrate::{
    export_trovelib_to_directory, export_trovelib_to_eagle, inspect_trovepack,
    pack_trovelib_to_trovepack, run_migrate_cli, unpack_trovepack_to_trovelib, DirExportOptions,
    EagleExportOptions, FileCopyMode, TrovePackOptions, TroveUnpackOptions,
};
use trove_store::{probe_library, InPlaceOpenOptions, LibraryKind, Store};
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
        "Commands:\n",
        "  search   Query assets in .trovelib / In-Place / Eagle .library\n",
        "  import   Import files or folder trees into a library\n",
        "  export   Export assets (original|jpeg|png|webp|heic) or full library (dir|eagle)\n",
        "  migrate  Migrate Eagle .library, In-Place folder, or .eaglepack to .trovelib\n",
        "  pack     Stream-pack .trovelib (full or subset) into .trovepack\n",
        "  unpack   Stream-unpack & verify .trovepack into .trovelib\n",
        "  health   Check catalog integrity, FKs, sync conflicts, and orphan media\n",
        "  compact  Prune undo log, truncate WAL, and VACUUM SQLite catalog\n",
        "  mcp      Start trove-mcp MCP 2.0 server (forwards all trailing arguments)\n",
        "  serve    Start trove-server HTTP/SSE server (forwards all trailing arguments)\n",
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
        "Usage: trove search <LIB> [OPTIONS]\n",
        "\n",
        "Options:\n",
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
        "  --state-dir <PATH>   Override STATE_DIR (for In-Place libraries)\n",
        "  --json               Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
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
            other if !other.starts_with('-') && lib_path.is_none() => {
                lib_path = Some(PathBuf::from(other));
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let Some(lib_p) = lib_path else {
        return CliOutput::err(2, format!("missing library path\n\n{usage}"), as_json);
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
        "Usage: trove import <LIB> <PATH>... [OPTIONS]\n",
        "\n",
        "Options:\n",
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
    let mut sources: Vec<String> = Vec::new();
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
                if lib_path.is_none() {
                    lib_path = Some(PathBuf::from(other));
                } else {
                    sources.push(other.to_string());
                }
            }
            other => return CliOutput::err(2, format!("unknown argument '{other}'\n\n{usage}"), as_json),
        }
        i += 1;
    }

    let Some(lib_p) = lib_path else {
        return CliOutput::err(2, format!("missing library path\n\n{usage}"), as_json);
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
        "Usage: trove export <LIB> --out <DIR> [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --out <DIR>                Destination directory (must lie outside the library)\n",
        "  --format <FMT>             original (default) | jpeg | png | webp | heic | dir | eagle\n",
        "                             ('dir' exports full .trovelib to folder tree + .xmp; 'eagle' exports .library)\n",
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

    let (Some(lib_p), Some(out_p)) = (lib_path, out_dir) else {
        return CliOutput::err(2, format!("both library path and --out are required\n\n{usage}"), as_json);
    };

    // Anti-lock-in whole-library exports: `--format dir` and `--format eagle`
    if format == "dir" || format == "directory" {
        let opts = DirExportOptions {
            file_mode,
            write_xmp_sidecars: write_xmp,
            include_deleted,
            dry_run,
        };
        return match export_trovelib_to_directory(&lib_p, &out_p, opts) {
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
        "Usage: trove health <LIB> [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --state-dir <PATH>   Override STATE_DIR (for In-Place libraries)\n",
        "  --json               Emit JSON output"
    );

    let mut lib_path: Option<PathBuf> = None;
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

    let Some(lib_p) = lib_path else {
        return CliOutput::err(2, format!("missing library path\n\n{usage}"), as_json);
    };

    let eff_state = state_dir
        .clone()
        .unwrap_or_else(|| state_dir_default(None));
    let probed = probe_library(&lib_p, Some(&eff_state));

    match probed.library_kind {
        LibraryKind::TroveManaged | LibraryKind::InPlace => {
            let store = match open_store_auto(&lib_p, state_dir.as_deref()) {
                Ok(s) => s,
                Err(e) => return CliOutput::err(1, e, as_json),
            };
            match store.health_check() {
                Ok(rep) => {
                    let exit = if rep.ok { 0 } else { 1 };
                    if as_json {
                        CliOutput {
                            exit_code: exit,
                            stdout: serde_json::to_string_pretty(&rep).unwrap_or_default(),
                            stderr: String::new(),
                        }
                    } else {
                        CliOutput {
                            exit_code: exit,
                            stdout: format!(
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
                            ),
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
        "Usage: trove compact <LIB> [OPTIONS]\n",
        "\n",
        "Options:\n",
        "  --state-dir <PATH>   Override STATE_DIR (for In-Place libraries)\n",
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

    let Some(lib_p) = lib_path else {
        return CliOutput::err(2, format!("missing library path\n\n{usage}"), as_json);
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
}
