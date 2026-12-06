//! Safe `.eaglepack` (ZIP stored / DEFLATE) parser and importer into `.trovelib` v1.
//!
//! Security & integrity guarantees:
//! - Pure-Rust zero-new-dependency ZIP + RFC 1951 DEFLATE reader with CRC-32 verification and
//!   decompression-bomb output caps.
//! - **Fail-closed zip-slip protection**: every archive member path is validated before extraction
//!   (rejecting `..`, absolute paths, Windows drive letters/colons, NUL bytes, symlinks, and any
//!   canonical path escaping the staging root). Malicious entries abort the entire import with
//!   `MigrationError::InvalidSource` and leave zero files on disk.
//! - Supports both Eagle pack layouts (`pack.json` + `<id>.info/`, and `.library`-shaped trees
//!   with nested wrapper folders), targeting either a brand-new `.trovelib` (atomic staging rename)
//!   or an existing `.trovelib` (single-transaction ACID merge with Undo support).

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;
use trove_core::asset::{image_dims_stdlib, probe_asset_for_import};
use trove_core::meta_probe::probe_file;
use trove_core::platform::{is_junk_name, path_is_inside, same_path};
use trove_core::record::valid_id;
use trove_store::{
    managed_media_rel_path, now_ms, AssetAiMetaRow, AssetExifRow, AssetRow, AssetUpsert,
    FolderCreate, Store,
};
use trove_types::norm_ext;

#[cfg(test)]
use crate::zip_io::{inflate_raw_deflate, ZIP_CD_SIG, ZIP_EOCD_SIG, ZIP_LOCAL_SIG};
use crate::zip_io::{
    extract_zip_entry_streaming, read_zip_central_directory, read_zip_entry_bytes_capped,
    validate_member_path as validate_zip_member_path, PathCheck as SafePathDecision, ZipEntry,
    SKIP_DIR_NAMES, STREAM_BUF_BYTES,
};
use crate::{
    clean_palettes, staging_path_for, val_f64, val_i64, MigrateResult, MigrationError,
    MigrationOptions, StagingGuard,
};

const MAX_ZIP_ENTRIES: usize = 500_000;
const MAX_SINGLE_ENTRY_BYTES: u64 = 512 * 1024 * 1024;
const MAX_TOTAL_EXTRACT_BYTES: u64 = 4 * 1024 * 1024 * 1024;

static PACK_TMP_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EaglePackReport {
    pub ok: bool,
    pub dry_run: bool,
    pub src_path: String,
    pub dst_path: String,
    pub library_id: String,
    pub created_new_library: bool,
    pub total_items: usize,
    pub imported_items: usize,
    pub skipped_items: usize,
    pub missing_files: usize,
    pub folders_created: usize,
    pub tags_imported: usize,
    pub total_bytes: u64,
    pub elapsed_ms: u64,
    pub warnings: Vec<String>,
}

/// Returns `true` if `path` looks like an `.eaglepack` / `.zip` archive file.
pub fn is_eaglepack_file(path: &Path) -> bool {
    if !path.is_file() {
        return false;
    }
    if let Some(ext) = path.extension().and_then(|s| s.to_str()) {
        if ext.eq_ignore_ascii_case("eaglepack") || ext.eq_ignore_ascii_case("zip") {
            return true;
        }
    }
    if let Ok(mut f) = File::open(path) {
        let mut magic = [0u8; 4];
        if f.read_exact(&mut magic).is_ok() {
            return magic == [0x50, 0x4B, 0x03, 0x04] || magic == [0x50, 0x4B, 0x05, 0x06];
        }
    }
    false
}

/// Validate all entries fail-closed for zip-slip / symlinks, and optionally extract them into `dest_dir`
/// using constant-RAM (64 KiB) streaming via `zip_io`.
fn validate_and_extract_zip(
    pack_path: &Path,
    extract_dir: Option<&Path>,
) -> MigrateResult<Vec<(Vec<String>, ZipEntry)>> {
    let mut f = File::open(pack_path).map_err(|e| {
        MigrationError::InvalidSource(format!("cannot open {}: {e}", pack_path.display()))
    })?;
    let entries = read_zip_central_directory(&mut f, MAX_ZIP_ENTRIES, ".eaglepack")?;

    let mut total_uncomp = 0u64;
    let mut validated: Vec<(Vec<String>, ZipEntry)> = Vec::with_capacity(entries.len());

    // Pass 1: Fail-closed security check on EVERY entry BEFORE writing a single byte!
    for entry in entries {
        if entry.is_symlink {
            return Err(MigrationError::InvalidSource(format!(
                "zip-slip symlink entry rejected in eaglepack: {:?}",
                entry.raw_name
            )));
        }
        match validate_zip_member_path(&entry.raw_name) {
            SafePathDecision::Unsafe(reason) => {
                return Err(MigrationError::InvalidSource(format!(
                    "zip-slip path traversal rejected in eaglepack entry {:?}: {reason}",
                    entry.raw_name
                )));
            }
            SafePathDecision::SkipJunk => continue,
            SafePathDecision::Valid(parts) => {
                total_uncomp = total_uncomp.saturating_add(entry.uncompressed_size);
                if total_uncomp > MAX_TOTAL_EXTRACT_BYTES {
                    return Err(MigrationError::InvalidSource(
                        "eaglepack total uncompressed size exceeds safety cap".into(),
                    ));
                }
                validated.push((parts, entry));
            }
        }
    }

    // Pass 2: Stream-extract validated entries (64 KiB buffer) with canonical containment check.
    if let Some(dest) = extract_dir {
        fs::create_dir_all(dest)?;
        let canon_dest = fs::canonicalize(dest).unwrap_or_else(|_| dest.to_path_buf());
        let mut buf = vec![0u8; STREAM_BUF_BYTES];
        for (parts, entry) in &validated {
            let mut target = canon_dest.clone();
            for seg in parts {
                target.push(seg);
            }
            if !path_is_inside(&target, &canon_dest) {
                return Err(MigrationError::InvalidSource(format!(
                    "zip-slip canonical escape rejected: {:?}",
                    entry.raw_name
                )));
            }
            if entry.is_dir {
                fs::create_dir_all(&target)?;
                continue;
            }
            if let Some(parent) = target.parent() {
                fs::create_dir_all(parent)?;
                let canon_parent = fs::canonicalize(parent).unwrap_or_else(|_| parent.to_path_buf());
                if canon_parent != canon_dest && !path_is_inside(&canon_parent, &canon_dest) {
                    return Err(MigrationError::InvalidSource(format!(
                        "zip-slip parent escape rejected: {:?}",
                        entry.raw_name
                    )));
                }
            }
            let _ = extract_zip_entry_streaming(
                &mut f,
                entry,
                &target,
                &mut buf,
                MAX_SINGLE_ENTRY_BYTES,
                false,
                false,
            )?;
        }
    }

    Ok(validated)
}

