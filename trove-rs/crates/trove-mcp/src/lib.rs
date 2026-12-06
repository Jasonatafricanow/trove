//! Unified Native Rust MCP 2.5 server (JSON-RPC 2.0, protocols `2025-03-26` / `2025-06-18` /
//! `2024-11-05`) exposed as a library for in-process `TroveNative.app --mcp` execution as well as
//! the standalone `trove-mcp` / `trove mcp` CLI binary.
//!
//! Features:
//! - Default stdio transport (with bidirectional `roots/list` & `notifications/roots/list_changed`)
//!   + optional `--http 127.0.0.1:<port>` Streamable HTTP transport (`Mcp-Session-Id`)
//! - `--toolset core|curate|full` token-budget tiers & repeatable `--allow-root <DIR>`
//! - Multimodal `type: "image"` (`<= 512 px` Base64) thumbnails & 4×4 `#1..#N` contact sheets
//! - Multi-library discovery (`list_libraries`) & safe hot switching (`switch_library`)
//! - Controlled host delivery & ingest (`export_to_root`, `import_from_root`, `collect_url`)
//!   with zero `ureq` dependency, strict `roots` whitelist, `realpath` + `path_is_inside`,
//!   and `NO_MCP` fail-closed privacy isolation
//! - MCP Resources (3 static + 7 templates: `summary`, `moodboards`, `prompts`,
//!   `item/{id}/{thumb,workflow_json,payload,members,transcript,text,bookmarks}`),
//!   3 Curation Prompts & `completion/complete`
//! - Incremental SQLite `PRAGMA data_version` concurrent sync (replaces `sess.forget()`)
//! - Strict fail-closed `NO_MCP` privacy isolation with zero existence oracle across every surface.

mod cli;
pub mod contact_sheet;
pub mod http_transport;
mod privacy;
mod resources;
pub mod roots;
mod schema;
pub mod semantic;
pub mod semantic_client;
pub mod thumb;
mod tools_read;
mod tools_write;

#[cfg(test)]
mod tests;

use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};
use trove_core::platform::state_dir_default;
use trove_core::{detect_library_mode, is_valid_library_dir, Library, LibraryMode};
use trove_store::{probe_library, InPlaceOpenOptions, LibraryKind};
use trove_write::actions::run_action_with_lib_ex;

use crate::privacy::{
    guard_item_update_folder_params, guard_mcp_undo_redo, sanitize_mcp_undo_redo_response,
};
use crate::resources::{
    build_prompts_list, build_resource_templates_list, build_resources_list, complete_argument,
    get_prompt, read_resource,
};
use crate::roots::{effective_allowed_roots, parse_roots_list_result};
use crate::schema::{build_tools_for_toolset, cached_derived_action};
use crate::semantic::SemanticBridgeConfig;
use crate::tools_read::{
    build_library_summary_value, run_color_query, run_library_health_check, run_people_query,
    tool_actions, tool_archive_inspect, tool_compound_members, tool_duplicates,
    tool_item_contact_sheet, tool_item_get, tool_item_reveal_in_gui, tool_item_thumbnail,
    tool_list_folders, tool_list_libraries, tool_list_tags, tool_ocr_search, tool_prompt_render,
    tool_search_items, tool_switch_library, tool_text_search, tool_video_bookmarks_get,
    tool_workflow_query,
};
use crate::tools_write::{
    ensure_write_enabled, run_moodboard_create, run_moodboard_update, run_stack_create,
    run_stack_dissolve, run_stack_update, run_video_bookmarks_mutate, tool_collect_url,
    tool_export_to_root, tool_import_from_root, tool_item_update,
};

pub use cli::{run_mcp_stdio_from_args, run_mcp_stdio_io};
pub use privacy::is_mcp_restricted_action;
pub use schema::build_tools;

/// Tool surface tier controlled via `--toolset core|curate|full` (default `full`).
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum Toolset {
    Core,
    Curate,
    #[default]
    Full,
}

