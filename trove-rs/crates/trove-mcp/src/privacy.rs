//! Fail-closed `NO_MCP` privacy isolation, zero-oracle visibility guards,
//! undo-log privacy inspection, and shared MCP item scope filter.

use rusqlite::OptionalExtension;
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use trove_core::{valid_id, ItemRecord, Library};
use trove_store::UndoOp;
use trove_types::AssetDomain;

/// Actions that cannot be invoked or exposed over MCP (privacy boundary / admin / host-FS escape).
pub fn is_mcp_restricted_action(name: &str) -> bool {
    matches!(
        name,
        "folder.set_privacy"
            | "import.files"
            | "import.tree"
            | "export.transform"
            | "snapshot.create"
            | "snapshot.list"
            | "snapshot.restore"
            | "trash.remove_catalog"
            | "library.compact"
            | "conflict.inspect"
            | "conflict.resolve"
            | "xmp.sync"
            | "virtual.materialize"
            | "archive.extract_entry"
            | "compound.reconcile"
    )
}

/// Fail-closed check whether a smart folder is visible over MCP (hides any smart folder whose
/// condition rules reference a Private Vault or `mcp_visible = 0` folder).
pub(crate) fn is_smart_folder_mcp_visible(lib: &Library, sf: &Value) -> bool {
    fn walk_conds(lib: &Library, v: &Value) -> bool {
        match v {
            Value::Array(arr) => arr.iter().all(|x| walk_conds(lib, x)),
            Value::Object(obj) => {
                let prop = obj
                    .get("property")
                    .and_then(|x| x.as_str())
                    .unwrap_or("")
                    .trim()
                    .to_ascii_lowercase();
                if matches!(prop.as_str(), "folder" | "folders") {
                    if let Some(val) = obj.get("value") {
                        match val {
                            Value::String(fid) => {
                                let t = fid.trim();
                                if !t.is_empty() && !lib.is_folder_mcp_visible(t) {
                                    return false;
                                }
                            }
                            Value::Array(fids) => {
                                for fv in fids {
                                    if let Some(fid) =
                                        fv.as_str().map(str::trim).filter(|s| !s.is_empty())
                                    {
                                        if !lib.is_folder_mcp_visible(fid) {
                                            return false;
                                        }
                                    }
                                }
                            }
                            _ => {}
                        }
                    }
                }
                obj.values().all(|x| walk_conds(lib, x))
            }
            _ => true,
        }
    }
    sf.get("conditions")
        .map(|c| walk_conds(lib, c))
        .unwrap_or(true)
}

/// Filter `lib.corrupt` diagnostic entries against hidden / Private Vault / `NO_MCP` records
/// and folders (fail-closed: when hidden/vault folders exist, unreadable `.info/metadata.json`
/// entries whose folder membership cannot be verified are excluded).
pub(crate) fn filter_mcp_visible_corrupt(lib: &Library, corrupt: &[String]) -> Vec<String> {
    if corrupt.is_empty() {
        return Vec::new();
    }
    let has_hidden_folders = !lib.effective_vault_folder_ids.is_empty()
        || lib.folder_privacy.values().any(|p| !p.mcp_visible);
    let hidden_item_ids: HashSet<&str> = lib
        .records
        .iter()
        .filter(|r| lib.is_rec_mcp_hidden(r))
        .map(|r| r.id.as_str())
        .collect();
    let hidden_folder_ids: HashSet<&str> = lib
        .effective_vault_folder_ids
        .iter()
        .map(String::as_str)
        .chain(
            lib.folder_privacy
                .iter()
                .filter(|(_, p)| !p.mcp_visible)
                .map(|(fid, _)| fid.as_str()),
        )
        .collect();

    corrupt
        .iter()
        .filter(|entry| {
            if let Some(prefix_id) = entry.split(".info").next() {
                let candidate_id = prefix_id.trim();
                if !candidate_id.is_empty() && entry.contains(".info") {
                    if hidden_item_ids.contains(candidate_id) {
                        return false;
                    }
                    // Fail-closed: if this `.info` failed to parse (not in `id_to_idx`) and
                    // hidden/vault folders exist, its folder membership is unknown -> hide it.
                    if has_hidden_folders && !lib.id_to_idx.contains_key(candidate_id) {
                        return false;
                    }
                }
            }
            if hidden_item_ids.iter().any(|hid| !hid.is_empty() && entry.contains(hid)) {
                return false;
            }
            if hidden_folder_ids
                .iter()
                .any(|hfid| !hfid.is_empty() && entry.contains(hfid))
            {
                return false;
            }
            true
        })
        .cloned()
        .collect()
}