// ============================================================================
// Eagle Pack Content Classification & `.trovelib` Ingestion
// ============================================================================

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum JsonKind {
    Pack,
    Item,
    Library,
}

fn classify_json(obj: &Map<String, Value>) -> Option<JsonKind> {
    if obj.get("images").and_then(|v| v.as_array()).is_some() {
        return Some(JsonKind::Pack);
    }
    if obj
        .get("id")
        .and_then(|v| v.as_str())
        .is_some_and(|s| !s.trim().is_empty())
    {
        return Some(JsonKind::Item);
    }
    if obj.get("folders").and_then(|v| v.as_array()).is_some()
        || obj.get("smartFolders").and_then(|v| v.as_array()).is_some()
        || obj.get("orderedList").and_then(|v| v.as_array()).is_some()
    {
        return Some(JsonKind::Library);
    }
    None
}

fn descend_content_root(mut root: PathBuf) -> PathBuf {
    for _ in 0..8 {
        let Ok(rd) = fs::read_dir(&root) else {
            break;
        };
        let entries: Vec<PathBuf> = rd
            .flatten()
            .map(|e| e.path())
            .filter(|p| {
                let nm = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
                !SKIP_DIR_NAMES.contains(&nm) && !is_junk_name(nm)
            })
            .collect();
        let marked = entries.iter().any(|p| {
            let nm = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
            (p.is_dir() && (nm.ends_with(".info") || nm == "images"))
                || nm == "pack.json"
                || nm == "metadata.json"
        });
        if marked || entries.len() != 1 || !entries[0].is_dir() {
            break;
        }
        root = entries[0].clone();
    }
    root
}

fn collect_json_files(dir: &Path, out: &mut Vec<PathBuf>) {
    let Ok(rd) = fs::read_dir(dir) else {
        return;
    };
    let mut entries: Vec<PathBuf> = rd.flatten().map(|e| e.path()).collect();
    entries.sort();
    for p in entries {
        let nm = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
        if SKIP_DIR_NAMES.contains(&nm) || is_junk_name(nm) {
            continue;
        }
        if p.is_dir() {
            collect_json_files(&p, out);
        } else if p
            .extension()
            .and_then(|s| s.to_str())
            .is_some_and(|e| e.eq_ignore_ascii_case("json"))
        {
            out.push(p);
        }
    }
}

fn is_thumb_filename(name: &str) -> bool {
    let low = name.to_ascii_lowercase();
    low.ends_with("_thumbnail.png") || low.ends_with("_thumbnail.jpg") || low.contains("_thumbnail")
}

fn pick_asset_in_dir(dir: &Path, name: &str, ext: &str) -> Option<PathBuf> {
    let rd = fs::read_dir(dir).ok()?;
    let mut cands: Vec<PathBuf> = Vec::new();
    for e in rd.flatten() {
        let p = e.path();
        if !p.is_file() {
            continue;
        }
        let fnm = p.file_name().and_then(|s| s.to_str()).unwrap_or("");
        if fnm.starts_with('.') || is_junk_name(fnm) || is_thumb_filename(fnm) {
            continue;
        }
        let low = fnm.to_ascii_lowercase();
        if low.ends_with(".json") || low.ends_with(".url") || low.ends_with(".webloc") {
            continue;
        }
        cands.push(p);
    }
    if cands.is_empty() {
        return None;
    }
    let clean_n = name.trim().to_ascii_lowercase();
    let clean_e = ext.trim().trim_start_matches('.').to_ascii_lowercase();
    if !clean_n.is_empty() && !clean_e.is_empty() {
        let want = format!("{clean_n}.{clean_e}");
        if let Some(p) = cands.iter().find(|p| {
            p.file_name()
                .and_then(|s| s.to_str())
                .is_some_and(|f| f.to_ascii_lowercase() == want)
        }) {
            return Some(p.clone());
        }
    }
    if !clean_n.is_empty() {
        if let Some(p) = cands.iter().find(|p| {
            p.file_stem()
                .and_then(|s| s.to_str())
                .is_some_and(|s| s.to_ascii_lowercase() == clean_n)
        }) {
            return Some(p.clone());
        }
    }
    cands
        .into_iter()
        .max_by_key(|p| fs::metadata(p).map(|m| m.len()).unwrap_or(0))
}

#[derive(Clone)]
struct PackFolderNode {
    src_id: String,
    parent_src_id: Option<String>,
    name: String,
    description: String,
    icon: String,
    icon_color: String,
    sort_order: i64,
    order_by: String,
    sort_increase: bool,
}

fn walk_pack_folders(
    nodes: &[Value],
    parent: Option<&str>,
    seen: &mut HashSet<String>,
    out: &mut Vec<PackFolderNode>,
) {
    for (idx, n) in nodes.iter().enumerate() {
        let Some(obj) = n.as_object() else { continue };
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        if id.is_empty() || !seen.insert(id.clone()) {
            continue;
        }
        let name = obj
            .get("name")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        out.push(PackFolderNode {
            src_id: id.clone(),
            parent_src_id: parent.map(str::to_string),
            name: if name.is_empty() { id.clone() } else { name },
            description: obj
                .get("description")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            icon: obj
                .get("icon")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            icon_color: obj
                .get("iconColor")
                .and_then(|v| v.as_str())
                .unwrap_or("")
                .to_string(),
            sort_order: idx as i64,
            order_by: obj
                .get("orderBy")
                .and_then(|v| v.as_str())
                .filter(|s| !s.is_empty())
                .unwrap_or("GLOBAL")
                .to_string(),
            sort_increase: obj
                .get("sortIncrease")
                .and_then(|v| v.as_bool())
                .unwrap_or(true),
        });
        if let Some(ch) = obj.get("children").and_then(|v| v.as_array()) {
            walk_pack_folders(ch, Some(&id), seen, out);
        }
    }
}

fn val_str_list(v: Option<&Value>) -> Vec<String> {
    match v {
        Some(Value::Array(arr)) => arr
            .iter()
            .filter_map(|x| x.as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_string))
            .collect(),
        Some(Value::String(s)) if !s.trim().is_empty() => vec![s.trim().to_string()],
        _ => Vec::new(),
    }
}

fn generate_non_colliding_id(preferred: &str, used: &mut HashSet<String>) -> String {
    if valid_id(preferred) && !used.contains(preferred) {
        used.insert(preferred.to_string());
        return preferred.to_string();
    }
    let ts = now_ms().max(0) as u64;
    let mut seq = PACK_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    loop {
        let cand = format!("EP{ts:011X}{seq:04X}");
        if used.insert(cand.clone()) {
            return cand;
        }
        seq = seq.wrapping_add(1);
    }
}