impl Toolset {
    pub fn parse(raw: &str) -> Result<Self, String> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "core" => Ok(Self::Core),
            "curate" => Ok(Self::Curate),
            "full" => Ok(Self::Full),
            other => Err(format!(
                "--toolset 仅支持 core | curate | full（收到 {other:?}）"
            )),
        }
    }

    pub fn as_str(self) -> &'static str {
        match self {
            Self::Core => "core",
            Self::Curate => "curate",
            Self::Full => "full",
        }
    }
}

const DEFAULT_PROTOCOL_VERSION: &str = "2025-03-26";
const SUPPORTED_PROTOCOL_VERSIONS: &[&str] = &["2025-03-26", "2025-06-18", "2024-11-05"];
pub(crate) const DEFAULT_LIMIT: usize = 120;
pub(crate) const DEFAULT_SEARCH_TOOL_LIMIT: usize = 50;
pub(crate) const DEFAULT_SEMANTIC_LIMIT: usize = 30;
pub(crate) const MAX_LIMIT: usize = 500;
pub(crate) const MAX_SEMANTIC_LIMIT: usize = 200;
const MAX_TEXT: usize = 200_000;
pub(crate) const MAX_GROUPS: usize = 200;
pub(crate) const MAX_GROUP_ITEMS: usize = 50;
pub(crate) const MAX_TAG_ROWS: usize = 500;
pub(crate) const MAX_OCR_TEXT_CHARS: usize = 2000;
pub(crate) const DEFAULT_COLOR_SIMILAR_DIST: f64 = 0.25;
pub(crate) const DEFAULT_COLOR_SEARCH_TOLERANCE: f64 = 0.16;

fn negotiate_protocol_version(requested: Option<&str>) -> &'static str {
    if let Some(req) = requested.map(str::trim).filter(|s| !s.is_empty()) {
        for &supported in SUPPORTED_PROTOCOL_VERSIONS {
            if supported == req {
                return supported;
            }
        }
    }
    DEFAULT_PROTOCOL_VERSION
}

pub(crate) fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0)
}

pub(crate) fn gen_workflow_id(prefix: &str) -> String {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    format!(
        "{prefix}_{:x}_{:x}",
        nanos & 0xFFFF_FFFF_FFFF,
        std::process::id()
    )
}

/// Result of calling an MCP tool: JSON text payload plus optional multimodal `type: "image"` blocks.
#[derive(Debug)]
pub struct ToolOutput {
    pub payload: Value,
    pub images: Vec<Value>,
}

impl ToolOutput {
    pub(crate) fn json(payload: Value) -> Self {
        Self {
            payload,
            images: Vec::new(),
        }
    }

    pub(crate) fn with_image(payload: Value, mime_type: &str, base64_data: String) -> Self {
        Self {
            payload,
            images: vec![json!({
                "type": "image",
                "data": base64_data,
                "mimeType": mime_type,
            })],
        }
    }
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
struct StoreSyncCursor {
    data_version: i64,
    undo_seq: i64,
    max_mtime_ms: i64,
    asset_count: usize,
}

pub struct Session {
    pub path: PathBuf,
    pub cache_dir: Option<PathBuf>,
    pub state_dir: Option<PathBuf>,
    pub inplace: bool,
    pub allow_write: bool,
    pub gui_url: Option<String>,
    pub gui_token: Option<String>,
    pub toolset: Toolset,
    pub allow_roots: Vec<PathBuf>,
    pub client_roots: Vec<PathBuf>,
    pub client_supports_roots: bool,
    pub roots_dirty: bool,
    pub lib: Option<Library>,
    sync_cursor: Option<StoreSyncCursor>,
    incremental_sync_count: usize,
    pub(crate) reveal_hook: Option<fn(&str) -> Result<(), String>>,
}

impl Session {
    pub fn new(
        path: PathBuf,
        cache_dir: Option<PathBuf>,
        state_dir: Option<PathBuf>,
        inplace: bool,
        allow_write: bool,
        gui_url: Option<String>,
        gui_token: Option<String>,
    ) -> Self {
        Self {
            path,
            cache_dir,
            state_dir,
            inplace,
            allow_write,
            gui_url,
            gui_token,
            toolset: Toolset::Full,
            allow_roots: Vec::new(),
            client_roots: Vec::new(),
            client_supports_roots: false,
            roots_dirty: false,
            lib: None,
            sync_cursor: None,
            incremental_sync_count: 0,
            reveal_hook: None,
        }
    }