pub(crate) fn check_visible_item<'a>(
    lib: &'a Library,
    iid: &str,
) -> Result<(usize, &'a ItemRecord), String> {
    if iid.is_empty() {
        return Err("要 id（条目 ID）".into());
    }
    if !valid_id(iid) {
        return Err(format!("非法 ID：{iid:?}"));
    }
    let Some(&idx) = lib.id_to_idx.get(iid) else {
        return Err(format!("条目不存在：{iid}"));
    };
    // Fail-closed MCP isolation: return EXACT same error as non-existent ID (zero existence oracle).
    if lib.is_rec_mcp_hidden(&lib.records[idx]) {
        return Err(format!("条目不存在：{iid}"));
    }
    Ok((idx, &lib.records[idx]))
}

/// Resolve a folder filter (ID or display name) strictly within MCP-visible folders.
/// Returns `None` if no filter was specified, or `Some(visible_ids)` (possibly empty when missing/hidden).
pub(crate) fn resolve_mcp_folder_scope(lib: &Library, raw: Option<&str>) -> Option<HashSet<String>> {
    let r = raw.map(str::trim).filter(|s| !s.is_empty())?;
    if lib.folder_nodes.contains_key(r) {
        if !lib.is_folder_mcp_visible(r) {
            return Some(HashSet::new());
        }
        return Some(
            lib.descendants(r)
                .into_iter()
                .filter(|id| lib.is_folder_mcp_visible(id))
                .collect(),
        );
    }
    let want_low = r.to_lowercase();
    let mut matched = HashSet::new();
    for f in lib.mcp_visible_flat_folders() {
        if f.name.to_lowercase() == want_low {
            for desc in lib.descendants(&f.id) {
                if lib.is_folder_mcp_visible(&desc) {
                    matched.insert(desc);
                }
            }
        }
    }
    Some(matched)
}

/// Shared MCP scope filter (folder + tag + ext + domain + deleted + fail-closed `NO_MCP`).
pub(crate) struct McpItemFilter {
    pub folder_scope: Option<HashSet<String>>,
    pub tag_low: Option<String>,
    pub ext_low: Option<String>,
    pub domain: Option<AssetDomain>,
    pub include_deleted: bool,
}

impl McpItemFilter {
    pub(crate) fn from_args(lib: &Library, args: &Map<String, Value>) -> Self {
        let folder_scope =
            resolve_mcp_folder_scope(lib, args.get("folder").and_then(|v| v.as_str()));
        let tag_low = args
            .get("tag")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_lowercase);
        let ext_low = args
            .get("ext")
            .and_then(|v| v.as_str())
            .map(|s| s.trim().trim_start_matches('.'))
            .filter(|s| !s.is_empty())
            .map(str::to_lowercase);
        let domain = args
            .get("domain")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .and_then(AssetDomain::from_key);
        let include_deleted = args
            .get("includeDeleted")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        Self {
            folder_scope,
            tag_low,
            ext_low,
            domain,
            include_deleted,
        }
    }

    #[inline]
    pub(crate) fn is_empty_folder_scope(&self) -> bool {
        self.folder_scope.as_ref().is_some_and(HashSet::is_empty)
    }

    #[inline]
    pub(crate) fn matches(&self, lib: &Library, rec: &ItemRecord) -> bool {
        if lib.is_rec_mcp_hidden(rec) || (rec.is_deleted && !self.include_deleted) {
            return false;
        }
        if let Some(ref fids) = self.folder_scope {
            if !rec.folders.iter().any(|f| fids.contains(f)) {
                return false;
            }
        }
        if let Some(ref tl) = self.tag_low {
            if !rec.tags.iter().any(|t| t.trim().to_lowercase() == *tl) {
                return false;
            }
        }
        if let Some(ref el) = self.ext_low {
            if rec.ext_lower.as_str() != el.as_str() {
                return false;
            }
        }
        if let Some(dom) = self.domain {
            let (rec_dom, _, _, _, _) = rec.effective_taxonomy();
            if rec_dom != dom {
                return false;
            }
        }
        true
    }
}