/// Inspect an `.eaglepack` archive without writing any destination `.trovelib`
/// (still runs full fail-closed zip-slip validation on every entry!).
pub fn inspect_eaglepack(pack_path: &Path) -> MigrateResult<EaglePackReport> {
    let started = Instant::now();
    let entries = validate_and_extract_zip(pack_path, None)?;
    let mut f = File::open(pack_path)?;
    let mut item_ids: HashSet<String> = HashSet::new();
    let mut folders: Vec<PackFolderNode> = Vec::new();
    let mut seen_folders: HashSet<String> = HashSet::new();
    let mut tags: HashSet<String> = HashSet::new();
    let mut warnings = Vec::new();
    let mut total_bytes = 0u64;

    for (parts, entry) in &entries {
        if entry.is_dir {
            continue;
        }
        total_bytes = total_bytes.saturating_add(entry.uncompressed_size);
        let Some(fname) = parts.last() else { continue };
        if !fname.to_ascii_lowercase().ends_with(".json") {
            continue;
        }
        let Ok(bytes) = read_zip_entry_bytes_capped(&mut f, entry, MAX_SINGLE_ENTRY_BYTES) else {
            warnings.push(format!("failed to read JSON member: {}", entry.raw_name));
            continue;
        };
        let Ok(Value::Object(obj)) = serde_json::from_slice::<Value>(&bytes) else {
            warnings.push(format!("invalid JSON member: {}", entry.raw_name));
            continue;
        };
        match classify_json(&obj) {
            Some(JsonKind::Pack) => {
                if let Some(arr) = obj.get("folders").and_then(|v| v.as_array()) {
                    walk_pack_folders(arr, None, &mut seen_folders, &mut folders);
                }
                if let Some(imgs) = obj.get("images").and_then(|v| v.as_array()) {
                    for im in imgs {
                        if let Some(mo) = im.as_object() {
                            if let Some(id) = mo.get("id").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                                if !valid_id(id) {
                                    return Err(MigrationError::InvalidSource(format!(
                                        "invalid item id in eaglepack pack.json: {id:?}"
                                    )));
                                }
                                item_ids.insert(id.to_string());
                            }
                            for t in val_str_list(mo.get("tags")) {
                                tags.insert(t);
                            }
                        }
                    }
                }
            }
            Some(JsonKind::Item) => {
                if let Some(id) = obj.get("id").and_then(|v| v.as_str()) {
                    item_ids.insert(id.trim().to_string());
                }
                for t in val_str_list(obj.get("tags")) {
                    tags.insert(t);
                }
            }
            Some(JsonKind::Library) => {
                if let Some(arr) = obj.get("folders").and_then(|v| v.as_array()) {
                    walk_pack_folders(arr, None, &mut seen_folders, &mut folders);
                }
            }
            None => {}
        }
    }

    Ok(EaglePackReport {
        ok: true,
        dry_run: true,
        src_path: pack_path.to_string_lossy().into_owned(),
        dst_path: String::new(),
        library_id: String::new(),
        created_new_library: false,
        total_items: item_ids.len(),
        imported_items: 0,
        skipped_items: 0,
        missing_files: 0,
        folders_created: folders.len(),
        tags_imported: tags.len(),
        total_bytes,
        elapsed_ms: started.elapsed().as_millis() as u64,
        warnings,
    })
}