    pub fn with_toolset(mut self, toolset: Toolset) -> Self {
        self.toolset = toolset;
        self
    }

    pub fn with_allow_roots(mut self, allow_roots: Vec<PathBuf>) -> Self {
        self.allow_roots = allow_roots;
        self
    }

    pub fn set_client_roots(&mut self, roots: Vec<PathBuf>) {
        self.client_roots = roots;
        self.roots_dirty = false;
    }

    pub fn apply_roots_list_response(&mut self, val: &Value) -> usize {
        let parsed = parse_roots_list_result(val);
        let n = parsed.len();
        self.set_client_roots(parsed);
        n
    }

    pub fn effective_allowed_roots(&self) -> Vec<PathBuf> {
        let sdir = self.effective_state_dir();
        effective_allowed_roots(&self.allow_roots, &self.client_roots, &self.path, &sdir)
    }

    /// Transactionally open and bind a new library path (leaving current session untouched on error).
    pub fn switch_library(&mut self, new_path: PathBuf, inplace: bool) -> Result<(), String> {
        let idx_dir = self.cache_dir.as_ref().map(|d| d.join("libindex"));
        let sdir = self.effective_state_dir();
        let mut l = if inplace && !is_valid_library_dir(&new_path) {
            Library::open_inplace(&new_path, &sdir, &InPlaceOpenOptions::default())?
        } else {
            Library::open_auto(&new_path, Some(&sdir), idx_dir.as_deref())?
        };
        if !l.cache_hit {
            let _ = l.write_index_cache();
        }
        let cursor = Self::read_store_cursor(&l);
        self.path = l.path.clone();
        self.inplace = l.mode == LibraryMode::InPlace;
        self.sync_cursor = cursor;
        self.lib = Some(l);
        Ok(())
    }

    pub(crate) fn effective_state_dir(&self) -> PathBuf {
        self.state_dir
            .clone()
            .unwrap_or_else(|| state_dir_default(None))
    }

    pub(crate) fn library_mode_label(&self) -> &'static str {
        if let Some(ref l) = self.lib {
            return match l.mode {
                LibraryMode::ManagedV1 => ".trovelib",
                LibraryMode::InPlace => "In-Place",
                LibraryMode::EagleLegacy => "Eagle",
            };
        }
        match detect_library_mode(&self.path) {
            Some(LibraryMode::ManagedV1) => ".trovelib",
            Some(LibraryMode::InPlace) => "In-Place",
            Some(LibraryMode::EagleLegacy) => "Eagle",
            None => {
                if self.inplace {
                    "In-Place"
                } else {
                    let sdir = self.effective_state_dir();
                    match probe_library(&self.path, Some(&sdir)).library_kind {
                        LibraryKind::TroveManaged => ".trovelib",
                        LibraryKind::InPlace => "In-Place",
                        _ => "Eagle",
                    }
                }
            }
        }
    }

    fn read_store_cursor(lib: &Library) -> Option<StoreSyncCursor> {
        if lib.mode == LibraryMode::EagleLegacy {
            return None;
        }
        let mtx = lib.store.as_ref()?;
        let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        let conn = store.conn();
        let data_version: i64 = conn
            .query_row("PRAGMA data_version", [], |r| r.get(0))
            .unwrap_or(0);
        let undo_seq: i64 = conn
            .query_row("SELECT COALESCE(MAX(seq), 0) FROM undo_log", [], |r| r.get(0))
            .unwrap_or(0);
        let (asset_count, max_mtime_ms): (i64, i64) = conn
            .query_row(
                "SELECT COUNT(*), COALESCE(MAX(mtime_ms), 0) FROM assets",
                [],
                |r| Ok((r.get(0)?, r.get(1)?)),
            )
            .unwrap_or((0, 0));
        Some(StoreSyncCursor {
            data_version,
            undo_seq,
            max_mtime_ms,
            asset_count: asset_count.max(0) as usize,
        })
    }