/// Resolve all MCP-visible item IDs associated with `person_query` (matched by exact person ID
/// or case-insensitive display name across SQLite `people`+`asset_people` and in-memory overlays).
pub(crate) fn resolve_mcp_visible_person_item_ids(
    lib: &Library,
    person_query: &str,
    include_deleted: bool,
) -> HashSet<String> {
    let raw = person_query.trim();
    if raw.is_empty() {
        return HashSet::new();
    }
    let q_low = raw.to_lowercase();
    let mut visible_ids = HashSet::new();

    if let Some(ref mtx) = lib.store {
        let matched_assets: Vec<String> = {
            let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
            let conn = store.conn();
            let mut matched_pids = HashSet::new();
            if let Ok(mut stmt) = conn.prepare_cached("SELECT id, name FROM people") {
                if let Ok(mut rows) = stmt.query([]) {
                    while let Ok(Some(r)) = rows.next() {
                        let pid: String = r.get(0).unwrap_or_default();
                        let pname: String = r.get(1).unwrap_or_default();
                        if pid == raw
                            || (!pname.is_empty() && pname.trim().to_lowercase() == q_low)
                        {
                            matched_pids.insert(pid);
                        }
                    }
                }
            }
            let mut aids = Vec::new();
            if !matched_pids.is_empty() {
                if let Ok(mut stmt) =
                    conn.prepare_cached("SELECT asset_id, person_id FROM asset_people")
                {
                    if let Ok(mut rows) = stmt.query([]) {
                        while let Ok(Some(r)) = rows.next() {
                            let aid: String = r.get(0).unwrap_or_default();
                            let pid: String = r.get(1).unwrap_or_default();
                            if matched_pids.contains(&pid) {
                                aids.push(aid);
                            }
                        }
                    }
                }
            }
            aids
        };
        for aid in matched_assets {
            if let Some(&idx) = lib.id_to_idx.get(&aid) {
                let rec = &lib.records[idx];
                if !lib.is_rec_mcp_hidden(rec) && (!rec.is_deleted || include_deleted) {
                    visible_ids.insert(rec.id.clone());
                }
            }
        }
    }

    for rec in &lib.records {
        if lib.is_rec_mcp_hidden(rec) || (rec.is_deleted && !include_deleted) {
            continue;
        }
        if rec.people.iter().any(|p| p.trim().to_lowercase() == q_low) {
            visible_ids.insert(rec.id.clone());
        }
    }

    visible_ids
}

/// Extra fail-closed MCP privacy guard on folder arrays inside `item.update` / `item.batch_update`
/// (including nested `patch` object) so hidden `NO_MCP` folders can never be probed or written.
pub(crate) fn guard_item_update_folder_params(
    lib: &Library,
    params: &Map<String, Value>,
) -> Result<(), String> {
    let check_folder_list = |arr: &[Value]| -> Result<(), String> {
        for v in arr {
            if let Some(fid) = v.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                if !lib.is_folder_mcp_visible(fid) {
                    return Err(format!("文件夹不存在：{fid}"));
                }
            }
        }
        Ok(())
    };
    let folder_keys = [
        "folders",
        "folders_add",
        "folders_remove",
        "addFolders",
        "removeFolders",
    ];
    for key in folder_keys {
        if let Some(arr) = params.get(key).and_then(|v| v.as_array()) {
            check_folder_list(arr)?;
        }
    }
    if let Some(patch) = params.get("patch").and_then(|v| v.as_object()) {
        for key in folder_keys {
            if let Some(arr) = patch.get(key).and_then(|v| v.as_array()) {
                check_folder_list(arr)?;
            }
        }
    }
    Ok(())
}

#[inline]
fn is_hidden_asset_id(lib: &Library, aid: &str) -> bool {
    !aid.is_empty()
        && lib
            .id_to_idx
            .get(aid)
            .is_some_and(|&idx| lib.is_rec_mcp_hidden(&lib.records[idx]))
}