/// Safely import an `.eaglepack` archive into a `.trovelib` package.
///
/// - If `dst_trovelib` does not exist: creates a new `.trovelib` atomically via `<dst>.migrating`.
/// - If `dst_trovelib` already exists as a valid `.trovelib`: merges folders and assets in a single
///   ACID transaction with Undo support.
/// - Any zip-slip path traversal or symlink entry fails closed immediately before writing anything.
pub fn import_eaglepack_to_trovelib(
    pack_path: &Path,
    dst_trovelib: &Path,
    opts: MigrationOptions,
) -> MigrateResult<EaglePackReport> {
    let started = Instant::now();
    if !pack_path.is_file() {
        return Err(MigrationError::InvalidSource(format!(
            "eaglepack file does not exist: {}",
            pack_path.display()
        )));
    }
    if dst_trovelib.as_os_str().is_empty() {
        return Err(MigrationError::InvalidDestination(
            "destination .trovelib path cannot be empty".into(),
        ));
    }
    if same_path(pack_path, dst_trovelib) {
        return Err(MigrationError::InvalidDestination(
            "destination cannot be the same as source .eaglepack".into(),
        ));
    }

    if opts.dry_run {
        let mut rep = inspect_eaglepack(pack_path)?;
        rep.dst_path = dst_trovelib.to_string_lossy().into_owned();
        rep.created_new_library = !dst_trovelib.exists();
        return Ok(rep);
    }

    let existing_trovelib =
        dst_trovelib.join("manifest.json").is_file() && dst_trovelib.join("catalog.sqlite").is_file();
    if dst_trovelib.exists() && !existing_trovelib {
        return Err(MigrationError::InvalidDestination(format!(
            "destination exists and is not a valid .trovelib package: {}",
            dst_trovelib.display()
        )));
    }

    // Create isolated temporary extraction workspace with RAII cleanup guard
    let seq = PACK_TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let extract_tmp = std::env::temp_dir().join(format!(
        "trove_eaglepack_extract_{}_{}_{seq}",
        std::process::id(),
        now_ms()
    ));
    let _extract_guard = StagingGuard::new(extract_tmp.clone());

    // Fail-closed zip-slip validation + safe extraction
    validate_and_extract_zip(pack_path, Some(&extract_tmp))?;

    let content_root = descend_content_root(extract_tmp.clone());
    let mut json_files = Vec::new();
    collect_json_files(&content_root, &mut json_files);

    let mut metas: HashMap<String, Map<String, Value>> = HashMap::new();
    let mut item_dirs: HashMap<String, PathBuf> = HashMap::new();
    let mut pack_lists: Vec<Map<String, Value>> = Vec::new();
    let mut lib_headers: Vec<Map<String, Value>> = Vec::new();
    let mut warnings: Vec<String> = Vec::new();

    for jp in json_files {
        let Ok(raw) = fs::read_to_string(&jp) else {
            warnings.push(format!("cannot read {}", jp.display()));
            continue;
        };
        let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(&raw) else {
            warnings.push(format!("invalid json {}", jp.display()));
            continue;
        };
        match classify_json(&obj) {
            Some(JsonKind::Pack) => pack_lists.push(obj),
            Some(JsonKind::Item) => {
                if let Some(id) = obj
                    .get("id")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                {
                    if !valid_id(&id) {
                        return Err(MigrationError::InvalidSource(format!(
                            "invalid item id in eaglepack item metadata: {id:?}"
                        )));
                    }
                    metas.insert(id.clone(), obj);
                    if let Some(p) = jp.parent() {
                        if path_is_inside(p, &content_root) {
                            item_dirs.insert(id, p.to_path_buf());
                        }
                    }
                }
            }
            Some(JsonKind::Library) => lib_headers.push(obj),
            None => {}
        }
    }

    for lst in &pack_lists {
        if let Some(imgs) = lst.get("images").and_then(|v| v.as_array()) {
            for im in imgs {
                let Some(obj) = im.as_object() else { continue };
                let Some(id) = obj.get("id").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) else {
                    continue;
                };
                if !valid_id(id) {
                    return Err(MigrationError::InvalidSource(format!(
                        "invalid item id in eaglepack pack.json: {id:?}"
                    )));
                }
                if !item_dirs.contains_key(id) {
                    for cand in [
                        content_root.join(format!("{id}.info")),
                        content_root.join("images").join(format!("{id}.info")),
                        content_root.join(id),
                    ] {
                        if path_is_inside(&cand, &content_root) && cand.is_dir() {
                            item_dirs.insert(id.to_string(), cand);
                            break;
                        }
                    }
                }
                metas.entry(id.to_string()).or_insert_with(|| obj.clone());
            }
        }
    }

    let mut pack_folders: Vec<PackFolderNode> = Vec::new();
    let mut seen_fids: HashSet<String> = HashSet::new();
    for hdr in &lib_headers {
        if let Some(arr) = hdr.get("folders").and_then(|v| v.as_array()) {
            walk_pack_folders(arr, None, &mut seen_fids, &mut pack_folders);
        }
    }
    for lst in &pack_lists {
        if let Some(arr) = lst.get("folders").and_then(|v| v.as_array()) {
            walk_pack_folders(arr, None, &mut seen_fids, &mut pack_folders);
        }
    }

    let pack_name = lib_headers
        .iter()
        .find_map(|h| h.get("name").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()).map(str::to_string))
        .or_else(|| {
            dst_trovelib
                .file_stem()
                .and_then(|s| s.to_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map(str::to_string)
        })
        .unwrap_or_else(|| "EaglePack".to_string());

    let mut staging_guard_opt: Option<StagingGuard> = None;
    let (work_root, mut store) = if existing_trovelib {
        let st = Store::open_managed(dst_trovelib)?;
        (dst_trovelib.to_path_buf(), st)
    } else {
        let staging = staging_path_for(dst_trovelib);
        if staging.exists() {
            return Err(MigrationError::InvalidDestination(format!(
                "staging directory already exists: {}",
                staging.display()
            )));
        }
        let guard = StagingGuard::new(staging.clone());
        let st = Store::create_managed(&staging, &pack_name)?;
        staging_guard_opt = Some(guard);
        (staging, st)
    };

    let library_id = store.library_id().to_string();

    // Build folder mapping: reuse existing folders by (parent_id, name) when merging into existing library
    let existing_meta = store.load_meta_snapshot()?;
    let mut existing_by_parent_name: HashMap<(Option<String>, String), String> = HashMap::new();
    let mut used_fids: HashSet<String> = HashSet::new();
    for f in &existing_meta.folders {
        used_fids.insert(f.id.clone());
        existing_by_parent_name.insert((f.parent_id.clone(), f.name.clone()), f.id.clone());
    }

    let mut folder_id_map: HashMap<String, String> = HashMap::new();
    let mut folders_to_create: Vec<FolderCreate> = Vec::new();
    for pf in &pack_folders {
        let mapped_parent = pf
            .parent_src_id
            .as_ref()
            .and_then(|p| folder_id_map.get(p).cloned());
        if let Some(existing_id) = existing_by_parent_name.get(&(mapped_parent.clone(), pf.name.clone())) {
            folder_id_map.insert(pf.src_id.clone(), existing_id.clone());
            continue;
        }
        let new_fid = generate_non_colliding_id(&pf.src_id, &mut used_fids);
        existing_by_parent_name.insert((mapped_parent.clone(), pf.name.clone()), new_fid.clone());
        folder_id_map.insert(pf.src_id.clone(), new_fid.clone());
        folders_to_create.push(FolderCreate {
            id: new_fid,
            parent_id: mapped_parent,
            name: pf.name.clone(),
            description: pf.description.clone(),
            icon: pf.icon.clone(),
            icon_color: pf.icon_color.clone(),
            source: "virtual".into(),
            fs_rel_dir: None,
            sort_order: pf.sort_order,
            order_by: pf.order_by.clone(),
            sort_increase: pf.sort_increase,
            ai_indexing_allowed: true,
            mcp_visible: true,
            cloud_ai_allowed: false,
            blueprint_json: None,
            extra_json: None,
        });
    }
    let folders_created = folders_to_create.len();
    if !folders_to_create.is_empty() {
        store.create_folders_batch(&folders_to_create, "import eaglepack folders")?;
    }

    // Track existing asset IDs so merging into an existing library never collides
    let mut used_asset_ids: HashSet<String> = HashSet::new();
    if existing_trovelib {
        let proj = store.load_projection()?;
        for a in proj.assets {
            used_asset_ids.insert(a.id);
        }
    }

    // Sort items deterministically by (btime, id)
    let mut ordered_items: Vec<(String, Map<String, Value>)> = metas.into_iter().collect();
    ordered_items.sort_by(|a, b| {
        let ba = val_i64(a.1.get("btime")).unwrap_or(0);
        let bb = val_i64(b.1.get("btime")).unwrap_or(0);
        ba.cmp(&bb).then_with(|| a.0.cmp(&b.0))
    });

    let total_items = ordered_items.len();
    let now = now_ms();
    let mut upserts: Vec<AssetUpsert> = Vec::with_capacity(total_items);
    let mut v3_enrichments: Vec<trove_store::compound_reconcile::V3ProbeEnrichment> = Vec::new();
    let mut missing_files = 0usize;
    let mut total_bytes = 0u64;
    let mut distinct_tags: HashSet<String> = HashSet::new();

    for (src_id, obj) in ordered_items {
        let id = generate_non_colliding_id(&src_id, &mut used_asset_ids);
        let name = obj
            .get("name")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(&id)
            .to_string();
        let raw_ext = obj
            .get("ext")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .trim()
            .to_string();
        let asset_src = item_dirs
            .get(&src_id)
            .and_then(|d| pick_asset_in_dir(d, &name, &raw_ext));
        let eff_ext = if !raw_ext.is_empty() {
            norm_ext(&raw_ext)
        } else {
            asset_src
                .as_ref()
                .and_then(|p| p.extension())
                .and_then(|s| s.to_str())
                .map(norm_ext)
                .unwrap_or_default()
        };

        let rel_path = managed_media_rel_path(&id, &name, &eff_ext);
        let mut width = val_f64(obj.get("width"));
        let mut height = val_f64(obj.get("height"));
        let mut size_bytes = val_i64(obj.get("size")).unwrap_or(0).max(0);
        let mut duration_sec = val_f64(obj.get("duration"));
        let (mut dominant_rgb, mut palettes_json) = clean_palettes(obj.get("palettes"));
        let mut exif_row: Option<AssetExifRow> = None;
        let mut ai_row: Option<AssetAiMetaRow> = None;
        let mut fs_dev: Option<i64> = None;
        let mut fs_ino: Option<i64> = None;
        let mut file_mtime_ns: i64 = 0;
        let mut content_prefix_sha1: Option<Vec<u8>> = None;
        let mut content_sha256: Option<Vec<u8>> = None;
        let is_missing: bool;

        if let Some(ref src_file) = asset_src {
            if !path_is_inside(src_file, &content_root)
                || src_file
                    .symlink_metadata()
                    .map(|m| m.file_type().is_symlink())
                    .unwrap_or(true)
            {
                return Err(MigrationError::InvalidSource(format!(
                    "eaglepack asset source escapes extraction root: {}",
                    src_file.display()
                )));
            }
            let dst_media = work_root.join("media").join(&rel_path);
            if let Some(parent) = dst_media.parent() {
                fs::create_dir_all(parent)?;
            }
            // Single-pass 64 KiB streaming copy + prefix SHA-1 + full SHA-256 (0 extra reads).
            let (copied, pref_sha1, full_sha256) = {
                use sha1::Digest as _;
                use std::io::Write as _;
                let mut reader = File::open(src_file)?;
                let mut writer = File::create(&dst_media)?;
                let mut prefix_hasher = sha1::Sha1::new();
                let mut sha256_hasher = sha2::Sha256::new();
                let mut prefix_rem = trove_store::CAS_PREFIX_BYTES;
                let mut buf = [0u8; 65_536];
                let mut written = 0u64;
                loop {
                    let n = reader.read(&mut buf)?;
                    if n == 0 {
                        break;
                    }
                    writer.write_all(&buf[..n])?;
                    if prefix_rem > 0 {
                        let take = n.min(prefix_rem);
                        prefix_hasher.update(&buf[..take]);
                        prefix_rem -= take;
                    }
                    sha256_hasher.update(&buf[..n]);
                    written = written.saturating_add(n as u64);
                }
                (
                    written,
                    prefix_hasher.finalize().to_vec(),
                    sha256_hasher.finalize().to_vec(),
                )
            };
            total_bytes = total_bytes.saturating_add(copied);
            size_bytes = copied as i64;
            content_prefix_sha1 = Some(pref_sha1);
            content_sha256 = Some(full_sha256);
            let (dev, ino, mt_ns) = trove_store::stat_dev_ino_mtime_ns(&dst_media);
            fs_dev = dev;
            fs_ino = ino;
            file_mtime_ns = mt_ns;
            is_missing = false;

            if width.unwrap_or(0.0) <= 0.0 || height.unwrap_or(0.0) <= 0.0 || palettes_json.is_none() {
                let (dims, pals, vid) = probe_asset_for_import(&dst_media, &eff_ext);
                if width.unwrap_or(0.0) <= 0.0 && dims.0 > 0 {
                    width = Some(dims.0 as f64);
                }
                if height.unwrap_or(0.0) <= 0.0 && dims.1 > 0 {
                    height = Some(dims.1 as f64);
                }
                if duration_sec.is_none() {
                    if let Some(v) = vid {
                        duration_sec = v.duration;
                    }
                }
                if palettes_json.is_none() && !pals.is_empty() {
                    let (dom, pj) = clean_palettes(Some(&Value::Array(pals)));
                    dominant_rgb = dom;
                    palettes_json = pj;
                }
            }
            if width.unwrap_or(0.0) <= 0.0 || height.unwrap_or(0.0) <= 0.0 {
                let (w, h) = image_dims_stdlib(&dst_media);
                if w > 0 && h > 0 {
                    width = Some(w as f64);
                    height = Some(h as f64);
                }
            }
            let probed = probe_file(&dst_media);
            if let Some(ex) = probed.exif {
                exif_row = Some(AssetExifRow {
                    asset_id: id.clone(),
                    camera: ex.camera,
                    lens: ex.lens,
                    iso: ex.iso,
                    aperture: ex.aperture,
                    focal_length: ex.focal_length,
                    shutter_sec: ex.shutter_sec,
                    taken_at_ms: ex.taken_at_ms,
                    orientation: ex.orientation.map(i64::from),
                    color_space: ex.color_space,
                    gps_lat: ex.gps_lat,
                    gps_lon: ex.gps_lon,
                    raw_exif_json: None,
                });
            }
            if let Some(ai) = probed.ai {
                ai_row = Some(AssetAiMetaRow {
                    asset_id: id.clone(),
                    generator: ai.generator,
                    prompt: ai.prompt,
                    negative_prompt: ai.negative_prompt,
                    model_name: ai.model_name,
                    model_hash: ai.model_hash,
                    sampler: ai.sampler,
                    scheduler: ai.scheduler,
                    seed: ai.seed,
                    steps: ai.steps,
                    cfg_scale: ai.cfg_scale,
                    loras_json: if ai.loras.is_empty() {
                        None
                    } else {
                        serde_json::to_string(&ai.loras).ok()
                    },
                    workflow_json: ai.workflow_json,
                    raw_params_text: ai.raw_params_text,
                });
            }
            if matches!(
                eff_ext.as_str(),
                "ttf" | "otf" | "ttc" | "otc" | "woff" | "woff2"
            ) {
                let orig_fname = src_file.file_name().and_then(|s| s.to_str());
                let v3 = trove_core::meta_probe::probe_file_v3_with_name(&dst_media, orig_fname);
                if let Some(mut dm) = v3.domain_meta {
                    dm.asset_id = id.clone();
                    v3_enrichments.push(trove_store::compound_reconcile::V3ProbeEnrichment {
                        asset_id: id.clone(),
                        domain: v3.domain as u8,
                        subtype: v3.subtype as u8,
                        card_grammar: v3.card_grammar as u8,
                        traits: v3.traits,
                        frame_count: v3.base.frame_count.max(1),
                        width: v3.width.map(|w| w as f64),
                        height: v3.height.map(|h| h as f64),
                        duration_sec: v3.duration_sec,
                        raw_preview_offset: v3.base.raw_preview_offset.map(|v| v as i64),
                        raw_preview_len: v3.base.raw_preview_len.map(|v| v as i64),
                        color_profile: v3.base.color_profile.clone(),
                        domain_meta: Some(dm),
                        audio_waveform: None,
                        extracted_text: v3.extracted_text.clone(),
                        text_source_kind: v3.text_source_kind.clone(),
                        text_segments: v3.text_segments.clone(),
                    });
                }
            }
        } else {
            is_missing = !eff_ext.is_empty();
            if is_missing {
                missing_files += 1;
                warnings.push(format!("{src_id} missing original asset file in eaglepack"));
            }
        }

        let btime_ms = val_i64(obj.get("btime")).unwrap_or(now);
        let mtime_ms = val_i64(obj.get("mtime")).unwrap_or(btime_ms);
        let star = val_i64(obj.get("star")).unwrap_or(0).clamp(0, 5);
        let is_deleted = obj
            .get("isDeleted")
            .and_then(|v| v.as_bool())
            .unwrap_or(false);
        let deleted_at_ms = val_i64(obj.get("deletedTime"));
        let url = obj
            .get("url")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let annotation = obj
            .get("annotation")
            .and_then(|v| v.as_str())
            .unwrap_or("")
            .to_string();
        let tags = val_str_list(obj.get("tags"));
        for t in &tags {
            distinct_tags.insert(t.clone());
        }
        let mut mapped_folders: Vec<String> = Vec::new();
        for fid in val_str_list(obj.get("folders")) {
            if let Some(mapped) = folder_id_map.get(&fid) {
                if !mapped_folders.contains(mapped) {
                    mapped_folders.push(mapped.clone());
                }
            }
        }

        let source_stem = asset_src
            .as_ref()
            .and_then(|p| p.file_stem())
            .and_then(|s| s.to_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or(name.as_str())
            .to_string();
        let source_ctx = if mapped_folders.is_empty() {
            "eaglepack:root".to_string()
        } else {
            let mut sorted = mapped_folders.clone();
            sorted.sort();
            sorted.dedup();
            format!("eaglepack:folder:{}", sorted.join(","))
        };
        let extra_json = trove_store::merge_source_context_into_extra_json(
            None,
            Some(&source_ctx),
            Some(&source_stem),
        );

        upserts.push(AssetUpsert {
            asset: AssetRow {
                id,
                root_id: "managed".into(),
                rel_path,
                fs_dev,
                fs_ino,
                content_prefix_sha1,
                content_sha256,
                name,
                mime: trove_store::guess_mime_from_ext(&eff_ext),
                ext: eff_ext,
                width,
                height,
                size_bytes,
                duration_sec,
                btime_ms,
                mtime_ms,
                file_mtime_ns,
                star,
                triage: 0,
                is_deleted,
                deleted_at_ms,
                is_missing,
                url,
                annotation,
                dominant_rgb,
                palettes_json,
                thumb_rel_path: None,
                thumb_max_dim: 0,
                ai_privacy: 0,
                extra_json,
            },
            folder_ids: mapped_folders,
            tags,
            shadow_tags: Vec::new(),
            exif: exif_row,
            ai_meta: ai_row,
            ocr: None,
            person_ids: Vec::new(),
        });
    }

    let imported_items = upserts.len();
    if !upserts.is_empty() {
        store.upsert_assets_batch(&upserts, "import eaglepack")?;
    }
    if !v3_enrichments.is_empty() {
        let _ = store.apply_v3_import_enrichments("managed", &v3_enrichments, &[]);
    }
    store.checkpoint(true)?;
    drop(store);

    if let Some(mut guard) = staging_guard_opt {
        if let Some(parent) = dst_trovelib.parent() {
            fs::create_dir_all(parent)?;
        }
        fs::rename(&work_root, dst_trovelib)?;
        guard.disarm();
    }

    Ok(EaglePackReport {
        ok: true,
        dry_run: false,
        src_path: pack_path.to_string_lossy().into_owned(),
        dst_path: dst_trovelib.to_string_lossy().into_owned(),
        library_id,
        created_new_library: !existing_trovelib,
        total_items,
        imported_items,
        skipped_items: total_items.saturating_sub(imported_items),
        missing_files,
        folders_created,
        tags_imported: distinct_tags.len(),
        total_bytes,
        elapsed_ms: started.elapsed().as_millis() as u64,
        warnings,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};
    use trove_core::Library;

    fn temp_dir(name: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let d = std::env::temp_dir().join(format!(
            "trove_eaglepack_{name}_{}_{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&d).unwrap();
        d
    }

    /// Build a valid ZIP archive in memory (supports stored method 0 and raw-deflate stored-block method 8).
    fn build_zip(entries: &[(&str, &[u8], u16)]) -> Vec<u8> {
        let mut out = Vec::new();
        let mut cd = Vec::new();

        for &(name, data, method) in entries {
            let local_off = out.len() as u32;
            let crc = crc32fast::hash(data);
            let payload: Vec<u8> = if method == 8 {
                // Valid RFC 1951 DEFLATE stored block wrapping `data`
                let mut d = Vec::with_capacity(data.len() + 5);
                let len = data.len() as u16;
                d.push(0x01); // BFINAL=1, BTYPE=00
                d.extend_from_slice(&len.to_le_bytes());
                d.extend_from_slice(&(!len).to_le_bytes());
                d.extend_from_slice(data);
                d
            } else {
                data.to_vec()
            };

            let name_b = name.as_bytes();
            // Local file header
            out.extend_from_slice(&ZIP_LOCAL_SIG.to_le_bytes());
            out.extend_from_slice(&20u16.to_le_bytes()); // ver needed
            out.extend_from_slice(&0x0800u16.to_le_bytes()); // UTF-8 flag
            out.extend_from_slice(&method.to_le_bytes());
            out.extend_from_slice(&0u32.to_le_bytes()); // mod time/date
            out.extend_from_slice(&crc.to_le_bytes());
            out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            out.extend_from_slice(&(data.len() as u32).to_le_bytes());
            out.extend_from_slice(&(name_b.len() as u16).to_le_bytes());
            out.extend_from_slice(&0u16.to_le_bytes()); // extra len
            out.extend_from_slice(name_b);
            out.extend_from_slice(&payload);

            // Central directory header
            cd.extend_from_slice(&ZIP_CD_SIG.to_le_bytes());
            cd.extend_from_slice(&0x031Eu16.to_le_bytes()); // Unix
            cd.extend_from_slice(&20u16.to_le_bytes());
            cd.extend_from_slice(&0x0800u16.to_le_bytes());
            cd.extend_from_slice(&method.to_le_bytes());
            cd.extend_from_slice(&0u32.to_le_bytes());
            cd.extend_from_slice(&crc.to_le_bytes());
            cd.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(data.len() as u32).to_le_bytes());
            cd.extend_from_slice(&(name_b.len() as u16).to_le_bytes());
            cd.extend_from_slice(&0u16.to_le_bytes()); // extra
            cd.extend_from_slice(&0u16.to_le_bytes()); // comment
            cd.extend_from_slice(&0u16.to_le_bytes()); // disk
            cd.extend_from_slice(&0u16.to_le_bytes()); // int attr
            cd.extend_from_slice(&((0o100_644u32) << 16).to_le_bytes()); // ext attr regular file
            cd.extend_from_slice(&local_off.to_le_bytes());
            cd.extend_from_slice(name_b);
        }

        let cd_off = out.len() as u32;
        let cd_sz = cd.len() as u32;
        out.extend_from_slice(&cd);

        // EOCD
        out.extend_from_slice(&ZIP_EOCD_SIG.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
        out.extend_from_slice(&cd_sz.to_le_bytes());
        out.extend_from_slice(&cd_off.to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out
    }

    #[test]
    fn eaglepack_safe_import_into_new_and_existing_trovelib() {
        let base = temp_dir("safe_import");
        let pack_path = base.join("DesignKit.eaglepack");
        let dst_lib = base.join("DesignKit.trovelib");

        let header = br#"{"name":"DesignKit","folders":[{"id":"F1","name":"UI","children":[{"id":"F2","name":"Icons","children":[]}]}]}"#;
        let pack_json = br#"{"images":[{"id":"PKITEM001","name":"logo","ext":"svg","star":4,"tags":["brand","vector"],"folders":["F2"],"btime":1700000001000,"annotation":"primary mark"}]}"#;
        let svg_bytes = br##"<svg viewBox="0 0 128 128"><rect fill="#ff3366" width="128" height="128"/></svg>"##;

        // Mix DEFLATE (method 8) for JSON and STORED (method 0) for media + benign __MACOSX junk
        let zip_bytes = build_zip(&[
            ("metadata.json", header, 8),
            ("pack.json", pack_json, 8),
            ("PKITEM001.info/logo.svg", svg_bytes, 0),
            ("__MACOSX/._pack.json", b"junk", 0),
        ]);
        fs::write(&pack_path, &zip_bytes).unwrap();

        // 1. Dry-run inspect
        let dry = inspect_eaglepack(&pack_path).unwrap();
        assert_eq!(dry.total_items, 1);
        assert_eq!(dry.folders_created, 2);
        assert_eq!(dry.tags_imported, 2);
        assert!(!dst_lib.exists());

        // 2. Import into brand-new .trovelib
        let rep = import_eaglepack_to_trovelib(&pack_path, &dst_lib, MigrationOptions::default())
            .unwrap();
        assert!(rep.ok);
        assert!(rep.created_new_library);
        assert_eq!(rep.imported_items, 1);
        assert_eq!(rep.folders_created, 2);
        assert_eq!(rep.missing_files, 0);

        let lib = Library::open(&dst_lib, None).unwrap();
        assert_eq!(lib.records.len(), 1);
        assert_eq!(lib.flat_folders.len(), 2);
        let rec = &lib.records[0];
        assert_eq!(rec.name, "logo");
        assert_eq!(rec.star, Some(4));
        assert_eq!(rec.annotation, "primary mark");
        assert!(rec.tags.contains(&"brand".to_string()));
        assert_eq!(rec.width, Some(128.0));
        assert!(rec.original.as_ref().unwrap().is_file());
        drop(lib);

        // 3. Re-import into existing .trovelib merges cleanly without overwriting IDs or duplicating folders
        let rep2 = import_eaglepack_to_trovelib(&pack_path, &dst_lib, MigrationOptions::default())
            .unwrap();
        assert!(!rep2.created_new_library);
        assert_eq!(rep2.imported_items, 1);
        assert_eq!(rep2.folders_created, 0);
        let lib2 = Library::open(&dst_lib, None).unwrap();
        assert_eq!(lib2.records.len(), 2);
        assert_eq!(lib2.flat_folders.len(), 2);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn eaglepack_rejects_zip_slip_traversal_entries_fail_closed() {
        let base = temp_dir("zip_slip");
        let escaped_target = base.join("pwned.txt");
        let dst_lib = base.join("Victim.trovelib");

        for (case_name, malicious_member) in [
            ("dotdot", "../pwned.txt"),
            ("nested_dotdot", "a/b/../../../pwned.txt"),
            ("backslash_dotdot", r"..\pwned.txt"),
            ("abs_unix", "/tmp/pwned.txt"),
            ("win_drive", "C:/Windows/pwned.txt"),
            ("nul_byte", "item.info/file\0.png"),
        ] {
            let pack = base.join(format!("evil_{case_name}.eaglepack"));
            let zip_bytes = build_zip(&[
                ("pack.json", br#"{"images":[]}"#, 0),
                (malicious_member, b"MALICIOUS", 0),
            ]);
            fs::write(&pack, &zip_bytes).unwrap();

            let err = import_eaglepack_to_trovelib(&pack, &dst_lib, MigrationOptions::default())
                .expect_err(&format!("case {case_name} ({malicious_member}) MUST be rejected"));
            let msg = err.to_string();
            assert!(
                msg.contains("zip-slip"),
                "expected zip-slip error for {case_name}, got: {msg}"
            );
            assert!(!escaped_target.exists(), "escaped file must never be created");
            assert!(!dst_lib.exists(), "destination .trovelib must not be created on rejected pack");
        }

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn eaglepack_allows_macos_colon_filenames_and_rejects_darwin_host_os_19_symlinks() {
        let base = temp_dir("colon_and_darwin_symlink");
        let pack_colon = base.join("MacColon.eaglepack");
        let dst_lib = base.join("MacColon.trovelib");

        let pack_json = br#"{"images":[{"id":"COL001","name":"Shot 16:9 12:30","ext":"svg","tags":["macos"]}]}"#;
        let svg_bytes = br##"<svg viewBox="0 0 64 64"><rect fill="#112233" width="64" height="64"/></svg>"##;
        let zip_ok = build_zip(&[
            ("pack.json", pack_json, 0),
            ("COL001.info/Shot 16:9 12:30.svg", svg_bytes, 0),
        ]);
        fs::write(&pack_colon, &zip_ok).unwrap();

        let rep = import_eaglepack_to_trovelib(&pack_colon, &dst_lib, MigrationOptions::default())
            .expect("valid macOS filename containing ':' must import cleanly");
        assert!(rep.ok);
        assert_eq!(rep.imported_items, 1);
        assert_eq!(rep.missing_files, 0);

        // Also validate top-level non-drive colon filename like "1:1_ratio.png"
        assert_eq!(
            validate_zip_member_path("1:1_ratio.png"),
            SafePathDecision::Valid(vec!["1:1_ratio.png".to_string()])
        );

        // Verify macOS Darwin host_os == 19 symlink entry is rejected fail-closed!
        let mut zip_sym = build_zip(&[
            ("pack.json", br#"{"images":[]}"#, 0),
            ("evil_link", b"/etc/passwd", 0),
        ]);
        // Patch the second central directory entry ("evil_link") to host_os = 19 (Darwin) and S_IFLNK (0o120777)
        let cd_sig_bytes = ZIP_CD_SIG.to_le_bytes();
        let cd_positions: Vec<usize> = zip_sym
            .windows(4)
            .enumerate()
            .filter_map(|(i, w)| if w == cd_sig_bytes { Some(i) } else { None })
            .collect();
        assert_eq!(cd_positions.len(), 2);
        let second_cd = cd_positions[1];
        let darwin_ver: u16 = (19 << 8) | 30;
        zip_sym[second_cd + 4..second_cd + 6].copy_from_slice(&darwin_ver.to_le_bytes());
        let sym_ext_attr: u32 = (0o120_777u32) << 16;
        zip_sym[second_cd + 38..second_cd + 42].copy_from_slice(&sym_ext_attr.to_le_bytes());

        let pack_sym = base.join("DarwinSymlink.eaglepack");
        let dst_sym = base.join("VictimSym.trovelib");
        fs::write(&pack_sym, &zip_sym).unwrap();
        let err = import_eaglepack_to_trovelib(&pack_sym, &dst_sym, MigrationOptions::default())
            .expect_err("macOS Darwin (host_os=19) symlink entry MUST be rejected");
        assert!(
            err.to_string().contains("symlink"),
            "expected symlink error, got: {err}"
        );
        assert!(!dst_sym.exists());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn raw_deflate_fixed_and_dynamic_huffman_vectors() {
        // BTYPE=1 (Fixed Huffman): "hello world hello world!"
        let fixed_raw: &[u8] = &[
            203, 72, 205, 201, 201, 87, 40, 207, 47, 202, 73, 81, 200, 64, 176, 21, 1,
        ];
        assert_eq!((fixed_raw[0] >> 1) & 3, 1);
        let out_fixed = inflate_raw_deflate(fixed_raw, 1024).unwrap();
        assert_eq!(out_fixed, b"hello world hello world!");

        // BTYPE=2 (Dynamic Huffman): 978-byte EaglePack JSON payload
        let dyn_raw: &[u8] = &[
            149, 211, 59, 11, 195, 32, 20, 5, 224, 191, 82, 238, 156, 65, 141, 121, 206, 165, 16,
            58, 119, 42, 161, 72, 99, 67, 32, 143, 18, 45, 20, 66, 254, 123, 205, 212, 112, 226,
            226, 166, 114, 253, 150, 115, 238, 66, 175, 169, 111, 244, 108, 168, 188, 47, 212, 53,
            84, 210, 133, 83, 68, 163, 26, 180, 59, 223, 170, 211, 181, 179, 180, 214, 17, 117,
            131, 106, 245, 110, 172, 58, 51, 198, 254, 147, 202, 24, 109, 31, 219, 131, 254, 90,
            119, 127, 143, 173, 59, 27, 171, 102, 42, 89, 68, 86, 181, 219, 95, 250, 116, 238, 245,
            57, 245, 211, 236, 102, 235, 53, 218, 97, 28, 49, 238, 197, 184, 23, 227, 128, 9, 196,
            132, 23, 19, 94, 76, 0, 22, 35, 22, 123, 177, 216, 139, 197, 128, 73, 196, 164, 23,
            147, 94, 76, 2, 150, 32, 150, 4, 4, 144, 0, 150, 34, 150, 6, 4, 144, 2, 150, 33, 150,
            5, 4, 128, 213, 200, 17, 203, 3, 2, 192, 106, 20, 136, 21, 1, 1, 64, 53, 248, 97, 3,
            120, 200, 10, 64, 55, 248, 113, 5, 66, 118, 96, 43, 71, 189, 254, 0,
        ];
        assert_eq!((dyn_raw[0] >> 1) & 3, 2);
        let out_dyn = inflate_raw_deflate(dyn_raw, 4096).unwrap();
        let mut expected = String::from(r#"{"folders":[{"id":"F1","name":"UI Kit"}],"images":["#);
        for i in 0..12usize {
            if i > 0 {
                expected.push(',');
            }
            expected.push_str(&format!(
                r#"{{"id":"ID{i:03}","name":"asset_{i}","ext":"png","star":{},"tags":["ui","color_{}"]}}"#,
                i % 5,
                i % 7
            ));
        }
        expected.push_str("]}");
        assert_eq!(out_dyn, expected.as_bytes());
    }

    #[test]
    fn eaglepack_rejects_pack_json_id_path_traversal() {
        let base = temp_dir("pack_json_id_traversal");
        let secret_dir = base.join("host_secret_dir");
        fs::create_dir_all(&secret_dir).unwrap();
        fs::write(secret_dir.join("secret.txt"), b"TOP_SECRET_DATA").unwrap();
        let dst_lib = base.join("VictimPack.trovelib");

        let abs_dir = secret_dir.to_string_lossy().into_owned();
        let cases: Vec<(&str, String)> = vec![
            ("abs_path", abs_dir),
            ("dotdot_slash", "../../host_secret_dir".to_string()),
            ("backslash", r"..\host_secret_dir".to_string()),
            ("nul_byte", "ID001\0evil".to_string()),
            ("nested_slash", "sub/ID001".to_string()),
        ];

        for (case_name, bad_id) in cases {
            let pack = base.join(format!("bad_id_{case_name}.eaglepack"));
            let pack_json = serde_json::json!({
                "images": [{
                    "id": bad_id,
                    "name": "secret",
                    "ext": "txt"
                }]
            })
            .to_string();
            let zip_bytes = build_zip(&[("pack.json", pack_json.as_bytes(), 0)]);
            fs::write(&pack, &zip_bytes).unwrap();

            let err = import_eaglepack_to_trovelib(&pack, &dst_lib, MigrationOptions::default())
                .expect_err(&format!("case {case_name} MUST reject untrusted pack.json id"));
            assert!(
                err.to_string().contains("invalid item id"),
                "unexpected error for {case_name}: {err}"
            );
            assert!(
                !dst_lib.exists(),
                "destination library must not be created on rejected {case_name}"
            );

            let dry_err = inspect_eaglepack(&pack)
                .expect_err(&format!("dry_run case {case_name} MUST reject untrusted pack.json id"));
            assert!(
                dry_err.to_string().contains("invalid item id"),
                "unexpected dry_run error for {case_name}: {dry_err}"
            );
        }

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave2_eaglepack_import_populates_cas_hashes_and_source_context() {
        let base = temp_dir("w2_cas_ctx");
        let pack = base.join("cas_pack.eaglepack");
        let dst_lib = base.join("CasPack.trovelib");
        let img_bytes = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc```\x00\x00\x00\x05\x00\x01\x0d\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82";
        let pack_json = serde_json::json!({
            "images": [{
                "id": "EP01",
                "name": "brick_albedo",
                "ext": "png",
                "width": 1,
                "height": 1,
                "size": img_bytes.len()
            }]
        })
        .to_string();
        let zip_bytes = build_zip(&[
            ("pack.json", pack_json.as_bytes(), 0),
            ("images/EP01.info/brick_albedo.png", img_bytes, 0),
        ]);
        fs::write(&pack, &zip_bytes).unwrap();

        let rep = import_eaglepack_to_trovelib(&pack, &dst_lib, MigrationOptions::default()).unwrap();
        assert_eq!(rep.imported_items, 1);

        let st = Store::open_managed(&dst_lib).unwrap();
        let hashes = st.load_asset_cas_hashes(0).unwrap();
        let cas = hashes.get("EP01").expect("eaglepack import must write CAS hashes");
        assert_eq!(
            cas.sha256.as_deref(),
            Some(trove_store::sha256_bytes(img_bytes).as_slice())
        );
        assert!(cas.prefix_sha1.as_ref().is_some_and(|p| p.len() == 20));
        let extra: Option<String> = st
            .conn()
            .query_row("SELECT extra_json FROM assets WHERE id = 'EP01'", [], |r| r.get(0))
            .unwrap();
        let (ctx, stem) = trove_store::parse_source_context_from_extra(extra.as_deref());
        assert!(ctx.is_some(), "eaglepack import must persist sourceContext: {extra:?}");
        assert_eq!(stem.as_deref(), Some("brick_albedo"));

        let _ = fs::remove_dir_all(&base);
    }
}