    /// Incrementally refresh in-memory `Library` projection from SQLite without tearing down
    /// the session (`sess.forget()`). Detects concurrent external writes via `PRAGMA data_version`
    /// as well as our own writes on the same connection.
    fn sync_store_incremental(&mut self, hint_ids: Option<&[String]>, force_sync: bool) {
        let Some(ref mut lib) = self.lib else {
            return;
        };
        if lib.mode == LibraryMode::EagleLegacy {
            return;
        }
        let Some(cur) = Self::read_store_cursor(lib) else {
            return;
        };
        if !(force_sync || self.sync_cursor.is_none_or(|prev| prev != cur)) {
            return;
        }

        let mut touched_set: HashSet<String> = hint_ids
            .into_iter()
            .flatten()
            .filter(|id| !id.is_empty())
            .cloned()
            .collect();
        if let Some(ref mtx) = lib.store {
            let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
            if let Ok(mut stmt) = store.conn().prepare_cached(
                "SELECT id, mtime_ms, is_deleted, star, triage, name, ai_privacy FROM assets",
            ) {
                let mut seen_db_ids: HashSet<String> = HashSet::with_capacity(cur.asset_count);
                if let Ok(mut rows) = stmt.query([]) {
                    while let Ok(Some(r)) = rows.next() {
                        let Ok(id) = r.get::<_, String>(0) else {
                            continue;
                        };
                        let mtime_ms: i64 = r.get(1).unwrap_or(0);
                        let is_del: bool = r.get::<_, i64>(2).unwrap_or(0) != 0;
                        let star: i64 = r.get(3).unwrap_or(0);
                        let triage: u8 = r.get::<_, i64>(4).unwrap_or(0).clamp(0, 2) as u8;
                        let name: String = r.get(5).unwrap_or_default();
                        let ai_privacy: u8 = (r.get::<_, i64>(6).unwrap_or(0).max(0) as u8) & 0x07;
                        seen_db_ids.insert(id.clone());
                        match lib.id_to_idx.get(&id) {
                            None => {
                                touched_set.insert(id);
                            }
                            Some(&idx) => {
                                let rec = &lib.records[idx];
                                if rec.mtime != mtime_ms
                                    || rec.is_deleted != is_del
                                    || rec.star.unwrap_or(0) != star
                                    || rec.triage != triage
                                    || rec.name != name
                                    || rec.base_privacy_flags != ai_privacy
                                {
                                    touched_set.insert(id);
                                }
                            }
                        }
                    }
                }
                for existing_id in lib.id_to_idx.keys() {
                    if !seen_db_ids.contains(existing_id) {
                        touched_set.insert(existing_id.clone());
                    }
                }
            };
        }

        let touched_ids: Vec<String> = touched_set.into_iter().collect();
        lib.sync_from_store_delta(&touched_ids, true, None);
        self.sync_cursor = Self::read_store_cursor(lib);
        self.incremental_sync_count += 1;
    }

    pub fn ensure_loaded(&mut self) -> Result<(), String> {
        if self.lib.is_none() {
            let idx_dir = self.cache_dir.as_ref().map(|d| d.join("libindex"));
            let sdir = self.effective_state_dir();
            let mut l = if self.inplace && !is_valid_library_dir(&self.path) {
                Library::open_inplace(&self.path, &sdir, &InPlaceOpenOptions::default())?
            } else {
                Library::open_auto(&self.path, Some(&sdir), idx_dir.as_deref())?
            };
            if !l.cache_hit {
                let _ = l.write_index_cache();
            }
            self.sync_cursor = Self::read_store_cursor(&l);
            self.lib = Some(l);
        } else {
            self.sync_store_incremental(None, false);
        }
        Ok(())
    }

    pub(crate) fn lib_mut(&mut self) -> Result<&Library, String> {
        self.ensure_loaded()?;
        Ok(self.lib.as_ref().unwrap())
    }

    pub(crate) fn forget(&mut self) {
        self.lib = None;
        self.sync_cursor = None;
    }