/// Inspect a serialized `undo_ops_json` / `redo_ops_json` JSON tree and return `true` if ANY
/// operation touches a `NO_MCP` asset, a `mcp_visible = 0` folder (or its subtree), or a
/// privacy mutation. Fails closed (`true`) on malformed JSON.
pub(crate) fn undo_ops_json_touches_hidden_mcp(lib: &Library, ops_json: &str) -> bool {
    const PRIVACY_NO_MCP_BIT: i64 = 2;

    fn walk(lib: &Library, v: &Value, inside_asset: bool, inside_folder: bool) -> bool {
        match v {
            Value::Array(arr) => arr
                .iter()
                .any(|item| walk(lib, item, inside_asset, inside_folder)),
            Value::Object(obj) => {
                if let Some(kind) = obj.get("kind").and_then(|x| x.as_str()) {
                    if kind.to_ascii_lowercase().contains("privacy") {
                        return true;
                    }
                }
                for key in ["mcp_visible", "mcpVisible"] {
                    if obj.get(key).and_then(|x| x.as_bool()) == Some(false) {
                        return true;
                    }
                }
                for key in ["ai_privacy", "aiPrivacy"] {
                    if let Some(bits) = obj.get(key).and_then(|x| x.as_i64()) {
                        if (bits & PRIVACY_NO_MCP_BIT) != 0 {
                            return true;
                        }
                    }
                }
                for key in [
                    "asset_id",
                    "assetId",
                    "cover_asset_id",
                    "coverAssetId",
                    "parent_asset_id",
                    "parentAssetId",
                    "src_asset_id",
                    "srcAssetId",
                    "dst_asset_id",
                    "dstAssetId",
                ] {
                    if let Some(aid) = obj.get(key).and_then(|x| x.as_str()).map(str::trim) {
                        if is_hidden_asset_id(lib, aid) {
                            return true;
                        }
                    }
                }
                for key in ["member_ids", "memberIds"] {
                    if let Some(arr) = obj.get(key).and_then(|x| x.as_array()) {
                        if arr
                            .iter()
                            .filter_map(|x| x.as_str().map(str::trim))
                            .any(|aid| is_hidden_asset_id(lib, aid))
                        {
                            return true;
                        }
                    }
                }
                for key in [
                    "folder_id",
                    "folderId",
                    "parent_id",
                    "parentId",
                    "new_parent_id",
                    "newParentId",
                ] {
                    if let Some(fid) = obj.get(key).and_then(|x| x.as_str()).map(str::trim) {
                        if !fid.is_empty() && !lib.is_folder_mcp_visible(fid) {
                            return true;
                        }
                    }
                }
                for key in ["folder_ids", "folderIds"] {
                    if let Some(arr) = obj.get(key).and_then(|x| x.as_array()) {
                        if arr
                            .iter()
                            .filter_map(|x| x.as_str().map(str::trim))
                            .any(|fid| !fid.is_empty() && !lib.is_folder_mcp_visible(fid))
                        {
                            return true;
                        }
                    }
                }
                if inside_asset {
                    if let Some(aid) = obj.get("id").and_then(|x| x.as_str()).map(str::trim) {
                        if is_hidden_asset_id(lib, aid) {
                            return true;
                        }
                    }
                }
                if inside_folder {
                    if let Some(fid) = obj.get("id").and_then(|x| x.as_str()).map(str::trim) {
                        if !fid.is_empty() && !lib.is_folder_mcp_visible(fid) {
                            return true;
                        }
                    }
                }
                obj.iter()
                    .any(|(k, val)| walk(lib, val, k == "asset", k == "folder"))
            }
            _ => false,
        }
    }

    // Typed exhaustive UndoOp check (covers ALL v1/v2/v3 UndoOp variants via UndoOp::touched_asset_ids).
    if let Ok(typed_ops) = serde_json::from_str::<Vec<UndoOp>>(ops_json) {
        for op in &typed_ops {
            if op
                .touched_asset_ids()
                .into_iter()
                .any(|aid| is_hidden_asset_id(lib, aid))
            {
                return true;
            }
        }
    }

    let Ok(parsed) = serde_json::from_str::<Value>(ops_json) else {
        return true; // fail closed on unreadable undo_log payload
    };
    walk(lib, &parsed, false, false)
}