    /// Sync after our own write: incremental delta refresh on SQLite libraries,
    /// full forget only on legacy JSON Eagle `.library`.
    pub(crate) fn after_self_write(&mut self, action_result: &Value) {
        let is_legacy = self
            .lib
            .as_ref()
            .is_none_or(|l| l.mode == LibraryMode::EagleLegacy);
        if is_legacy {
            self.forget();
            return;
        }
        let mut hints: Vec<String> = Vec::new();
        for key in ["id", "primaryId"] {
            if let Some(id) = action_result.get(key).and_then(|v| v.as_str()) {
                hints.push(id.to_string());
            }
        }
        for key in ["ids", "touched", "touchedAssetIds", "restoredIds"] {
            if let Some(arr) = action_result.get(key).and_then(|v| v.as_array()) {
                hints.extend(arr.iter().filter_map(|v| v.as_str().map(str::to_string)));
            }
        }
        self.sync_store_incremental(Some(&hints), true);
    }
}

pub fn call_tool_ex(
    sess: &mut Session,
    name: &str,
    args: &Map<String, Value>,
) -> Result<ToolOutput, String> {
    match name {
        "list_libraries" => tool_list_libraries(sess),
        "switch_library" => tool_switch_library(sess, args),
        "library_info" => Ok(ToolOutput::json(build_library_summary_value(
            sess.lib_mut()?,
        ))),
        "stats" => Ok(ToolOutput::json(
            serde_json::to_value(sess.lib_mut()?.mcp_summary_stats()).unwrap(),
        )),
        "library_health_check" => Ok(ToolOutput::json(run_library_health_check(sess.lib_mut()?)?)),
        "search_items" => tool_search_items(sess, args),
        "item_get" => tool_item_get(sess, args),
        "item_thumbnail" => tool_item_thumbnail(sess, args),
        "item_contact_sheet" => tool_item_contact_sheet(sess, args),
        "item_reveal_in_gui" => tool_item_reveal_in_gui(sess, args),
        "ocr_search" => Ok(ToolOutput::json(tool_ocr_search(sess, args)?)),
        "prompt_render" => Ok(ToolOutput::json(tool_prompt_render(sess, args)?)),
        "text_search" => Ok(ToolOutput::json(tool_text_search(sess, args)?)),
        "compound_members" => Ok(ToolOutput::json(tool_compound_members(sess, args)?)),
        "archive_inspect" => Ok(ToolOutput::json(tool_archive_inspect(sess, args)?)),
        "workflow_query" => Ok(ToolOutput::json(tool_workflow_query(sess, args)?)),
        "semantic_search" => {
            let sdir = sess.effective_state_dir();
            let gui_url = sess.gui_url.clone();
            let gui_token = sess.gui_token.clone();
            let lib = sess.lib_mut()?;
            let bridge = SemanticBridgeConfig {
                gui_url: gui_url.as_deref(),
                gui_token: gui_token.as_deref(),
            };
            Ok(ToolOutput::json(semantic::run_semantic_search(
                lib, &sdir, &bridge, args,
            )?))
        }
        "color_similar" | "color_search" => Ok(ToolOutput::json(run_color_query(
            sess.lib_mut()?,
            args,
            name == "color_search",
        )?)),
        "people_list" | "list_people" => {
            Ok(ToolOutput::json(run_people_query(sess.lib_mut()?, args)?))
        }
        "list_folders" => tool_list_folders(sess),
        "list_tags" => tool_list_tags(sess),
        "duplicates" => tool_duplicates(sess, args),
        "actions" => Ok(tool_actions(sess)),
        "video_bookmarks_get" => Ok(ToolOutput::json(tool_video_bookmarks_get(sess, args)?)),
        "item_update" => Ok(ToolOutput::json(tool_item_update(sess, args)?)),
        "moodboard_create" => Ok(ToolOutput::json(run_moodboard_create(sess, args)?)),
        "moodboard_update" => Ok(ToolOutput::json(run_moodboard_update(sess, args)?)),
        "stack_create" => Ok(ToolOutput::json(run_stack_create(sess, args)?)),
        "stack_update" => Ok(ToolOutput::json(run_stack_update(sess, args)?)),
        "stack_dissolve" => Ok(ToolOutput::json(run_stack_dissolve(sess, args)?)),
        "video_bookmarks_mutate" => Ok(ToolOutput::json(run_video_bookmarks_mutate(sess, args)?)),
        "export_to_root" => Ok(ToolOutput::json(tool_export_to_root(sess, args)?)),
        "import_from_root" => Ok(ToolOutput::json(tool_import_from_root(sess, args)?)),
        "collect_url" => Ok(ToolOutput::json(tool_collect_url(sess, args)?)),
        _ => {
            let Some(a) = cached_derived_action(name) else {
                return Err(format!("没有这个工具：{name:?}"));
            };
            let aname = a["name"].as_str().unwrap();
            if is_mcp_restricted_action(aname) {
                return Err(format!("MCP 上下文禁止执行受限管理动作：{aname}"));
            }
            if !a.get("needs_write").and_then(|v| v.as_bool()).unwrap_or(false) {
                return Err(format!("没有这个工具：{name:?}"));
            }
            ensure_write_enabled(sess)?;
            let dry = args.get("dry_run").and_then(|v| v.as_bool()).unwrap_or(true);
            let params: Map<String, Value> = args
                .iter()
                .filter(|(k, _)| k.as_str() != "dry_run")
                .map(|(k, v)| (k.clone(), v.clone()))
                .collect();
            sess.ensure_loaded()?;
            if matches!(aname, "item.update" | "item.batch_update") {
                if let Some(ref lib) = sess.lib {
                    guard_item_update_folder_params(lib, &params)?;
                }
            }
            if matches!(aname, "undo" | "redo") {
                if let Some(ref lib) = sess.lib {
                    guard_mcp_undo_redo(lib, aname == "undo")?;
                }
            }
            let mut res = run_action_with_lib_ex(
                aname,
                &sess.path,
                sess.lib.as_ref(),
                Some(&params),
                dry,
                true,
            )
            .map_err(|e| e.to_string())?;
            if !dry {
                sess.after_self_write(&res);
            }
            if matches!(aname, "undo" | "redo") {
                if let Some(ref lib) = sess.lib {
                    sanitize_mcp_undo_redo_response(lib, &mut res);
                }
            }
            if let Some(obj) = res.as_object_mut() {
                obj.insert("dry_run".into(), json!(dry));
            }
            Ok(ToolOutput::json(res))
        }
    }
}