/// Inspect the top `undo_log` entry for `undo` (`is_undo == true`) or `redo` (`is_undo == false`).
pub(crate) fn peek_top_undo_entry_is_hidden(
    lib: &Library,
    is_undo: bool,
) -> Result<Option<bool>, String> {
    let Some(ref mtx) = lib.store else {
        return Ok(None);
    };
    let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
    let conn = store.conn();
    let cursor: i64 = conn
        .query_row(
            "SELECT value FROM library_meta WHERE key = 'undo_cursor'",
            [],
            |r| r.get::<_, String>(0),
        )
        .optional()
        .map_err(|e| format!("读取 undo_cursor 失败：{e}"))?
        .and_then(|s| s.trim().parse::<i64>().ok())
        .unwrap_or(0);

    let sql = if is_undo {
        "SELECT op, undo_ops_json, redo_ops_json FROM undo_log WHERE seq <= ?1 ORDER BY seq DESC LIMIT 1"
    } else {
        "SELECT op, undo_ops_json, redo_ops_json FROM undo_log WHERE seq > ?1 ORDER BY seq ASC LIMIT 1"
    };
    let row: Option<(String, String, String)> = conn
        .query_row(sql, rusqlite::params![cursor], |r| {
            Ok((r.get(0)?, r.get(1)?, r.get(2)?))
        })
        .optional()
        .map_err(|e| format!("读取 undo_log 栈顶失败：{e}"))?;

    let Some((op_name, undo_json, redo_json)) = row else {
        return Ok(None);
    };
    let hidden = op_name.to_ascii_lowercase().contains("privacy")
        || undo_ops_json_touches_hidden_mcp(lib, &undo_json)
        || undo_ops_json_touches_hidden_mcp(lib, &redo_json);
    Ok(Some(hidden))
}

pub(crate) fn guard_mcp_undo_redo(lib: &Library, is_undo: bool) -> Result<(), String> {
    if peek_top_undo_entry_is_hidden(lib, is_undo)? == Some(true) {
        return Err(
            "MCP 安全隔离：当前历史栈顶操作涉及受隐私保护的资源，拒绝在 MCP 上下文执行撤销/重做"
                .into(),
        );
    }
    Ok(())
}

/// Sanitize `undo` / `redo` response payloads so zero hidden asset/folder IDs or labels
/// (including neighboring `history.undoLabel` / `history.redoLabel`) can leak to MCP clients.
pub(crate) fn sanitize_mcp_undo_redo_response(lib: &Library, val: &mut Value) {
    fn filter_obj(lib: &Library, obj: &mut Map<String, Value>) {
        for key in ["touchedAssetIds", "touched_asset_ids"] {
            if let Some(arr) = obj.get_mut(key).and_then(|v| v.as_array_mut()) {
                arr.retain(|v| {
                    v.as_str()
                        .map(str::trim)
                        .is_some_and(|aid| !is_hidden_asset_id(lib, aid))
                });
            }
        }
        for key in ["touchedFolderIds", "touched_folder_ids"] {
            if let Some(arr) = obj.get_mut(key).and_then(|v| v.as_array_mut()) {
                arr.retain(|v| {
                    v.as_str()
                        .map(str::trim)
                        .is_some_and(|fid| lib.is_folder_mcp_visible(fid))
                });
            }
        }
        if let Some(hist) = obj.get_mut("history").and_then(|v| v.as_object_mut()) {
            if peek_top_undo_entry_is_hidden(lib, true).unwrap_or(Some(true)) == Some(true) {
                hist.insert("canUndo".into(), json!(false));
                hist.insert("undoLabel".into(), Value::Null);
            }
            if peek_top_undo_entry_is_hidden(lib, false).unwrap_or(Some(true)) == Some(true) {
                hist.insert("canRedo".into(), json!(false));
                hist.insert("redoLabel".into(), Value::Null);
            }
        }
    }

    if let Some(root) = val.as_object_mut() {
        filter_obj(lib, root);
        if let Some(res_obj) = root.get_mut("result").and_then(|v| v.as_object_mut()) {
            filter_obj(lib, res_obj);
        }
    }
}