pub fn call_tool(
    sess: &mut Session,
    name: &str,
    args: &Map<String, Value>,
) -> Result<Value, String> {
    call_tool_ex(sess, name, args).map(|o| o.payload)
}

pub fn handle_msg(sess: &mut Session, msg: &Value) -> Option<Value> {
    let Some(obj) = msg.as_object() else {
        return Some(json!({
            "jsonrpc": "2.0",
            "id": Value::Null,
            "error": {"code": -32600, "message": "不是 JSON-RPC 对象"}
        }));
    };
    // Handle client-to-server JSON-RPC response (e.g. response to server's `roots/list` request).
    if !obj.contains_key("method") && obj.contains_key("id") {
        if let Some(res) = obj.get("result") {
            if res.get("roots").is_some() {
                sess.apply_roots_list_response(res);
            }
        }
        return None;
    }

    let mid = obj.get("id").cloned().unwrap_or(Value::Null);
    let has_id = obj.contains_key("id");
    let method = obj.get("method").and_then(|v| v.as_str()).unwrap_or("");
    let params = obj
        .get("params")
        .and_then(|v| v.as_object())
        .cloned()
        .unwrap_or_default();

    let resp = match method {
        "initialize" => {
            if let Some(caps) = params.get("capabilities").and_then(|v| v.as_object()) {
                if let Some(roots_cap) = caps.get("roots") {
                    if !roots_cap.is_null() && roots_cap.as_bool() != Some(false) {
                        sess.client_supports_roots = true;
                        sess.roots_dirty = true;
                    }
                }
            }
            if params.get("roots").is_some() {
                sess.apply_roots_list_response(&Value::Object(params.clone()));
            }
            let negotiated = negotiate_protocol_version(
                params.get("protocolVersion").and_then(|v| v.as_str()),
            );
            let rw = if sess.allow_write { "可写" } else { "只读" };
            let kind = sess.library_mode_label();
            let tier = sess.toolset.as_str();
            json!({
                "jsonrpc": "2.0",
                "id": mid,
                "result": {
                    "protocolVersion": negotiated,
                    "capabilities": {
                        "tools": {"listChanged": false},
                        "resources": {"subscribe": false, "listChanged": false},
                        "prompts": {"listChanged": false},
                        "completions": {},
                    },
                    "serverInfo": {
                        "name": "trove",
                        "title": format!("Trove 资源库（{kind}·{rw}）"),
                        "version": env!("CARGO_PKG_VERSION"),
                    },
                    "instructions": format!(
                        "Trove 资源库（{kind} 模式·{rw}·toolset={tier}）的原生 Rust MCP 2.5 服务：支持多库发现与热切换、4×4 缩略图拼板、GUI 高亮定位、受控 roots 导出/导入与 URL 采集、三层语义检索、OKLab 色彩检索、OCR/全文/书签 Resources、参数补全与策展 Prompts，严格执行 NO_MCP 零泄漏隔离与写前 dry_run 预览。"
                    ),
                }
            })
        }
        "notifications/initialized" | "notifications/cancelled" => return None,
        "notifications/roots/list_changed" => {
            if params.get("roots").is_some() {
                sess.apply_roots_list_response(&Value::Object(params));
            } else {
                // Fail-closed: clear stale client roots immediately and mark dirty for `roots/list` refresh.
                sess.client_roots.clear();
                sess.roots_dirty = true;
            }
            return None;
        }
        "ping" => json!({"jsonrpc": "2.0", "id": mid, "result": {}}),
        "tools/list" => json!({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"tools": build_tools_for_toolset(sess.allow_write, sess.toolset)}
        }),
        "tools/call" => {
            let tname = params.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let targs = params
                .get("arguments")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            let content = match call_tool_ex(sess, tname, &targs) {
                Ok(out) => {
                    let mut text =
                        serde_json::to_string_pretty(&out.payload).unwrap_or_else(|_| "{}".into());
                    if text.chars().count() > MAX_TEXT {
                        let clipped: String = text.chars().take(MAX_TEXT).collect();
                        text = format!("{clipped}\n…（结果被截断；用 limit/offset 缩小范围）");
                    }
                    let mut blocks = vec![json!({"type": "text", "text": text})];
                    blocks.extend(out.images);
                    json!({"content": blocks, "isError": false})
                }
                Err(e) => {
                    eprintln!("[mcp] {tname} failed: {e}");
                    json!({"content": [{"type": "text", "text": e}], "isError": true})
                }
            };
            json!({"jsonrpc": "2.0", "id": mid, "result": content})
        }
        "resources/list" => json!({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"resources": build_resources_list()}
        }),
        "resources/templates/list" => json!({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"resourceTemplates": build_resource_templates_list()}
        }),
        "resources/read" => {
            let uri = params.get("uri").and_then(|v| v.as_str()).unwrap_or("");
            match read_resource(sess, uri) {
                Ok(result) => json!({"jsonrpc": "2.0", "id": mid, "result": result}),
                Err((code, message)) => json!({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "error": {"code": code, "message": message}
                }),
            }
        }
        "prompts/list" => json!({
            "jsonrpc": "2.0",
            "id": mid,
            "result": {"prompts": build_prompts_list()}
        }),
        "prompts/get" => {
            let pname = params.get("name").and_then(|v| v.as_str()).unwrap_or("");
            let pargs = params
                .get("arguments")
                .and_then(|v| v.as_object())
                .cloned()
                .unwrap_or_default();
            match get_prompt(pname, &pargs) {
                Ok(result) => json!({"jsonrpc": "2.0", "id": mid, "result": result}),
                Err((code, message)) => json!({
                    "jsonrpc": "2.0",
                    "id": mid,
                    "error": {"code": code, "message": message}
                }),
            }
        }
        "completion/complete" => match complete_argument(sess, &params) {
            Ok(result) => json!({"jsonrpc": "2.0", "id": mid, "result": result}),
            Err((code, message)) => json!({
                "jsonrpc": "2.0",
                "id": mid,
                "error": {"code": code, "message": message}
            }),
        },
        _ => json!({
            "jsonrpc": "2.0",
            "id": mid,
            "error": {"code": -32601, "message": format!("不认识的方法：{method:?}")}
        }),
    };
    has_id.then_some(resp)
}
