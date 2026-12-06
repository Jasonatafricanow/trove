//! Core in-memory `.library` reader, `.rcache` accelerator, inverted indexes,
//! and O(1) incremental reload — aligned with `src/eagle_library.py`.

use rayon::prelude::*;
use serde::Serialize;
use serde_json::{json, Map, Value};
use std::borrow::Cow;
use std::collections::{HashMap, HashSet, VecDeque};
use std::fs::{self, File};
use std::io::BufReader;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
pub use trove_store::read::{
    AssetAiEnrichmentRow, AssetQualityRow, C2paSummary, RevLinkSummary,
};
use trove_store::read::{
    extract_c2pa_summary_from_meta_json, propagate_folder_privacy, AssetAiMetaRow,
    AssetDeltaProjection, AssetExifRow, AssetV2ExtRow, FolderPrivacyFlags, FolderRow,
    ParallelChunkReader, SavedFilterRow, SmartFolderRow, StoreMetaSnapshot, TagGroupRow, TagRow,
    WatchStat,
};
pub use trove_store::{is_cloud_synced_path, scan_sync_conflict_files, XmpMode};
use trove_store::{
    probe_library, reconcile_prepare_lockfree, HistoryState, InPlaceFileProbe, InPlaceOpenOptions,
    LibraryKind, ReconcileBatchPlan, ReconcileReport, Store,
};

#[inline]
fn posting_insert(v: &mut Vec<u32>, pos_u32: u32) {
    if v.last().copied().is_none_or(|last| last < pos_u32) {
        v.push(pos_u32);
    } else if let Err(ins) = v.binary_search(&pos_u32) {
        v.insert(ins, pos_u32);
    }
}

#[inline]
fn posting_remove(v: &mut Vec<u32>, pos_u32: u32) {
    if let Ok(i) = v.binary_search(&pos_u32) {
        v.remove(i);
    }
}

const REV_DELTA_LOG_CAP: usize = 64;

use crate::asset::{image_dims_stdlib, probe_asset_for_import};
use crate::cache::{
    build_sig, stat_mtime_ns, try_load_cache, write_cache_atomic, CacheSig, IndexCachePayload,
    INDEX_CACHE_VERSION,
};
use crate::meta_probe::probe_file_v3;
use crate::platform::state_dir_default;
use crate::query::{cmp_items, query_ex, QueryParams, SortField};
pub use crate::record::{
    load_item_raw, load_item_record, resolve_child, valid_id, AiMetaSummary, DomainMetaSummary,
    ExifSummary, InternedStr, ItemRecord, ThinStr, PRIVACY_NO_AI_INDEX, PRIVACY_NO_CLOUD_AI,
    PRIVACY_NO_MCP,
};

#[inline]
fn to_lower_cow(s: &str) -> Cow<'_, str> {
    if s.is_ascii() && s.bytes().all(|b| !b.is_ascii_uppercase()) {
        Cow::Borrowed(s)
    } else {
        Cow::Owned(s.to_lowercase())
    }
}

/// Storage engine backing an opened `Library`.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)]
pub enum LibraryMode {
    #[default]
    EagleLegacy,
    ManagedV1,
    InPlace,
}

impl LibraryMode {
    pub fn wire_kind(self) -> &'static str {
        match self {
            Self::EagleLegacy => "eagle_legacy",
            Self::ManagedV1 => "trove_managed",
            Self::InPlace => "in_place",
        }
    }
}

/// Detect whether `path` is a valid `.trovelib` (`ManagedV1`) or Eagle `.library` (`EagleLegacy`).
pub fn detect_library_mode(path: &Path) -> Option<LibraryMode> {
    if !path.is_dir() {
        return None;
    }
    if path.join("manifest.json").is_file() && path.join("catalog.sqlite").is_file() {
        return Some(LibraryMode::ManagedV1);
    }
    if path.join("metadata.json").is_file() && path.join("images").is_dir() {
        return Some(LibraryMode::EagleLegacy);
    }
    None
}

/// Returns `true` if `path` is a recognized `.trovelib` or Eagle `.library` directory.
pub fn is_valid_library_dir(path: &Path) -> bool {
    detect_library_mode(path).is_some()
}

/// Unbounded incremental delta batch applied in O(K) with at most one `rebuild_folder_caches`.
#[derive(Debug, Default)]
pub struct LibraryDeltaBatch {
    pub upserted: Vec<ItemRecord>,
    pub deleted_ids: Vec<String>,
    pub meta_changed: bool,
    pub history: Option<HistoryState>,
}

#[derive(Debug, Clone, Serialize)]
pub struct FlatFolder {
    pub id: String,
    pub name: String,
    pub depth: usize,
    pub count: usize,
    pub own: usize,
    pub source: String,
    #[serde(rename = "fsRelDir", skip_serializing_if = "Option::is_none")]
    pub fs_rel_dir: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct SummaryStats {
    pub path: String,
    pub name: String,
    pub items: usize,
    pub deleted: usize,
    #[serde(rename = "noThumbFile")]
    pub no_thumb_file: usize,
    #[serde(rename = "noThumbFlagged")]
    pub no_thumb_flagged: usize,
    #[serde(rename = "noThumbUnmarked")]
    pub no_thumb_unmarked: usize,
    #[serde(rename = "hashkeyLeak")]
    pub hashkey_leak: usize,
    #[serde(rename = "withOriginal")]
    pub with_original: usize,
    #[serde(rename = "distinctTags")]
    pub distinct_tags: usize,
    pub folders: usize,
    pub corrupt: Vec<String>,
}

pub struct Library {
    pub path: PathBuf,
    pub mode: LibraryMode,
    /// Immutable library identifier (`trv_<uuidv7>` for `.trovelib` / In-Place; `None` for Eagle).
    pub library_id: Option<String>,
    /// State directory used to locate out-of-library In-Place catalog & locks (`STATE_DIR`).
    pub state_dir: Option<PathBuf>,
    /// Actual `catalog.sqlite` path for `ManagedV1` / `InPlace` libraries.
    pub catalog_path: Option<PathBuf>,
    /// Mapping `root_id -> abs_path` for `InPlace` libraries.
    pub in_place_roots: HashMap<String, PathBuf>,
    /// `true` when an `InPlace` library's root volume is offline/unmounted (read-only preview).
    pub is_offline_readonly: bool,
    /// `true` when SQLite Sync-Safe Mode (`journal_mode = DELETE`) is active for cloud sync.
    pub sync_safe_mode: bool,
    /// `true` when cloud-sync conflict files (`*sync-conflict*` / `*conflicted copy*` / `*.sqlite-conflict*`)
    /// were detected — forces strict read-only protection (`is_writable_state() == false`).
    pub has_sync_conflict: bool,
    /// Detected cloud-sync conflict filenames (sorted).
    pub conflict_files: Vec<String>,
    /// Heuristic indicator that `path` sits inside a cloud-synced folder (iCloud / Syncthing / Dropbox / OneDrive).
    pub is_cloud_synced_path: bool,
    /// Active XMP sidecar sync mode (`Off` / `Read` / `ReadWrite`).
    pub xmp_mode: XmpMode,
    /// Open SQLite `Store` handle for `ManagedV1` / `InPlace` libraries (`Mutex` keeps `Library: Sync`).
    pub store: Option<Mutex<Store>>,
    pub history_state: HistoryState,
    pub folder_privacy: HashMap<String, FolderPrivacyFlags>,
    pub saved_filters: Vec<Value>,

    pub index_cache_dir: Option<PathBuf>,
    pub cache_hit: bool,
    pub cache_sig: Option<CacheSig>,
    pub cache_corrupt: Vec<String>,
    pub cache_written: bool,
    pub rev: u64,

    pub name: String,
    pub app_version: Option<String>,
    pub modification_time: Option<Value>,
    pub folders: Vec<Value>,
    pub smart_folders: Vec<Value>,
    pub tag_groups: Vec<Value>,
    pub tag_history: Vec<String>,
    pub compat_notes: Vec<String>,
    pub corrupt: Vec<String>,

    pub records: Vec<ItemRecord>,
    /// Retained empty (`0` bytes) for struct compatibility; queries iterate `0..records.len()` directly.
    pub all_indices: Vec<usize>,
    pub id_to_idx: HashMap<String, usize>,

    /// Compact sorted `u32` posting list per folder ID (4 B/item vs ~24 B/item in `HashSet<usize>`).
    pub folder_items: HashMap<String, Vec<u32>>,
    pub tag_counts: HashMap<String, usize>,
    pub tag_names: HashMap<String, String>,
    /// Compact sorted `u32` posting list per lowercase tag name.
    pub tag_items: HashMap<String, Vec<u32>>,
    /// Tag ontology: `alias_lower -> canonical_lower`.
    pub tag_synonyms: HashMap<String, String>,
    /// Tag ontology: `parent_lower -> [child_lower]`.
    pub tag_parents: HashMap<String, Vec<String>>,
    pub exts: HashMap<String, usize>,
    /// Compact sorted `u32` posting list per lowercase extension (4 B/item vs 16 B/item in `HashSet<usize>`).
    pub ext_items: HashMap<String, Vec<u32>>,
    /// Compact sorted `u32` posting list per `AssetDomain` (`0..=8`; +2 MB at 500k items).
    pub domain_items: [Vec<u32>; 9],
    /// Alive item counts per `AssetRepresentation` (`0=Atomic, 1=Compound, 2=Virtual, 3=Reference`).
    pub repr_counts: [usize; 4],
    pub deleted_set_idx: HashSet<usize>,
    pub untagged_set: HashSet<usize>,
    pub unfiled_set: HashSet<usize>,
    pub missing_ids: HashSet<String>,
    pub alive_count: usize,
    pub alive_bytes: u64,
    pub missing_alive_count: usize,
    pub star_counts: [usize; 6],
    pub no_thumb_file: usize,
    pub no_thumb_flagged: usize,
    pub no_thumb_unmarked: usize,
    pub hashkey_leak: usize,
    pub with_original: usize,

    pub folder_nodes: HashMap<String, Value>,
    pub folder_names: HashMap<String, String>,
    pub folder_name_to_id: HashMap<String, String>,
    pub flat_folders: Vec<FlatFolder>,

    // Parallel vectors indexed by item `order_pos`
    pub color_keys: Vec<u32>,
    /// Single-copy OCR text map (`item_id -> recognized text`); zero duplicate lowercased Vec!
    pub ocr_by_id: HashMap<String, String>,
    /// `true` only when `set_ocr_map()` injected in-memory OCR not yet guaranteed in SQLite `fts_assets`.
    pub ocr_overlay_dirty: bool,
    /// In-memory short virtual asset body text (`<= 8 KiB`) for `<3`-char CJK instant search.
    pub payload_text_by_id: HashMap<String, String>,
    /// In-memory concatenated video shot bookmark labels/notes (`asset_id -> searchable text`).
    pub video_bookmark_text_by_id: HashMap<String, String>,
    /// Sparse per-asset watch footprint (`asset_id -> WatchStat`); 0 heap bytes for unwatched items.
    pub watch_stats_by_id: HashMap<String, WatchStat>,
    /// Sparse per-asset Vision quality metrics (`asset_quality`); 0 heap bytes when empty.
    pub quality_by_id: HashMap<String, AssetQualityRow>,
    /// Sparse per-asset VLM enrichment metadata (`asset_ai_enrichment`); 0 heap bytes when empty.
    pub ai_enrichment_by_id: HashMap<String, AssetAiEnrichmentRow>,
    /// Sparse per-asset shadow tags (`asset_tags` with `is_shadow = 1`); 0 heap bytes when empty.
    pub shadow_tags_by_id: HashMap<String, Vec<String>>,
    /// Sparse per-asset revision/link counts & 7-bit link_kind mask; 0 heap bytes when empty.
    pub rev_links_by_id: HashMap<String, RevLinkSummary>,
    /// Sparse per-asset C2PA provenance summary (`meta_json["c2pa"]` / `HAS_C2PA`); 0 heap bytes when empty.
    pub c2pa_by_id: HashMap<String, C2paSummary>,
    /// Private vault root folder IDs persisted in `workflow_kv` (`section = 'vault_folders'`).
    pub vault_folder_ids: HashSet<String>,
    /// Expanded vault folder IDs (roots + all descendants), recomputed in `rebuild_folder_caches`.
    pub effective_vault_folder_ids: HashSet<String>,
    /// Sparse per-asset searchable NFO sidecar text (title/originalTitle/studio/director/actors/genres/series).
    pub nfo_text_by_id: HashMap<String, String>,
    /// `true` only when `asset_text_content` has rows (0.000 ms overhead on pure photo libraries).
    pub has_cold_text_content: bool,

    /// Bounded ring buffer of `(rev, changed_(item_uid, item_idx), full_reset)` for O(Δ) `trove_lib_delta_since_rev`.
    rev_delta_log: VecDeque<(u64, Vec<(u64, u32)>, bool)>,

    default_order_cache: OnceLock<Vec<usize>>,
}

fn folder_rows_to_tree(rows: &[FolderRow]) -> Vec<Value> {
    let valid_ids: HashSet<&str> = rows.iter().map(|r| r.id.as_str()).collect();
    let mut children_map: HashMap<Option<&str>, Vec<&FolderRow>> = HashMap::new();
    for r in rows {
        let pid = r
            .parent_id
            .as_deref()
            .filter(|p| !p.is_empty() && valid_ids.contains(p) && *p != r.id.as_str());
        children_map.entry(pid).or_default().push(r);
    }
    for list in children_map.values_mut() {
        list.sort_by(|a, b| {
            a.sort_order
                .cmp(&b.sort_order)
                .then_with(|| a.name.cmp(&b.name))
                .then_with(|| a.id.cmp(&b.id))
        });
    }

    fn build_node(
        row: &FolderRow,
        children_map: &HashMap<Option<&str>, Vec<&FolderRow>>,
        visiting: &mut HashSet<String>,
    ) -> Value {
        let mut kids = Vec::new();
        if visiting.insert(row.id.clone()) {
            if let Some(ch) = children_map.get(&Some(row.id.as_str())) {
                kids.reserve(ch.len());
                for c in ch {
                    if !visiting.contains(&c.id) {
                        kids.push(build_node(c, children_map, visiting));
                    }
                }
            }
            visiting.remove(&row.id);
        }
        let mut obj = Map::new();
        obj.insert("id".into(), json!(row.id));
        obj.insert("name".into(), json!(row.name));
        obj.insert("description".into(), json!(row.description));
        if !row.icon.is_empty() {
            obj.insert("icon".into(), json!(row.icon));
        }
        if !row.icon_color.is_empty() {
            obj.insert("iconColor".into(), json!(row.icon_color));
        }
        obj.insert("source".into(), json!(row.source));
        if let Some(ref rel) = row.fs_rel_dir {
            obj.insert("fsRelDir".into(), json!(rel));
        }
        obj.insert("orderBy".into(), json!(row.order_by));
        obj.insert("sortIncrease".into(), json!(row.sort_increase));
        obj.insert("modificationTime".into(), json!(row.updated_at_ms));
        obj.insert("aiIndexingAllowed".into(), json!(row.ai_indexing_allowed));
        obj.insert("mcpVisible".into(), json!(row.mcp_visible));
        obj.insert("cloudAiAllowed".into(), json!(row.cloud_ai_allowed));
        obj.insert("children".into(), Value::Array(kids));
        Value::Object(obj)
    }

    let mut out = Vec::new();
    let mut visiting = HashSet::new();
    if let Some(roots) = children_map.get(&None) {
        out.reserve(roots.len());
        for r in roots {
            out.push(build_node(r, &children_map, &mut visiting));
        }
    }
    out
}

fn smart_folder_rows_to_values(rows: &[SmartFolderRow]) -> Vec<Value> {
    rows.iter()
        .map(|sf| {
            let conds: Value =
                serde_json::from_str(&sf.conditions_json).unwrap_or_else(|_| json!([]));
            json!({
                "id": sf.id,
                "name": sf.name,
                "icon": sf.icon,
                "iconColor": sf.icon_color,
                "description": sf.description,
                "conditions": conds,
                "modificationTime": sf.updated_at_ms,
                "children": [],
            })
        })
        .collect()
}

fn tag_group_rows_to_values(rows: &[TagGroupRow], tags: &[TagRow]) -> Vec<Value> {
    let lower_to_name: HashMap<&str, &str> = tags
        .iter()
        .map(|t| (t.name_lower.as_str(), t.name.as_str()))
        .collect();
    rows.iter()
        .map(|g| {
            let tag_names: Vec<Value> = g
                .members_lower
                .iter()
                .map(|low| {
                    let display = lower_to_name.get(low.as_str()).copied().unwrap_or(low.as_str());
                    Value::String(display.to_string())
                })
                .collect();
            let mut obj = Map::new();
            obj.insert("id".into(), json!(g.id));
            obj.insert("name".into(), json!(g.name));
            obj.insert("tags".into(), Value::Array(tag_names));
            if let Some(ref c) = g.color {
                if !c.is_empty() {
                    obj.insert("color".into(), json!(c));
                }
            }
            if let Some(ref d) = g.description {
                if !d.is_empty() {
                    obj.insert("description".into(), json!(d));
                }
            }
            Value::Object(obj)
        })
        .collect()
}

fn saved_filter_rows_to_values(rows: &[SavedFilterRow]) -> Vec<Value> {
    rows.iter()
        .map(|f| {
            let rule: Value = serde_json::from_str(&f.rule_json).unwrap_or_else(|_| json!({}));
            json!({
                "id": f.id,
                "name": f.name,
                "rule": rule,
                "legacy": false,
            })
        })
        .collect()
}

impl Library {
    fn empty_shell(abs: PathBuf, mode: LibraryMode, index_cache_dir: Option<&Path>) -> Self {
        let fallback_name = abs
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("library")
            .to_string();
        Self {
            path: abs,
            mode,
            library_id: None,
            state_dir: None,
            catalog_path: None,
            in_place_roots: HashMap::new(),
            is_offline_readonly: false,
            sync_safe_mode: false,
            has_sync_conflict: false,
            conflict_files: Vec::new(),
            is_cloud_synced_path: false,
            xmp_mode: XmpMode::Off,
            store: None,
            history_state: HistoryState::default(),
            folder_privacy: HashMap::new(),
            saved_filters: Vec::new(),
            index_cache_dir: index_cache_dir.map(Path::to_path_buf),
            cache_hit: false,
            cache_sig: None,
            cache_corrupt: Vec::new(),
            cache_written: false,
            rev: 0,
            name: fallback_name,
            app_version: None,
            modification_time: None,
            folders: Vec::new(),
            smart_folders: Vec::new(),
            tag_groups: Vec::new(),
            tag_history: Vec::new(),
            compat_notes: Vec::new(),
            corrupt: Vec::new(),
            records: Vec::new(),
            all_indices: Vec::new(),
            id_to_idx: HashMap::new(),
            folder_items: HashMap::new(),
            tag_counts: HashMap::new(),
            tag_names: HashMap::new(),
            tag_items: HashMap::new(),
            tag_synonyms: HashMap::new(),
            tag_parents: HashMap::new(),
            exts: HashMap::new(),
            ext_items: HashMap::new(),
            domain_items: Default::default(),
            repr_counts: [0; 4],
            deleted_set_idx: HashSet::new(),
            untagged_set: HashSet::new(),
            unfiled_set: HashSet::new(),
            missing_ids: HashSet::new(),
            alive_count: 0,
            alive_bytes: 0,
            missing_alive_count: 0,
            star_counts: [0; 6],
            no_thumb_file: 0,
            no_thumb_flagged: 0,
            no_thumb_unmarked: 0,
            hashkey_leak: 0,
            with_original: 0,
            folder_nodes: HashMap::new(),
            folder_names: HashMap::new(),
            folder_name_to_id: HashMap::new(),
            flat_folders: Vec::new(),
            color_keys: Vec::new(),
            ocr_by_id: HashMap::new(),
            ocr_overlay_dirty: false,
            payload_text_by_id: HashMap::new(),
            video_bookmark_text_by_id: HashMap::new(),
            watch_stats_by_id: HashMap::new(),
            quality_by_id: HashMap::new(),
            ai_enrichment_by_id: HashMap::new(),
            shadow_tags_by_id: HashMap::new(),
            rev_links_by_id: HashMap::new(),
            c2pa_by_id: HashMap::new(),
            vault_folder_ids: HashSet::new(),
            effective_vault_folder_ids: HashSet::new(),
            nfo_text_by_id: HashMap::new(),
            has_cold_text_content: false,
            rev_delta_log: VecDeque::with_capacity(REV_DELTA_LOG_CAP),
            default_order_cache: OnceLock::new(),
        }
    }

    /// Read-only sparse RAM lookup for `#78 card_meta_slab` bit 7 (`quality`) — zero SQLite query.
    #[inline]
    pub fn quality_meta_for(&self, idx: usize) -> Option<&AssetQualityRow> {
        if self.quality_by_id.is_empty() {
            return None;
        }
        let rec = self.records.get(idx)?;
        self.quality_by_id.get(&rec.id)
    }

    /// Read-only sparse RAM lookup for `#78 card_meta_slab` bit 8 (`aiEnrichment`) — zero SQLite query.
    #[inline]
    pub fn ai_enrichment_for(&self, idx: usize) -> Option<&AssetAiEnrichmentRow> {
        if self.ai_enrichment_by_id.is_empty() {
            return None;
        }
        let rec = self.records.get(idx)?;
        self.ai_enrichment_by_id.get(&rec.id)
    }

    /// Read-only sparse RAM lookup for `#78 card_meta_slab` bit 9 (`revLinks`) — zero SQLite query.
    /// Returns `Some((rev_count, link_count))` iff at least one count is non-zero.
    #[inline]
    pub fn rev_link_counts_for(&self, idx: usize) -> Option<(u16, u16)> {
        if self.rev_links_by_id.is_empty() {
            return None;
        }
        let rec = self.records.get(idx)?;
        let s = self.rev_links_by_id.get(&rec.id)?;
        if s.rev_count == 0 && s.link_count == 0 {
            None
        } else {
            Some((s.rev_count, s.link_count))
        }
    }

    /// Read-only sparse RAM lookup for revision count, link count, and 7-bit `link_kinds_mask`.
    #[inline]
    pub fn rev_link_summary_for(&self, idx: usize) -> Option<&RevLinkSummary> {
        if self.rev_links_by_id.is_empty() {
            return None;
        }
        let rec = self.records.get(idx)?;
        self.rev_links_by_id.get(&rec.id)
    }

    /// Read-only sparse RAM lookup for `#78 card_meta_slab` bit 10 (`c2pa`) — zero SQLite query.
    #[inline]
    pub fn c2pa_summary_for(&self, idx: usize) -> Option<&C2paSummary> {
        if self.c2pa_by_id.is_empty() {
            return None;
        }
        let rec = self.records.get(idx)?;
        self.c2pa_by_id.get(&rec.id)
    }

    pub(crate) fn extract_video_bookmark_summary(val: &Value) -> (u16, String) {
        let Some(arr) = val.as_array() else {
            return (0, String::new());
        };
        let count = arr.len().min(u16::MAX as usize) as u16;
        let mut parts: Vec<&str> = Vec::new();
        for item in arr {
            if let Some(lbl) = item.get("label").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                parts.push(lbl);
            }
            if let Some(note) = item.get("note").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
                parts.push(note);
            }
        }
        (count, parts.join(" "))
    }

    /// Synchronize in-memory `video_bookmark_count` and searchable bookmark text after
    /// `video_bookmarks.set` / `video_bookmarks.upsert` without reloading the entire library.
    pub fn sync_video_bookmarks_for_asset(&mut self, asset_id: &str, bookmarks_val: &Value) {
        let (cnt, text) = Self::extract_video_bookmark_summary(bookmarks_val);
        if text.is_empty() {
            self.video_bookmark_text_by_id.remove(asset_id);
        } else {
            self.video_bookmark_text_by_id.insert(asset_id.to_string(), text);
        }
        if let Some(&idx) = self.id_to_idx.get(asset_id) {
            if let Some(rec) = self.records.get_mut(idx) {
                if cnt > 0 {
                    let dm = rec
                        .domain_meta
                        .get_or_insert_with(|| Box::new(DomainMetaSummary::default()));
                    dm.video_bookmark_count = cnt;
                } else if let Some(ref mut dm) = rec.domain_meta {
                    dm.video_bookmark_count = 0;
                }
                let uid = rec.item_uid;
                self.rev = self.rev.saturating_add(1);
                self.record_rev_delta(vec![(uid, idx as u32)], false);
            }
        }
    }

    pub(crate) fn record_rev_delta(&mut self, mut pairs: Vec<(u64, u32)>, full_reset: bool) {
        if !full_reset && pairs.len() > 1 {
            pairs.sort_unstable();
            pairs.dedup();
        }
        if self.rev_delta_log.len() >= REV_DELTA_LOG_CAP {
            self.rev_delta_log.pop_front();
        }
        self.rev_delta_log.push_back((self.rev, pairs, full_reset));
    }

    /// Return `(current_rev, full_reset, changed_item_uids)` since `since_rev`.
    pub fn delta_since_rev(&self, since_rev: u64) -> (u64, bool, Vec<u64>) {
        let (rev, full_reset, uids, _) = self.delta_since_rev_with_indices(since_rev);
        (rev, full_reset, uids)
    }

    /// O(Δ) return of `(current_rev, full_reset, changed_item_uids, changed_indices)` since `since_rev`,
    /// avoiding O(N) scans over 500k records when hint indices match `item_uid`.
    pub fn delta_since_rev_with_indices(&self, since_rev: u64) -> (u64, bool, Vec<u64>, Vec<u32>) {
        if since_rev == self.rev {
            return (self.rev, false, Vec::new(), Vec::new());
        }
        if since_rev > self.rev {
            return (self.rev, true, Vec::new(), Vec::new());
        }
        let Some(&(oldest_rev, _, _)) = self.rev_delta_log.front() else {
            return (self.rev, true, Vec::new(), Vec::new());
        };
        if since_rev < oldest_rev.saturating_sub(1) {
            return (self.rev, true, Vec::new(), Vec::new());
        }
        let mut uids = Vec::new();
        let mut indices = Vec::new();
        let mut unresolved_uids: HashSet<u64> = HashSet::new();
        for (rev, pairs, full_reset) in &self.rev_delta_log {
            if *rev <= since_rev {
                continue;
            }
            if *full_reset {
                return (self.rev, true, Vec::new(), Vec::new());
            }
            for &(uid, hint_idx) in pairs {
                uids.push(uid);
                if hint_idx != u32::MAX
                    && self
                        .records
                        .get(hint_idx as usize)
                        .is_some_and(|r| r.item_uid == uid)
                {
                    indices.push(hint_idx);
                } else if hint_idx != u32::MAX {
                    unresolved_uids.insert(uid);
                }
            }
        }
        if !unresolved_uids.is_empty() {
            for (i, r) in self.records.iter().enumerate() {
                if unresolved_uids.contains(&r.item_uid) {
                    indices.push(i as u32);
                }
            }
        }
        if uids.len() > 1 {
            uids.sort_unstable();
            uids.dedup();
        }
        if indices.len() > 1 {
            indices.sort_unstable();
            indices.dedup();
        }
        (self.rev, false, uids, indices)
    }

    pub fn open(path: &Path, index_cache_dir: Option<&Path>) -> Result<Self, String> {
        let abs = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
        if !abs.is_dir() {
            return Err(format!("library directory does not exist: {}", abs.display()));
        }
        if abs.join("manifest.json").is_file() && abs.join("catalog.sqlite").is_file() {
            return Self::open_managed_v1(&abs);
        }
        let mut lib = Self::empty_shell(abs, LibraryMode::EagleLegacy, index_cache_dir);
        lib.conflict_files = scan_sync_conflict_files(&lib.path);
        lib.has_sync_conflict = !lib.conflict_files.is_empty();
        lib.is_cloud_synced_path = is_cloud_synced_path(&lib.path);
        lib.load_meta();
        lib.load_items();
        lib.reindex();
        Ok(lib)
    }

    /// Returns `true` when the library is online and free of cloud-sync conflict locks.
    #[inline]
    pub fn is_writable_state(&self) -> bool {
        !self.is_offline_readonly && !self.has_sync_conflict
    }

    /// Toggle Sync-Safe Mode (`DELETE` rollback journal vs `WAL`) on `.trovelib` / `InPlace` libraries.
    pub fn set_sync_safe_mode(&mut self, enabled: bool) -> Result<(), String> {
        let Some(ref mtx) = self.store else {
            return Err("Sync-Safe 模式仅适用于 .trovelib / 原位 SQLite 库".into());
        };
        let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .set_sync_safe_mode(enabled)
            .map_err(|e| format!("set_sync_safe_mode failed: {e}"))?;
        self.sync_safe_mode = guard.is_sync_safe_mode();
        self.rev += 1;
        Ok(())
    }

    /// Update XMP Sidecar sync mode (`Off` / `Read` / `ReadWrite`) on SQLite-backed libraries.
    pub fn set_xmp_mode(&mut self, mode: XmpMode) -> Result<(), String> {
        let Some(ref mtx) = self.store else {
            return Err("XMP Sidecar 模式仅适用于原位 / .trovelib SQLite 库".into());
        };
        let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .set_xmp_mode(mode)
            .map_err(|e| format!("set_xmp_mode failed: {e}"))?;
        self.xmp_mode = guard.xmp_mode();
        self.rev += 1;
        Ok(())
    }

    /// Rescan library & catalog directories for cloud-sync conflict files and refresh sync flags.
    pub fn refresh_sync_state(&mut self) {
        let mut dirs: Vec<&Path> = Vec::with_capacity(2);
        let cat_parent = self.catalog_path.as_deref().and_then(Path::parent);
        if self.mode == LibraryMode::InPlace {
            // In-Place iron law: ONLY scan the out-of-library `STATE_DIR/inplace/<id>/` catalog dir,
            // never the user's mounted original directory (`self.path`).
            if let Some(cp) = cat_parent {
                dirs.push(cp);
            }
        } else {
            dirs.push(self.path.as_path());
            if let Some(cp) = cat_parent {
                if cp != self.path.as_path() {
                    dirs.push(cp);
                }
            }
        }
        let mut found = Vec::new();
        for d in dirs {
            found.extend(scan_sync_conflict_files(d));
        }
        found.sort();
        found.dedup();
        self.has_sync_conflict = !found.is_empty();
        self.conflict_files = found;
        self.is_cloud_synced_path = is_cloud_synced_path(&self.path);
        if let Some(ref mtx) = self.store {
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            self.sync_safe_mode = guard.is_sync_safe_mode();
            self.xmp_mode = guard.xmp_mode();
        }
    }

    /// Explicitly create and populate the on-demand FTS5 trigram index (`fts_assets`).
    /// Returns `Ok(true)` if newly built, `Ok(false)` if already active or unsupported.
    pub fn ensure_fts_index(&mut self) -> Result<bool, String> {
        let Some(ref mtx) = self.store else {
            return Ok(false);
        };
        let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
        guard
            .ensure_fts_index()
            .map_err(|e| format!("ensure_fts_index failed: {e}"))
    }

    /// Open a native `.trovelib` v1 package directly from `trove-store` (zero directory scanning / `lstat`).
    pub fn open_managed_v1(abs: &Path) -> Result<Self, String> {
        let store = Store::open_managed(abs).map_err(|e| format!("open .trovelib failed: {e}"))?;
        Self::from_open_store(abs.to_path_buf(), LibraryMode::ManagedV1, None, false, store)
    }

    /// Rich pure-Rust media/EXIF/AI file probe passed into `Store::reconcile_paths_with_probe`.
    pub fn build_inplace_file_probe(
        path: &Path,
        ext_lower: &str,
        is_package: bool,
    ) -> InPlaceFileProbe {
        let mime = match ext_lower {
            "png" => Some("image/png"),
            "jpg" | "jpeg" => Some("image/jpeg"),
            "webp" => Some("image/webp"),
            "gif" => Some("image/gif"),
            "bmp" => Some("image/bmp"),
            "tif" | "tiff" => Some("image/tiff"),
            "heic" | "heif" => Some("image/heic"),
            "avif" => Some("image/avif"),
            "svg" => Some("image/svg+xml"),
            "pdf" => Some("application/pdf"),
            "mp4" | "m4v" => Some("video/mp4"),
            "mov" => Some("video/quicktime"),
            "webm" => Some("video/webm"),
            "psd" => Some("image/vnd.adobe.photoshop"),
            _ => None,
        }
        .map(str::to_string);

        if is_package {
            return InPlaceFileProbe {
                mime,
                ..Default::default()
            };
        }

        let ((mut w, mut h), palettes, video) = probe_asset_for_import(path, ext_lower);
        let mut dominant_rgb = palettes
            .first()
            .and_then(|p| p.get("color"))
            .and_then(trove_types::value_to_rgb)
            .map(|rgb| ((rgb[0] as i64) << 16) | ((rgb[1] as i64) << 8) | (rgb[2] as i64));
        let mut palettes_json = if palettes.is_empty() {
            None
        } else {
            serde_json::to_string(&palettes).ok()
        };

        let v3 = probe_file_v3(path);
        if palettes_json.is_none() && !v3.extracted_palettes.is_empty() {
            let synth: Vec<serde_json::Value> = v3
                .extracted_palettes
                .iter()
                .map(|(rgb, ratio)| {
                    serde_json::json!({
                        "color": [rgb[0], rgb[1], rgb[2]],
                        "ratio": ratio,
                    })
                })
                .collect();
            if dominant_rgb.is_none() {
                if let Some((rgb, _)) = v3.extracted_palettes.first() {
                    dominant_rgb =
                        Some(((rgb[0] as i64) << 16) | ((rgb[1] as i64) << 8) | (rgb[2] as i64));
                }
            }
            palettes_json = serde_json::to_string(&synth).ok();
        }
        if w == 0 || h == 0 {
            if let (Some(vw), Some(vh)) = (v3.width, v3.height) {
                if vw > 0 && vh > 0 {
                    w = vw;
                    h = vh;
                }
            }
        }
        let meta_p = v3.base;
        let mut exif = meta_p.exif.map(|e| AssetExifRow {
            asset_id: String::new(),
            camera: e.camera,
            lens: e.lens,
            iso: e.iso,
            aperture: e.aperture,
            focal_length: e.focal_length,
            shutter_sec: e.shutter_sec,
            taken_at_ms: e.taken_at_ms,
            orientation: e.orientation.map(|v| v as i64),
            color_space: e.color_space,
            gps_lat: e.gps_lat,
            gps_lon: e.gps_lon,
            raw_exif_json: None,
        });
        let ai_meta = meta_p.ai.map(|a| AssetAiMetaRow {
            asset_id: String::new(),
            generator: a.generator,
            prompt: a.prompt,
            negative_prompt: a.negative_prompt,
            model_name: a.model_name,
            model_hash: a.model_hash,
            sampler: a.sampler,
            scheduler: a.scheduler,
            seed: a.seed,
            steps: a.steps,
            cfg_scale: a.cfg_scale,
            loras_json: if a.loras.is_empty() {
                None
            } else {
                serde_json::to_string(&a.loras).ok()
            },
            workflow_json: a.workflow_json,
            raw_params_text: a.raw_params_text,
        });

        let mut media_flags = meta_p.media_flags;
        let mut v3_traits = v3.traits;
        let mut color_profile = meta_p.color_profile;
        let mut domain_meta = v3.domain_meta;
        if let Some(ref v) = video {
            if v.is_hdr {
                media_flags |= crate::record::MEDIA_FLAG_HDR;
                v3_traits |= trove_types::trait_bits::HDR;
            }
            if v.has_alpha {
                media_flags |= crate::record::MEDIA_FLAG_HAS_ALPHA;
                v3_traits |= trove_types::trait_bits::HAS_ALPHA | trove_types::trait_bits::VFX_OVERLAY;
            }
            if let Some(ha) = v.has_audio {
                if ha {
                    v3_traits |= trove_types::trait_bits::HAS_AUDIO;
                } else {
                    v3_traits &= !trove_types::trait_bits::HAS_AUDIO;
                }
            }
            if v.gps_lat.is_some() && v.gps_lon.is_some() {
                media_flags |= crate::record::MEDIA_FLAG_HAS_GPS;
                v3_traits |= trove_types::trait_bits::HAS_GPS;
                let ex = exif.get_or_insert_with(|| AssetExifRow {
                    asset_id: String::new(),
                    camera: None,
                    lens: None,
                    iso: None,
                    aperture: None,
                    focal_length: None,
                    shutter_sec: None,
                    taken_at_ms: None,
                    orientation: None,
                    color_space: None,
                    gps_lat: None,
                    gps_lon: None,
                    raw_exif_json: None,
                });
                if ex.gps_lat.is_none() {
                    ex.gps_lat = v.gps_lat;
                    ex.gps_lon = v.gps_lon;
                }
                if ex.camera.is_none() {
                    ex.camera = v.camera_make_model.clone();
                }
            }
            if color_profile.is_none() {
                if let Some(ref cp) = v.color_profile {
                    color_profile = Some(cp.clone());
                    if matches!(cp.as_str(), "Display P3" | "Rec.2020" | "Adobe RGB") {
                        media_flags |= crate::record::MEDIA_FLAG_WIDE_GAMUT;
                        v3_traits |= trove_types::trait_bits::WIDE_GAMUT;
                    }
                }
            }
            // Ensure video probe fields are merged into domain_meta.meta_json if not already present
            let mut extra = serde_json::Map::new();
            if let Some(fps) = v.fps {
                extra.insert("fps".to_string(), serde_json::json!(fps));
            }
            if v.is_vfr {
                extra.insert("isVfr".to_string(), serde_json::json!(true));
            }
            if let Some(ref c) = v.codec {
                extra.insert("videoCodec".to_string(), serde_json::json!(c));
            }
            if let Some(br) = v.bitrate_kbps {
                extra.insert("bitrateKbps".to_string(), serde_json::json!(br));
            }
            if let Some(bd) = v.bit_depth {
                extra.insert("bitDepth".to_string(), serde_json::json!(bd));
            }
            if let Some(ha) = v.has_audio {
                extra.insert("hasAudio".to_string(), serde_json::json!(ha));
            }
            if let Some(ref ac) = v.audio_codec {
                extra.insert("audioCodec".to_string(), serde_json::json!(ac));
            }
            if let Some(ch) = v.audio_channels {
                extra.insert("audioChannels".to_string(), serde_json::json!(ch));
            }
            if let Some(sr) = v.audio_sample_rate {
                extra.insert("audioSampleRate".to_string(), serde_json::json!(sr));
            }
            if v.rotation_deg != 0 {
                extra.insert("rotationDeg".to_string(), serde_json::json!(v.rotation_deg));
            }
            if let Some(ref ht) = v.hdr_transfer {
                extra.insert("hdrTransfer".to_string(), serde_json::json!(ht));
            }
            if let Some(ref lp) = v.log_profile {
                extra.insert("logProfile".to_string(), serde_json::json!(lp));
                v3_traits |= trove_types::trait_bits::LOG_COLOR_SPACE;
            }
            if let Some(ref tc) = v.start_timecode {
                extra.insert("startTimecode".to_string(), serde_json::json!(tc));
            }
            if v.has_alpha {
                extra.insert("hasAlpha".to_string(), serde_json::json!(true));
            }
            if !extra.is_empty() {
                let dm = domain_meta.get_or_insert_with(trove_store::AssetDomainMetaRow::default);
                dm.meta_json = crate::meta_probe::merge_meta_json_fields(dm.meta_json.take(), extra);
            }
        }
        let duration_sec = video
            .and_then(|v| v.duration)
            .or(v3.duration_sec)
            .or_else(|| meta_p.audio.as_ref().and_then(|a| a.duration_sec));
        let audio_waveform = meta_p.audio.as_ref().and_then(|au| {
            if au.waveform_peaks.is_empty() {
                None
            } else {
                Some(trove_store::AudioWaveformPayload {
                    peaks: au.waveform_peaks.clone(),
                    sample_rate: au.sample_rate.map(|v| v as i64),
                    bitrate_kbps: au.bitrate_kbps.map(|v| v as i64),
                    bpm: au.bpm,
                })
            }
        });

        InPlaceFileProbe {
            width: if w > 0 { Some(w as f64) } else { None },
            height: if h > 0 { Some(h as f64) } else { None },
            duration_sec,
            dominant_rgb,
            palettes_json,
            mime,
            exif,
            ai_meta,
            media_flags,
            frame_count: meta_p.frame_count.max(1),
            raw_preview_offset: meta_p.raw_preview_offset.map(|v| v as i64),
            raw_preview_len: meta_p.raw_preview_len.map(|v| v as i64),
            color_profile,
            v3_domain: v3.domain as u8,
            v3_subtype: v3.subtype as u8,
            v3_card_grammar: v3.card_grammar as u8,
            v3_traits,
            domain_meta,
            extracted_text: v3.extracted_text,
            text_source_kind: v3.text_source_kind,
            text_segments: v3.text_segments,
            compound_hint: v3.compound_hint,
            audio_waveform,
        }
    }

    /// Open (or mount for the first time) an In-Place library backed by an out-of-library
    /// catalog under `state_dir/inplace/<library_id>/catalog.sqlite`.
    ///
    /// - Offline / unmounted volumes open in read-only preview mode (`is_offline_readonly = true`)
    ///   without clearing or marking any catalog records missing.
    /// - Never writes any private files into `root_dir`.
    pub fn open_inplace(
        root_dir: &Path,
        state_dir: &Path,
        opts: &InPlaceOpenOptions,
    ) -> Result<Self, String> {
        let mut open_opts = opts.clone();
        // Suppress Store's built-in header-only initial scan so we run our full EXIF/AI probe instead.
        open_opts.initial_scan = Some(false);
        let mut store = Store::open_inplace_in_state_dir(root_dir, state_dir, &open_opts)
            .map_err(|e| format!("open in-place library failed: {e}"))?;
        let is_offline = store.is_offline();
        if !is_offline && !store.has_sync_conflict() {
            let need_scan = match opts.initial_scan {
                Some(true) => true,
                Some(false) => false,
                None => {
                    let count: i64 = store
                        .conn()
                        .query_row("SELECT COUNT(*) FROM assets", [], |r| r.get(0))
                        .unwrap_or(0);
                    count == 0
                }
            };
            if need_scan {
                store
                    .reconcile_paths_with_probe(&[], true, Self::build_inplace_file_probe)
                    .map_err(|e| format!("initial in-place scan failed: {e}"))?;
            }
        }
        let abs = if is_offline {
            store.root_dir().to_path_buf()
        } else {
            fs::canonicalize(store.root_dir()).unwrap_or_else(|_| store.root_dir().to_path_buf())
        };
        Self::from_open_store(
            abs,
            LibraryMode::InPlace,
            Some(state_dir.to_path_buf()),
            is_offline,
            store,
        )
    }

    /// Auto-detect and open Eagle `.library`, native `.trovelib`, or a registered `InPlace` folder.
    pub fn open_auto(
        path: &Path,
        state_dir: Option<&Path>,
        index_cache_dir: Option<&Path>,
    ) -> Result<Self, String> {
        if let Some(mode) = detect_library_mode(path) {
            return match mode {
                LibraryMode::ManagedV1 => {
                    let abs = fs::canonicalize(path).unwrap_or_else(|_| path.to_path_buf());
                    Self::open_managed_v1(&abs)
                }
                LibraryMode::EagleLegacy | LibraryMode::InPlace => Self::open(path, index_cache_dir),
            };
        }
        let sdir = state_dir
            .map(Path::to_path_buf)
            .unwrap_or_else(|| state_dir_default(None));
        let probed = probe_library(path, Some(&sdir));
        if probed.library_kind == LibraryKind::InPlace {
            let opts = InPlaceOpenOptions {
                initial_scan: Some(false),
                library_id: probed.library_id,
                ..Default::default()
            };
            return Self::open_inplace(path, &sdir, &opts);
        }
        Self::open(path, index_cache_dir)
    }

    /// Extract read-only parameters needed to run Phase 1 of two-phase lock-free In-Place reconcile
    /// completely outside `RwLock<Library>` and `Store` mutex.
    pub fn inplace_reconcile_prep_info(&self) -> Result<(PathBuf, PathBuf, String), String> {
        if self.mode != LibraryMode::InPlace {
            return Err("reconcile_inplace 仅适用于原位模式（InPlace）库".into());
        }
        let db_path = self
            .catalog_path
            .clone()
            .ok_or_else(|| "in-place catalog_path missing".to_string())?;
        Ok((db_path, self.path.clone(), self.name.clone()))
    }

    /// Phase 1 (lock-free): walk mounted roots, probe EXIF/AI/media & XMP using a short-lived RO snapshot.
    pub fn prepare_reconcile_inplace_lockfree(
        db_path: &Path,
        root_dir: &Path,
        lib_name: &str,
        changed_paths: &[String],
        full_scan: bool,
    ) -> Result<ReconcileBatchPlan, String> {
        reconcile_prepare_lockfree(
            db_path,
            root_dir,
            lib_name,
            changed_paths,
            full_scan,
            Self::build_inplace_file_probe,
        )
        .map_err(|e| format!("reconcile prepare failed: {e}"))
    }

    /// Phase 2 (brief write lock): commit a pre-probed `ReconcileBatchPlan` to SQLite & memory projection.
    pub fn commit_reconcile_inplace_plan(
        &mut self,
        plan: ReconcileBatchPlan,
    ) -> Result<ReconcileReport, String> {
        if self.mode != LibraryMode::InPlace {
            return Err("reconcile_inplace 仅适用于原位模式（InPlace）库".into());
        }
        let (report, refreshed_roots) = {
            let Some(ref mtx) = self.store else {
                return Err("in-place store handle missing".into());
            };
            let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            let rep = guard
                .reconcile_commit_plan(plan)
                .map_err(|e| format!("reconcile commit failed: {e}"))?;
            let roots = guard.in_place_roots().unwrap_or_default();
            (rep, roots)
        };

        self.is_offline_readonly = report.offline;
        self.in_place_roots.clear();
        for r in refreshed_roots {
            self.in_place_roots
                .insert(r.root_id, PathBuf::from(r.abs_path));
        }

        if !report.touched_ids.is_empty() || report.folders_changed {
            self.sync_from_store_delta(&report.touched_ids, report.folders_changed, None);
        }
        Ok(report)
    }

    /// Run deterministic In-Place reconciliation against the mounted user directory using the
    /// full pure-Rust EXIF/AI/palette probe and incrementally sync memory projection in O(K).
    pub fn reconcile_inplace(
        &mut self,
        changed_paths: &[String],
        full_scan: bool,
    ) -> Result<ReconcileReport, String> {
        let (db_path, root_dir, lib_name) = self.inplace_reconcile_prep_info()?;
        let plan = Self::prepare_reconcile_inplace_lockfree(
            &db_path,
            &root_dir,
            &lib_name,
            changed_paths,
            full_scan,
        )?;
        self.commit_reconcile_inplace_plan(plan)
    }

    /// Build a complete hot in-memory `Library` projection from an opened `trove-store::Store`
    /// using zero-copy streaming SQLite queries (no intermediate `StoreProjection` / `AssetRow` Vec).
    pub(crate) fn from_open_store(
        abs: PathBuf,
        mode: LibraryMode,
        state_dir: Option<PathBuf>,
        is_offline_readonly: bool,
        store: Store,
    ) -> Result<Self, String> {
        let meta_map = store
            .load_library_meta_map()
            .map_err(|e| format!("load library_meta failed: {e}"))?;
        let snap = store
            .load_meta_snapshot()
            .map_err(|e| format!("load meta snapshot failed: {e}"))?;
        let ip_root_rows = store
            .in_place_roots()
            .map_err(|e| format!("load in_place_roots failed: {e}"))?;
        let asset_total = store
            .asset_count()
            .map_err(|e| format!("count assets failed: {e}"))?;

        let mut lib = Self::empty_shell(abs.clone(), mode, None);
        lib.library_id = Some(store.library_id().to_string());
        lib.state_dir = state_dir;
        lib.catalog_path = Some(store.db_path().to_path_buf());
        lib.is_offline_readonly = is_offline_readonly;
        lib.sync_safe_mode = store.is_sync_safe_mode();
        lib.conflict_files = store.sync_conflict_files().to_vec();
        lib.has_sync_conflict = store.has_sync_conflict();
        lib.is_cloud_synced_path = is_cloud_synced_path(&abs);
        lib.xmp_mode = store.xmp_mode();
        lib.name = store.name().to_string();
        lib.app_version = Some(env!("CARGO_PKG_VERSION").to_string());
        lib.modification_time = meta_map
            .get("updated_at_ms")
            .and_then(|s| s.parse::<i64>().ok())
            .map(|ts| json!(ts));

        let mut ip_roots_str: HashMap<String, String> = HashMap::with_capacity(ip_root_rows.len());
        for r in &ip_root_rows {
            lib.in_place_roots
                .insert(r.root_id.clone(), PathBuf::from(&r.abs_path));
            ip_roots_str.insert(r.root_id.clone(), r.abs_path.clone());
        }

        lib.apply_store_meta_fields(
            &snap.folders,
            &snap.tags,
            &snap.tag_groups,
            &snap.smart_folders,
            &snap.saved_filters,
            snap.history,
        );

        let abs_str = abs.to_string_lossy().into_owned();
        let media_root_str = abs.join("media").to_string_lossy().into_owned();
        let ip_roots_str_opt = if ip_roots_str.is_empty() {
            None
        } else {
            Some(&ip_roots_str)
        };

        let profile = std::env::var_os("TROVE_BENCH_PROFILE").is_some();
        let t_start = std::time::Instant::now();

        #[inline]
        fn resolve_idx(
            aid: &str,
            records: &[ItemRecord],
            id_to_idx: &HashMap<String, usize>,
            hint: &mut usize,
        ) -> Option<usize> {
            let h = *hint;
            if h < records.len() && records[h].id == aid {
                *hint = h + 1;
                return Some(h);
            }
            if h + 1 < records.len() && records[h + 1].id == aid {
                *hint = h + 2;
                return Some(h + 1);
            }
            id_to_idx.get(aid).copied().map(|i| {
                *hint = i + 1;
                i
            })
        }

        #[allow(clippy::too_many_arguments)]
        fn stream_folders_and_tags(
            st: &trove_store::Store,
            tags: &[trove_store::TagRow],
            records: &mut [ItemRecord],
            id_to_idx: &HashMap<String, usize>,
            profile: bool,
            t_folders_ms: &mut f64,
            t_tags_ms: &mut f64,
        ) -> trove_store::StoreResult<()> {
            let tf = std::time::Instant::now();
            let mut f_hint = 0usize;
            st.stream_asset_folders_grouped(|aid, fids| {
                if let Some(idx) = resolve_idx(aid, records, id_to_idx, &mut f_hint) {
                    let mut v = Vec::with_capacity(fids.len());
                    v.extend(fids.drain(..));
                    records[idx].folders = v;
                }
            })?;
            if profile {
                *t_folders_ms = tf.elapsed().as_secs_f64() * 1000.0;
            }
            let tt = std::time::Instant::now();
            let mut t_hint = 0usize;
            st.stream_asset_tags_grouped(tags, |aid, tnames| {
                if let Some(idx) = resolve_idx(aid, records, id_to_idx, &mut t_hint) {
                    let mut v = Vec::with_capacity(tnames.len());
                    for &t in tnames {
                        v.push(t.to_string());
                    }
                    records[idx].tags = v;
                }
            })?;
            if profile {
                *t_tags_ms = tt.elapsed().as_secs_f64() * 1000.0;
            }
            Ok(())
        }

        #[allow(clippy::too_many_arguments)]
        fn stream_aux_tables(
            st: &trove_store::Store,
            (has_people, has_exif, has_ai, has_ocr): (bool, bool, bool, bool),
            records: &mut [ItemRecord],
            id_to_idx: &HashMap<String, usize>,
            ocr_by_id: &mut HashMap<String, String>,
            profile: bool,
            t_aux_ms: &mut f64,
        ) -> trove_store::StoreResult<()> {
            let taux = std::time::Instant::now();
            if has_people {
                let mut p_hint = 0usize;
                st.stream_asset_people_grouped(|aid, pnames| {
                    if let Some(idx) = resolve_idx(aid, records, id_to_idx, &mut p_hint) {
                        let mut v = Vec::with_capacity(pnames.len());
                        v.extend_from_slice(pnames);
                        records[idx].people = v;
                    }
                })?;
            }
            if has_exif {
                let mut e_hint = 0usize;
                st.stream_asset_exif(|aid, row| {
                    if let Some(idx) = resolve_idx(aid, records, id_to_idx, &mut e_hint) {
                        records[idx].exif = ExifSummary::from_store_row(&row);
                    }
                })?;
            }
            if has_ai {
                let mut ai_hint = 0usize;
                st.stream_asset_ai_meta(|aid, row| {
                    if let Some(idx) = resolve_idx(aid, records, id_to_idx, &mut ai_hint) {
                        records[idx].ai_meta = AiMetaSummary::from_store_summary(&row);
                    }
                })?;
            }
            if has_ocr {
                st.stream_asset_ocr(|aid, txt| {
                    ocr_by_id.insert(aid.to_string(), txt.to_string());
                })?;
            }
            if profile {
                *t_aux_ms = taux.elapsed().as_secs_f64() * 1000.0;
            }
            Ok(())
        }

        #[inline]
        fn resolve_local_sorted(aid: &str, slice: &[ItemRecord], hint: &mut usize) -> Option<usize> {
            let h = *hint;
            if h < slice.len() && slice[h].id == aid {
                *hint = h + 1;
                return Some(h);
            }
            if h + 1 < slice.len() && slice[h + 1].id == aid {
                *hint = h + 2;
                return Some(h + 1);
            }
            match slice.binary_search_by(|r| r.id.as_str().cmp(aid)) {
                Ok(i) => {
                    *hint = i + 1;
                    Some(i)
                }
                Err(_) => None,
            }
        }

        let mut t_assets_ms = 0.0;
        let mut t_folders_ms = 0.0;
        let mut t_tags_ms = 0.0;
        let mut t_aux_ms = 0.0;
        let mut t_idmap_ms = 0.0;

        let db_path = store.db_path().to_path_buf();
        let par_chunks = if asset_total >= 10_000 && db_path.is_file() {
            let n_workers = rayon::current_num_threads().clamp(2, 6);
            store
                .asset_rowid_chunks(n_workers)
                .ok()
                .filter(|c| c.len() >= 2 && c.iter().map(|x| x.2).sum::<usize>() == asset_total)
        } else {
            None
        };

        let (records, id_to_idx) = if let Some(chunks) = par_chunks {
            // Safe zero-extra-RSS parallel cold load across up to 6 read-only SQLite workers.
            let ta = std::time::Instant::now();
            let mut records: Vec<ItemRecord> =
                (0..asset_total).map(|_| ItemRecord::placeholder()).collect();

            let mut slice_meta: Vec<(i64, i64, usize, &mut [ItemRecord])> =
                Vec::with_capacity(chunks.len());
            {
                let mut rest = records.as_mut_slice();
                let mut base_pos = 0usize;
                for (lo, hi, cnt) in chunks {
                    let (head, tail) = rest.split_at_mut(cnt);
                    slice_meta.push((lo, hi, base_pos, head));
                    base_pos += cnt;
                    rest = tail;
                }
            }

            let phase_a_res: Result<Vec<(bool, String, String)>, String> = slice_meta
                .par_iter_mut()
                .map(|(lo, hi, base_pos, slice)| {
                    let reader = ParallelChunkReader::open(&db_path)
                        .map_err(|e| format!("open parallel reader failed: {e}"))?;
                    let mut local_i = 0usize;
                    let mut local_sorted = true;
                    reader
                        .stream_assets_rowid_range(*lo, *hi, |row| {
                            if local_i < slice.len() {
                                if local_i > 0 && slice[local_i - 1].id.as_str() >= row.id {
                                    local_sorted = false;
                                }
                                slice[local_i] = ItemRecord::from_store_row_ref(
                                    *base_pos + local_i,
                                    &abs_str,
                                    &media_root_str,
                                    Some(&db_path),
                                    ip_roots_str_opt,
                                    &row,
                                );
                                local_i += 1;
                            }
                        })
                        .map_err(|e| format!("parallel stream assets failed: {e}"))?;
                    if local_i != slice.len() {
                        return Err(format!(
                            "parallel asset chunk count mismatch: expected {}, got {}",
                            slice.len(),
                            local_i
                        ));
                    }
                    let first_id = slice.first().map(|r| r.id.clone()).unwrap_or_default();
                    let last_id = slice.last().map(|r| r.id.clone()).unwrap_or_default();
                    Ok((local_sorted, first_id, last_id))
                })
                .collect();
            let chunk_bounds = phase_a_res?;
            if profile {
                t_assets_ms = ta.elapsed().as_secs_f64() * 1000.0;
            }

            let all_sorted_disjoint = chunk_bounds.iter().all(|(ok, _, _)| *ok)
                && chunk_bounds
                    .windows(2)
                    .all(|w| w[0].2.as_str() < w[1].1.as_str());

            let (has_people, has_exif, has_ai, has_ocr) = store
                .has_nonempty_aux_tables()
                .unwrap_or((true, true, true, true));

            if all_sorted_disjoint {
                // Parallel Phase B: disjoint ID ranges allow 6-way parallel folder + tag loading!
                let tf = std::time::Instant::now();
                let tags_ref = &snap.tags;
                let phase_b_res: Result<(), String> = slice_meta
                    .par_iter_mut()
                    .zip(chunk_bounds.par_iter())
                    .try_for_each(|((_, _, _, slice), (_, lo_id, hi_id))| {
                        let reader = ParallelChunkReader::open(&db_path)
                            .map_err(|e| format!("open parallel reader B failed: {e}"))?;
                        let mut f_hint = 0usize;
                        reader
                            .stream_asset_folders_id_range(lo_id, hi_id, |aid, fids| {
                                if let Some(li) = resolve_local_sorted(aid, slice, &mut f_hint) {
                                    let mut v = Vec::with_capacity(fids.len());
                                    v.extend(fids.drain(..));
                                    slice[li].folders = v;
                                }
                            })
                            .map_err(|e| format!("parallel stream folders failed: {e}"))?;
                        let mut t_hint = 0usize;
                        reader
                            .stream_asset_tags_id_range(lo_id, hi_id, tags_ref, |aid, tnames| {
                                if let Some(li) = resolve_local_sorted(aid, slice, &mut t_hint) {
                                    let mut v = Vec::with_capacity(tnames.len());
                                    for &t in tnames {
                                        v.push(t.to_string());
                                    }
                                    slice[li].tags = v;
                                }
                            })
                            .map_err(|e| format!("parallel stream tags failed: {e}"))?;
                        Ok(())
                    });
                phase_b_res?;
                if profile {
                    t_folders_ms = tf.elapsed().as_secs_f64() * 1000.0;
                }
            }
            drop(slice_meta);

            let tid = std::time::Instant::now();
            let mut id_to_idx = HashMap::with_capacity(records.len());
            for (i, rec) in records.iter().enumerate() {
                id_to_idx.insert(rec.id.clone(), i);
            }
            if profile {
                t_idmap_ms = tid.elapsed().as_secs_f64() * 1000.0;
            }
            if !all_sorted_disjoint {
                store
                    .with_streaming_read_snapshot(|st| {
                        stream_folders_and_tags(
                            st,
                            &snap.tags,
                            &mut records,
                            &id_to_idx,
                            profile,
                            &mut t_folders_ms,
                            &mut t_tags_ms,
                        )
                    })
                    .map_err(|e| format!("stream folders/tags fallback failed: {e}"))?;
            }

            if has_people || has_exif || has_ai || has_ocr {
                store
                    .with_streaming_read_snapshot(|st| {
                        stream_aux_tables(
                            st,
                            (has_people, has_exif, has_ai, has_ocr),
                            &mut records,
                            &id_to_idx,
                            &mut lib.ocr_by_id,
                            profile,
                            &mut t_aux_ms,
                        )
                    })
                    .map_err(|e| format!("stream aux tables failed: {e}"))?;
            } else {
                store.shrink_memory();
            }

            (records, id_to_idx)
        } else {
            let mut records: Vec<ItemRecord> = Vec::with_capacity(asset_total);
            let mut id_to_idx: HashMap<String, usize> = HashMap::with_capacity(asset_total);
            store
                .with_streaming_read_snapshot(|st| {
                    let ta = std::time::Instant::now();
                    st.stream_assets(|row| {
                        let idx = records.len();
                        let rec = ItemRecord::from_store_row_ref(
                            idx,
                            &abs_str,
                            &media_root_str,
                            Some(&db_path),
                            ip_roots_str_opt,
                            &row,
                        );
                        id_to_idx.insert(rec.id.clone(), idx);
                        records.push(rec);
                    })?;
                    if profile {
                        t_assets_ms = ta.elapsed().as_secs_f64() * 1000.0;
                    }

                    stream_folders_and_tags(
                        st,
                        &snap.tags,
                        &mut records,
                        &id_to_idx,
                        profile,
                        &mut t_folders_ms,
                        &mut t_tags_ms,
                    )?;
                    let aux_flags = st
                        .has_nonempty_aux_tables()
                        .unwrap_or((true, true, true, true));
                    stream_aux_tables(
                        st,
                        aux_flags,
                        &mut records,
                        &id_to_idx,
                        &mut lib.ocr_by_id,
                        profile,
                        &mut t_aux_ms,
                    )
                })
                .map_err(|e| format!("stream store projection failed: {e}"))?;
            (records, id_to_idx)
        };

        let t_reidx = std::time::Instant::now();
        let mut records = records;
        if let Ok(v2_map) = store.load_sparse_asset_v2_ext() {
            for (aid, ext_row) in &v2_map {
                if let Some(&idx) = id_to_idx.get(aid) {
                    records[idx].apply_v2_ext(ext_row);
                }
            }
        }
        let mut c2pa_trait_ids: Vec<String> = Vec::new();
        if let Ok(v3_map) = store.load_sparse_asset_v3_ext() {
            for (aid, v3_row) in &v3_map {
                if let Some(&idx) = id_to_idx.get(aid) {
                    records[idx].apply_v3_ext(v3_row);
                }
                if (v3_row.traits & trove_types::trait_bits::HAS_C2PA) != 0 {
                    c2pa_trait_ids.push(aid.clone());
                }
            }
        }
        if let Ok(dm_map) = store.load_all_asset_domain_meta() {
            for (aid, dm_row) in &dm_map {
                if let Some(&idx) = id_to_idx.get(aid) {
                    records[idx].domain_meta = DomainMetaSummary::from_store_row(dm_row);
                }
                if let Some(nfo_txt) = crate::nfo_probe::extract_nfo_search_text_from_meta_json(
                    dm_row.meta_json.as_deref(),
                ) {
                    lib.nfo_text_by_id.insert(aid.clone(), nfo_txt);
                }
                if let Some(c2pa) = extract_c2pa_summary_from_meta_json(dm_row.meta_json.as_deref()) {
                    lib.c2pa_by_id.insert(aid.clone(), c2pa);
                }
            }
        }
        for aid in c2pa_trait_ids {
            lib.c2pa_by_id.entry(aid).or_insert_with(|| C2paSummary {
                digital_source_type: "unknown".to_string(),
                issuer: None,
            });
        }
        if let Ok(q_map) = store.load_all_asset_quality() {
            lib.quality_by_id = q_map;
        }
        if let Ok(ai_enr_map) = store.load_all_asset_ai_enrichment() {
            lib.ai_enrichment_by_id = ai_enr_map;
        }
        if let Ok(st_map) = store.load_all_shadow_tags() {
            lib.shadow_tags_by_id = st_map;
        }
        if let Ok(rl_map) = store.load_all_rev_link_summaries() {
            lib.rev_links_by_id = rl_map;
        }
        if let Ok(vb_map) = store.load_all_video_bookmarks() {
            for (aid, val) in &vb_map {
                let (cnt, text) = Self::extract_video_bookmark_summary(val);
                if let Some(&idx) = id_to_idx.get(aid) {
                    if cnt > 0 {
                        let dm = records[idx]
                            .domain_meta
                            .get_or_insert_with(|| Box::new(DomainMetaSummary::default()));
                        dm.video_bookmark_count = cnt;
                    }
                }
                if !text.is_empty() {
                    lib.video_bookmark_text_by_id.insert(aid.clone(), text);
                }
            }
        }
        if let Ok(ws_map) = store.load_all_watch_stats() {
            lib.watch_stats_by_id = ws_map;
        }
        if let Ok(vf_list) = store.load_vault_folders() {
            lib.vault_folder_ids = vf_list.into_iter().collect();
        }
        if let Ok(short_payloads) = store.load_short_payload_texts(8192) {
            lib.payload_text_by_id = short_payloads;
        }
        lib.has_cold_text_content = store.has_any_text_content().unwrap_or(false);
        if let Ok((syns, parents)) = store.load_tag_ontology() {
            lib.tag_synonyms = syns;
            lib.tag_parents = parents;
        }
        lib.records = records;
        lib.id_to_idx = id_to_idx;
        lib.ocr_overlay_dirty = false;
        lib.store = Some(Mutex::new(store));
        lib.reindex_inner(true);
        if profile {
            let reidx_ms = t_reidx.elapsed().as_secs_f64() * 1000.0;
            let total_ms = t_start.elapsed().as_secs_f64() * 1000.0;
            eprintln!(
                "[profile] n={} assets={:.1}ms folders_tags={:.1}ms tags_fb={:.1}ms idmap={:.1}ms aux={:.1}ms reindex={:.1}ms total={:.1}ms",
                lib.records.len(), t_assets_ms, t_folders_ms, t_tags_ms, t_idmap_ms, t_aux_ms, reidx_ms, total_ms
            );
        }
        Ok(lib)
    }

    fn apply_store_meta_fields(
        &mut self,
        folders: &[FolderRow],
        tags: &[TagRow],
        tag_groups: &[TagGroupRow],
        smart_folders: &[SmartFolderRow],
        saved_filters: &[SavedFilterRow],
        history: HistoryState,
    ) {
        self.folders = folder_rows_to_tree(folders);
        self.folder_privacy = propagate_folder_privacy(folders);
        self.smart_folders = smart_folder_rows_to_values(smart_folders);
        self.tag_groups = tag_group_rows_to_values(tag_groups, tags);
        self.tag_history = tags
            .iter()
            .filter(|t| t.in_history)
            .map(|t| t.name.clone())
            .collect();
        self.saved_filters = saved_filter_rows_to_values(saved_filters);
        self.history_state = history;
    }

    fn refresh_store_meta_fields(&mut self) {
        let meta_pack: Option<(
            StoreMetaSnapshot,
            bool,
            XmpMode,
            HashMap<String, String>,
            HashMap<String, Vec<String>>,
            Vec<String>,
        )> = self.store.as_ref().and_then(|mtx| {
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            guard.load_meta_snapshot().ok().map(|s| {
                let (syns, parents) = guard.load_tag_ontology().unwrap_or_default();
                let vf = guard.load_vault_folders().unwrap_or_default();
                (
                    s,
                    guard.is_sync_safe_mode(),
                    guard.xmp_mode(),
                    syns,
                    parents,
                    vf,
                )
            })
        });
        if let Some((s, sync_safe, xmp_mode, syns, parents, vf)) = meta_pack {
            self.sync_safe_mode = sync_safe;
            self.xmp_mode = xmp_mode;
            self.tag_synonyms = syns;
            self.tag_parents = parents;
            self.vault_folder_ids = vf.into_iter().collect();
            self.apply_store_meta_fields(
                &s.folders,
                &s.tags,
                &s.tag_groups,
                &s.smart_folders,
                &s.saved_filters,
                s.history,
            );
        }
    }

    fn load_meta_fields(&mut self) {
        let mp = self.path.join("metadata.json");
        let meta: Value = File::open(&mp)
            .ok()
            .and_then(|f| serde_json::from_reader(BufReader::new(f)).ok())
            .unwrap_or(Value::Object(Default::default()));
        if let Some(obj) = meta.as_object() {
            if let Some(n) = obj.get("name").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) {
                self.name = n.to_string();
            }
            self.app_version = obj.get("applicationVersion").and_then(|v| v.as_str()).map(str::to_string);
            self.modification_time = obj.get("modificationTime").cloned();
            self.folders = obj
                .get("folders")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter(|x| x.is_object()).cloned().collect())
                .unwrap_or_default();
            self.smart_folders = obj
                .get("smartFolders")
                .and_then(|v| v.as_array())
                .map(|a| a.iter().filter(|x| x.is_object()).cloned().collect())
                .unwrap_or_default();
            self.tag_groups = normalize_tag_groups(obj.get("tagsGroups"));
            let mut notes = Vec::new();
            if self.app_version.is_none() {
                notes.push("库根 metadata.json 没有 applicationVersion，这个库可能不是 Eagle 写的".into());
            } else if let Some(ref ver) = self.app_version {
                let maj = ver.split('.').next().unwrap_or("");
                if maj != "4" && maj != "5" {
                    notes.push(format!("库是 Eagle {ver} 写的；本版本按 Eagle 4/5 的目录结构读写，不认识的字段会原样保留"));
                }
            }
            self.compat_notes = notes;
        }
        let tp = self.path.join("tags.json");
        self.tag_history = File::open(&tp)
            .ok()
            .and_then(|f| serde_json::from_reader::<_, Value>(BufReader::new(f)).ok())
            .and_then(|v| v.get("historyTags")?.as_array().cloned())
            .map(|a| a.into_iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
            .unwrap_or_default();
    }

    pub fn load_meta(&mut self) {
        if self.mode == LibraryMode::EagleLegacy {
            self.load_meta_fields();
        } else {
            self.refresh_store_meta_fields();
        }
        self.rebuild_folder_caches();
        self.default_order_cache = OnceLock::new();
        self.rev += 1;
        self.record_rev_delta(Vec::new(), true);
    }

    pub fn load_items(&mut self) {
        let images = self.path.join("images");
        if !images.is_dir() {
            return;
        }
        let Ok(rd) = fs::read_dir(&images) else {
            return;
        };
        let mut dirs: Vec<(String, PathBuf)> = rd
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_str()?.to_string();
                if name.ends_with(".info") && e.file_type().is_ok_and(|t| t.is_dir()) {
                    Some((name, e.path()))
                } else {
                    None
                }
            })
            .collect();
        dirs.sort_by(|a, b| a.0.cmp(&b.0));

        let sig = self
            .index_cache_dir
            .as_ref()
            .and_then(|_| build_sig(&self.path, &dirs));

        if let (Some(cdir), Some(s)) = (self.index_cache_dir.as_ref(), sig.as_ref()) {
            if let Some(payload) = try_load_cache(cdir, &self.path, s) {
                self.records = payload
                    .items
                    .into_iter()
                    .enumerate()
                    .map(|(i, c)| ItemRecord::from_cached(i, c))
                    .collect();
                self.corrupt.extend(payload.corrupt);
                self.cache_hit = true;
                return;
            }
        }

        let raw: Vec<(usize, String, Result<ItemRecord, String>)> = dirs
            .par_iter()
            .enumerate()
            .map(|(i, (dname, dpath))| {
                let files: Option<HashSet<String>> = fs::read_dir(dpath).ok().map(|it| {
                    it.flatten()
                        .filter(|e| e.file_type().is_ok_and(|t| t.is_file()))
                        .filter_map(|e| e.file_name().to_str().map(str::to_string))
                        .collect()
                });
                let fallback = dname.strip_suffix(".info").unwrap_or(dname);
                let res = load_item_record(dpath, fallback, files.as_ref());
                (i, dname.clone(), res)
            })
            .collect();

        let corrupt_base = self.corrupt.len();
        let mut records = Vec::with_capacity(raw.len());
        let mut seen = HashSet::with_capacity(raw.len());
        for (_, dname, res) in raw {
            match res {
                Ok(mut rec) => {
                    if !seen.insert(rec.id.clone()) {
                        self.corrupt.push(format!("{dname}: id {} 与已有条目重复", rec.id));
                        continue;
                    }
                    rec.order_pos = records.len();
                    records.push(rec);
                }
                Err(e) => {
                    self.corrupt.push(format!("{dname}/metadata.json: {e}"));
                }
            }
        }
        self.records = records;
        self.cache_sig = sig;
        self.cache_corrupt = self.corrupt[corrupt_base..].to_vec();
    }

    pub fn write_index_cache(&mut self) -> bool {
        if self.mode != LibraryMode::EagleLegacy {
            return false;
        }
        let Some(ref cdir) = self.index_cache_dir else {
            return false;
        };
        let Some(ref sig) = self.cache_sig else {
            return false;
        };
        if self.cache_written {
            return false;
        }
        let payload = IndexCachePayload {
            version: INDEX_CACHE_VERSION,
            lib: self.path.to_string_lossy().into_owned(),
            sig: sig.clone(),
            corrupt: self.cache_corrupt.clone(),
            items: self.records.iter().map(ItemRecord::to_cached).collect(),
        };
        let ok = write_cache_atomic(cdir, &self.path, &payload);
        if ok {
            self.cache_written = true;
        }
        ok
    }

    fn index_delta(&mut self, pos: usize, sign: i8) {
        self.index_delta_ex(pos, sign, false, false, false);
    }

    fn index_delta_ex(
        &mut self,
        pos: usize,
        sign: i8,
        skip_folders: bool,
        skip_tags: bool,
        skip_ext: bool,
    ) {
        let m = &self.records[pos];
        let add = sign > 0;
        let has_orig = m.original.is_some();
        let has_ext = !m.ext.is_empty();

        if has_orig {
            if add {
                self.with_original += 1;
            } else {
                self.with_original = self.with_original.saturating_sub(1);
            }
        } else if has_ext && !m.is_virtual() {
            if add {
                self.missing_ids.insert(m.id.clone());
            } else {
                self.missing_ids.remove(&m.id);
            }
        }
        if m.thumb.is_none() {
            if add {
                self.no_thumb_file += 1;
                if m.no_thumbnail {
                    self.no_thumb_flagged += 1;
                } else {
                    self.no_thumb_unmarked += 1;
                }
            } else {
                self.no_thumb_file = self.no_thumb_file.saturating_sub(1);
                if m.no_thumbnail {
                    self.no_thumb_flagged = self.no_thumb_flagged.saturating_sub(1);
                } else {
                    self.no_thumb_unmarked = self.no_thumb_unmarked.saturating_sub(1);
                }
            }
        }
        if m.has_hashkey_leak {
            if add {
                self.hashkey_leak += 1;
            } else {
                self.hashkey_leak = self.hashkey_leak.saturating_sub(1);
            }
        }
        if m.is_deleted {
            if add {
                self.deleted_set_idx.insert(pos);
            } else {
                self.deleted_set_idx.remove(&pos);
            }
            return;
        }

        let sz = m.size.unwrap_or(0).max(0) as u64;
        let dom_idx = (m.effective_domain() as usize).min(8);
        let rep_idx = (m.effective_representation() as usize).min(3);
        let pos_u32_v3 = pos as u32;
        if add {
            self.alive_count += 1;
            self.alive_bytes = self.alive_bytes.saturating_add(sz);
            if !has_orig && has_ext && !m.is_virtual() {
                self.missing_alive_count += 1;
            }
            let sb = m.star.unwrap_or(0).clamp(0, 5) as usize;
            self.star_counts[sb] += 1;
            posting_insert(&mut self.domain_items[dom_idx], pos_u32_v3);
            self.repr_counts[rep_idx] += 1;
        } else {
            self.alive_count = self.alive_count.saturating_sub(1);
            self.alive_bytes = self.alive_bytes.saturating_sub(sz);
            if !has_orig && has_ext && !m.is_virtual() {
                self.missing_alive_count = self.missing_alive_count.saturating_sub(1);
            }
            let sb = m.star.unwrap_or(0).clamp(0, 5) as usize;
            self.star_counts[sb] = self.star_counts[sb].saturating_sub(1);
            posting_remove(&mut self.domain_items[dom_idx], pos_u32_v3);
            self.repr_counts[rep_idx] = self.repr_counts[rep_idx].saturating_sub(1);
        }

        if !skip_folders {
            let pos_u32 = pos as u32;
            if m.folders.is_empty() {
                if add {
                    self.unfiled_set.insert(pos);
                } else {
                    self.unfiled_set.remove(&pos);
                }
            } else if m.folders.len() == 1 {
                let fid = &m.folders[0];
                if valid_id(fid) {
                    if add {
                        if let Some(v) = self.folder_items.get_mut(fid) {
                            posting_insert(v, pos_u32);
                        } else {
                            self.folder_items.insert(fid.clone(), vec![pos_u32]);
                        }
                    } else if let Some(v) = self.folder_items.get_mut(fid) {
                        posting_remove(v, pos_u32);
                    }
                }
            } else {
                let mut seen_f = HashSet::with_capacity(m.folders.len());
                for fid in &m.folders {
                    if valid_id(fid) && seen_f.insert(fid.as_str()) {
                        if add {
                            if let Some(v) = self.folder_items.get_mut(fid) {
                                posting_insert(v, pos_u32);
                            } else {
                                self.folder_items.insert(fid.clone(), vec![pos_u32]);
                            }
                        } else if let Some(v) = self.folder_items.get_mut(fid) {
                            posting_remove(v, pos_u32);
                        }
                    }
                }
            }
        }

        if !skip_tags {
            let pos_u32 = pos as u32;
            if m.tags.is_empty() {
                if add {
                    self.untagged_set.insert(pos);
                } else {
                    self.untagged_set.remove(&pos);
                }
            } else {
                let use_linear = m.tags.len() <= 4;
                let mut seen_t: HashSet<Cow<'_, str>> = if use_linear {
                    HashSet::new()
                } else {
                    HashSet::with_capacity(m.tags.len())
                };
                for (idx_t, t) in m.tags.iter().enumerate() {
                    let tl = to_lower_cow(t);
                    if use_linear {
                        if m.tags[..idx_t]
                            .iter()
                            .any(|prev| to_lower_cow(prev).as_ref() == tl.as_ref())
                        {
                            continue;
                        }
                    } else if !seen_t.insert(tl.clone()) {
                        continue;
                    }
                    let tl_str = tl.as_ref();
                    if add {
                        if let Some(c) = self.tag_counts.get_mut(t) {
                            *c += 1;
                        } else {
                            self.tag_counts.insert(t.clone(), 1);
                        }
                        if !self.tag_names.contains_key(tl_str) {
                            self.tag_names.insert(tl_str.to_string(), t.clone());
                        }
                        if let Some(v) = self.tag_items.get_mut(tl_str) {
                            posting_insert(v, pos_u32);
                        } else {
                            self.tag_items.insert(tl_str.to_string(), vec![pos_u32]);
                        }
                    } else {
                        if let Some(c) = self.tag_counts.get_mut(t) {
                            if *c <= 1 {
                                self.tag_counts.remove(t);
                            } else {
                                *c -= 1;
                            }
                        }
                        let empty_s = if let Some(v) = self.tag_items.get_mut(tl_str) {
                            posting_remove(v, pos_u32);
                            v.is_empty()
                        } else {
                            false
                        };
                        if empty_s {
                            self.tag_items.remove(tl_str);
                            self.tag_names.remove(tl_str);
                        }
                    }
                }
            }
        }

        if !skip_ext {
            let ek = if m.ext.is_empty() { "?" } else { m.ext.as_str() };
            let el = m.ext_lower.as_str();
            let pos_u32 = pos as u32;
            if add {
                if let Some(c) = self.exts.get_mut(ek) {
                    *c += 1;
                } else {
                    self.exts.insert(ek.to_string(), 1);
                }
                if !el.is_empty() {
                    if let Some(v) = self.ext_items.get_mut(el) {
                        if v.last().copied().is_none_or(|last| last < pos_u32) {
                            v.push(pos_u32);
                        } else if let Err(ins) = v.binary_search(&pos_u32) {
                            v.insert(ins, pos_u32);
                        }
                    } else {
                        self.ext_items.insert(el.to_string(), vec![pos_u32]);
                    }
                }
            } else {
                if let Some(c) = self.exts.get_mut(ek) {
                    if *c <= 1 {
                        self.exts.remove(ek);
                    } else {
                        *c -= 1;
                    }
                }
                if !el.is_empty() {
                    let empty_e = if let Some(v) = self.ext_items.get_mut(el) {
                        if let Ok(i) = v.binary_search(&pos_u32) {
                            v.remove(i);
                        }
                        v.is_empty()
                    } else {
                        false
                    };
                    if empty_e {
                        self.ext_items.remove(el);
                    }
                }
            }
        }
    }

    #[inline]
    fn compute_color_key(m: &ItemRecord) -> u32 {
        match m.first_palette_color.or_else(|| m.palettes.first().map(|p| p.0)) {
            Some(rgb) => trove_types::color_sort_key(rgb),
            None => u32::MAX,
        }
    }

    fn sync_pos_aux(&mut self, pos: usize) {
        let n = self.records.len();
        if self.color_keys.len() < n {
            self.color_keys.resize(n, u32::MAX);
        }
        let m = &self.records[pos];
        self.color_keys[pos] = Self::compute_color_key(m);
    }

    pub fn reindex(&mut self) {
        self.reindex_inner(false);
    }

    fn reindex_inner(&mut self, reuse_id_to_idx: bool) {
        self.all_indices.clear();
        self.all_indices.shrink_to_fit();
        if !reuse_id_to_idx {
            self.id_to_idx.clear();
        }
        self.folder_items.clear();
        self.tag_counts.clear();
        self.tag_names.clear();
        self.tag_items.clear();
        self.exts.clear();
        self.ext_items.clear();
        for dv in &mut self.domain_items {
            dv.clear();
        }
        self.repr_counts = [0; 4];
        self.deleted_set_idx.clear();
        self.untagged_set.clear();
        self.unfiled_set.clear();
        self.missing_ids.clear();

        let n = self.records.len();
        if !reuse_id_to_idx {
            self.id_to_idx.reserve(n);
        }
        self.color_keys.resize(n, u32::MAX);

        self.alive_count = 0;
        self.alive_bytes = 0;
        self.missing_alive_count = 0;
        self.star_counts = [0; 6];
        self.no_thumb_file = 0;
        self.no_thumb_flagged = 0;
        self.no_thumb_unmarked = 0;
        self.hashkey_leak = 0;
        self.with_original = 0;

        if n < 2000 {
            for pos in 0..n {
                self.records[pos].order_pos = pos;
                if !reuse_id_to_idx {
                    let id = self.records[pos].id.clone();
                    self.id_to_idx.insert(id, pos);
                }
                self.sync_pos_aux(pos);
                self.index_delta(pos, 1);
            }
        } else {
            // Unified 2-pass bulk reindex for 2k–500k libraries:
            // `>= 10k` shards disjoint `&[ItemRecord]` chunks across Rayon workers and concatenates
            // sorted per-shard `Vec<u32>` posting lists; `2k..10k` uses one shard moved straight into `self`.
            if !reuse_id_to_idx {
                for (pos, rec) in self.records.iter().enumerate() {
                    self.id_to_idx.insert(rec.id.clone(), pos);
                }
            }
            for (pos, rec) in self.records.iter_mut().enumerate() {
                rec.order_pos = pos;
            }

            #[derive(Default)]
            struct ReindexShard {
                color_keys: Vec<u32>,
                alive_count: usize,
                alive_bytes: u64,
                missing_alive_count: usize,
                star_counts: [usize; 6],
                no_thumb_file: usize,
                no_thumb_flagged: usize,
                no_thumb_unmarked: usize,
                hashkey_leak: usize,
                with_original: usize,
                missing_ids: Vec<String>,
                deleted: Vec<usize>,
                unfiled: Vec<usize>,
                untagged: Vec<usize>,
                folder_vecs: HashMap<String, Vec<u32>>,
                tag_counts: HashMap<String, usize>,
                tag_names: HashMap<String, String>,
                tag_vecs: HashMap<String, Vec<u32>>,
                exts: HashMap<String, usize>,
                ext_vecs: HashMap<String, Vec<u32>>,
                domain_vecs: [Vec<u32>; 9],
                repr_counts: [usize; 4],
            }

            impl ReindexShard {
                fn with_len(len: usize) -> Self {
                    Self {
                        color_keys: Vec::with_capacity(len),
                        folder_vecs: HashMap::with_capacity(32),
                        tag_counts: HashMap::with_capacity(64),
                        tag_names: HashMap::with_capacity(64),
                        tag_vecs: HashMap::with_capacity(64),
                        exts: HashMap::with_capacity(16),
                        ext_vecs: HashMap::with_capacity(16),
                        ..Default::default()
                    }
                }

                #[inline]
                fn push_pos(
                    map: &mut HashMap<String, Vec<u32>>,
                    key: &str,
                    init_cap: usize,
                    pos_u32: u32,
                ) {
                    if let Some(v) = map.get_mut(key) {
                        v.push(pos_u32);
                    } else {
                        let mut v = Vec::with_capacity(init_cap);
                        v.push(pos_u32);
                        map.insert(key.to_string(), v);
                    }
                }

                #[inline]
                fn push_record(&mut self, pos: usize, m: &ItemRecord) {
                    let pos_u32 = pos as u32;
                    self.color_keys.push(Library::compute_color_key(m));
                    let has_orig = m.original.is_some();
                    let has_ext = !m.ext.is_empty();
                    if has_orig {
                        self.with_original += 1;
                    } else if has_ext && !m.is_virtual() {
                        self.missing_ids.push(m.id.clone());
                    }
                    if m.thumb.is_none() {
                        self.no_thumb_file += 1;
                        if m.no_thumbnail {
                            self.no_thumb_flagged += 1;
                        } else {
                            self.no_thumb_unmarked += 1;
                        }
                    }
                    if m.has_hashkey_leak {
                        self.hashkey_leak += 1;
                    }
                    if m.is_deleted {
                        self.deleted.push(pos);
                        return;
                    }
                    self.alive_count += 1;
                    self.alive_bytes =
                        self.alive_bytes.saturating_add(m.size.unwrap_or(0).max(0) as u64);
                    if !has_orig && has_ext && !m.is_virtual() {
                        self.missing_alive_count += 1;
                    }
                    self.star_counts[m.star.unwrap_or(0).clamp(0, 5) as usize] += 1;
                    self.domain_vecs[(m.effective_domain() as usize).min(8)].push(pos_u32);
                    self.repr_counts[(m.effective_representation() as usize).min(3)] += 1;

                    if m.folders.is_empty() {
                        self.unfiled.push(pos);
                    } else if m.folders.len() == 1 {
                        let fid = &m.folders[0];
                        if valid_id(fid) {
                            Self::push_pos(&mut self.folder_vecs, fid.as_str(), 64, pos_u32);
                        }
                    } else {
                        let mut seen_f = HashSet::with_capacity(m.folders.len());
                        for fid in &m.folders {
                            if valid_id(fid) && seen_f.insert(fid.as_str()) {
                                Self::push_pos(&mut self.folder_vecs, fid.as_str(), 64, pos_u32);
                            }
                        }
                    }

                    if m.tags.is_empty() {
                        self.untagged.push(pos);
                    } else {
                        let use_linear = m.tags.len() <= 4;
                        let mut seen_t: HashSet<Cow<'_, str>> = if use_linear {
                            HashSet::new()
                        } else {
                            HashSet::with_capacity(m.tags.len())
                        };
                        for (idx_t, t) in m.tags.iter().enumerate() {
                            let tl = to_lower_cow(t);
                            if use_linear {
                                if m.tags[..idx_t]
                                    .iter()
                                    .any(|prev| to_lower_cow(prev).as_ref() == tl.as_ref())
                                {
                                    continue;
                                }
                            } else if !seen_t.insert(tl.clone()) {
                                continue;
                            }
                            if let Some(c) = self.tag_counts.get_mut(t.as_str()) {
                                *c += 1;
                            } else {
                                self.tag_counts.insert(t.clone(), 1);
                            }
                            if let Some(v) = self.tag_vecs.get_mut(tl.as_ref()) {
                                v.push(pos_u32);
                            } else {
                                let tl_owned = tl.into_owned();
                                self.tag_names.insert(tl_owned.clone(), t.clone());
                                let mut v = Vec::with_capacity(64);
                                v.push(pos_u32);
                                self.tag_vecs.insert(tl_owned, v);
                            }
                        }
                    }

                    let ek = if m.ext.is_empty() { "?" } else { m.ext.as_str() };
                    if let Some(c) = self.exts.get_mut(ek) {
                        *c += 1;
                    } else {
                        self.exts.insert(ek.to_string(), 1);
                    }
                    let el = m.ext_lower.as_str();
                    if !el.is_empty() {
                        Self::push_pos(&mut self.ext_vecs, el, 256, pos_u32);
                    }
                }
            }

            let shards: Vec<ReindexShard> = if n >= 10_000 {
                let n_workers = rayon::current_num_threads().clamp(2, 6);
                let chunk_sz = ((n + n_workers - 1) / n_workers).max(2048);
                self.records
                    .par_chunks(chunk_sz)
                    .enumerate()
                    .map(|(chunk_i, slice)| {
                        let base = chunk_i * chunk_sz;
                        let mut sh = ReindexShard::with_len(slice.len());
                        for (local_i, m) in slice.iter().enumerate() {
                            sh.push_record(base + local_i, m);
                        }
                        sh
                    })
                    .collect()
            } else {
                let mut sh = ReindexShard::with_len(n);
                for (pos, m) in self.records.iter().enumerate() {
                    sh.push_record(pos, m);
                }
                vec![sh]
            };

            if shards.len() == 1 {
                let sh = shards.into_iter().next().unwrap();
                self.color_keys = sh.color_keys;
                self.alive_count = sh.alive_count;
                self.alive_bytes = sh.alive_bytes;
                self.missing_alive_count = sh.missing_alive_count;
                self.star_counts = sh.star_counts;
                self.no_thumb_file = sh.no_thumb_file;
                self.no_thumb_flagged = sh.no_thumb_flagged;
                self.no_thumb_unmarked = sh.no_thumb_unmarked;
                self.hashkey_leak = sh.hashkey_leak;
                self.with_original = sh.with_original;
                self.missing_ids.extend(sh.missing_ids);
                self.deleted_set_idx.extend(sh.deleted);
                self.unfiled_set.extend(sh.unfiled);
                self.untagged_set.extend(sh.untagged);
                self.tag_counts = sh.tag_counts;
                self.tag_names = sh.tag_names;
                self.exts = sh.exts;
                self.domain_items = sh.domain_vecs;
                self.repr_counts = sh.repr_counts;
                for (dst, src) in [
                    (&mut self.ext_items, sh.ext_vecs),
                    (&mut self.folder_items, sh.folder_vecs),
                    (&mut self.tag_items, sh.tag_vecs),
                ] {
                    dst.reserve(src.len());
                    for (k, mut v) in src {
                        v.shrink_to_fit();
                        dst.insert(k, v);
                    }
                }
            } else {
                self.color_keys.clear();
                self.color_keys.reserve_exact(n);

                let mut merged_folders: HashMap<String, Vec<Vec<u32>>> = HashMap::new();
                let mut merged_tags: HashMap<String, Vec<Vec<u32>>> = HashMap::new();
                let mut merged_exts: HashMap<String, Vec<Vec<u32>>> = HashMap::new();

                for sh in shards {
                    self.color_keys.extend(sh.color_keys);
                    self.alive_count += sh.alive_count;
                    self.alive_bytes = self.alive_bytes.saturating_add(sh.alive_bytes);
                    self.missing_alive_count += sh.missing_alive_count;
                    for i in 0..6 {
                        self.star_counts[i] += sh.star_counts[i];
                    }
                    self.no_thumb_file += sh.no_thumb_file;
                    self.no_thumb_flagged += sh.no_thumb_flagged;
                    self.no_thumb_unmarked += sh.no_thumb_unmarked;
                    self.hashkey_leak += sh.hashkey_leak;
                    self.with_original += sh.with_original;
                    self.missing_ids.extend(sh.missing_ids);
                    self.deleted_set_idx.extend(sh.deleted);
                    self.unfiled_set.extend(sh.unfiled);
                    self.untagged_set.extend(sh.untagged);

                    for (k, v) in sh.folder_vecs {
                        merged_folders.entry(k).or_default().push(v);
                    }
                    for (k, c) in sh.tag_counts {
                        *self.tag_counts.entry(k).or_insert(0) += c;
                    }
                    for (k, nm) in sh.tag_names {
                        self.tag_names.entry(k).or_insert(nm);
                    }
                    for (k, v) in sh.tag_vecs {
                        merged_tags.entry(k).or_default().push(v);
                    }
                    for (k, c) in sh.exts {
                        *self.exts.entry(k).or_insert(0) += c;
                    }
                    for (k, v) in sh.ext_vecs {
                        merged_exts.entry(k).or_default().push(v);
                    }
                    for i in 0..9 {
                        self.domain_items[i].extend_from_slice(&sh.domain_vecs[i]);
                    }
                    for i in 0..4 {
                        self.repr_counts[i] += sh.repr_counts[i];
                    }
                }

                // Shards are in strictly ascending `base` order -> concatenation yields sorted exact-capacity Vec<u32>.
                fn concat_parts(parts: Vec<Vec<u32>>) -> Vec<u32> {
                    if parts.len() == 1 {
                        let mut v = parts.into_iter().next().unwrap();
                        v.shrink_to_fit();
                        return v;
                    }
                    let total_len: usize = parts.iter().map(Vec::len).sum();
                    let mut v = Vec::with_capacity(total_len);
                    for p in parts {
                        v.extend_from_slice(&p);
                    }
                    v
                }

                for (dst, merged) in [
                    (&mut self.ext_items, merged_exts),
                    (&mut self.folder_items, merged_folders),
                    (&mut self.tag_items, merged_tags),
                ] {
                    dst.reserve(merged.len());
                    for (k, parts) in merged {
                        dst.insert(k, concat_parts(parts));
                    }
                }
            }

            self.deleted_set_idx.shrink_to_fit();
            self.unfiled_set.shrink_to_fit();
            self.untagged_set.shrink_to_fit();
        }

        self.id_to_idx.shrink_to_fit();
        self.records.shrink_to_fit();
        self.color_keys.shrink_to_fit();

        self.default_order_cache = OnceLock::new();
        self.rebuild_folder_caches();
        self.rev += 1;
        self.record_rev_delta(Vec::new(), true);
    }

    /// Compute an item's effective fail-closed privacy bitmask from its own base bitmask and
    /// all containing folders' effective privacy flags (`ai_indexing_allowed`, `mcp_visible`, `cloud_ai_allowed`).
    pub fn calc_privacy_flags(
        base: u8,
        folders: &[String],
        folder_privacy: &HashMap<String, FolderPrivacyFlags>,
    ) -> u8 {
        let mut flags = base;
        for fid in folders {
            if let Some(pf) = folder_privacy.get(fid) {
                if !pf.ai_indexing_allowed {
                    flags |= PRIVACY_NO_AI_INDEX;
                }
                if !pf.mcp_visible {
                    flags |= PRIVACY_NO_MCP;
                }
                if !pf.cloud_ai_allowed {
                    flags |= PRIVACY_NO_CLOUD_AI;
                }
            }
        }
        flags
    }

    pub fn rebuild_folder_caches(&mut self) {
        let mut nodes_map = HashMap::new();
        let mut names_map = HashMap::new();
        let mut name_to_id = HashMap::new();
        let mut flat_list = Vec::new();
        let mut privacy_map: HashMap<String, FolderPrivacyFlags> = HashMap::new();
        let folder_items = &self.folder_items;

        #[allow(clippy::too_many_arguments)]
        fn walk(
            nodes: &[Value],
            depth: usize,
            anc_ai: bool,
            anc_mcp: bool,
            anc_cloud: bool,
            nodes_map: &mut HashMap<String, Value>,
            names_map: &mut HashMap<String, String>,
            name_to_id: &mut HashMap<String, String>,
            flat_list: &mut Vec<FlatFolder>,
            privacy_map: &mut HashMap<String, FolderPrivacyFlags>,
            folder_items: &HashMap<String, Vec<u32>>,
        ) -> HashSet<usize> {
            let mut union_ids = HashSet::new();
            for n in nodes {
                let fid = n.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let name = n.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let source = n
                    .get("source")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or("virtual")
                    .to_string();
                let fs_rel_dir = n
                    .get("fsRelDir")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let own_ai = n
                    .get("aiIndexingAllowed")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let own_mcp = n
                    .get("mcpVisible")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let own_cloud = n
                    .get("cloudAiAllowed")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                // Fail-closed downward inheritance: any ancestor restriction overrides descendants.
                let eff_ai = anc_ai && own_ai;
                let eff_mcp = anc_mcp && own_mcp;
                let eff_cloud = anc_cloud && own_cloud;

                if !fid.is_empty() {
                    nodes_map.insert(fid.clone(), n.clone());
                    names_map.insert(fid.clone(), name.clone());
                    privacy_map.insert(
                        fid.clone(),
                        FolderPrivacyFlags {
                            ai_indexing_allowed: eff_ai,
                            mcp_visible: eff_mcp,
                            cloud_ai_allowed: eff_cloud,
                        },
                    );
                    let low = name.to_lowercase();
                    if !low.is_empty() {
                        name_to_id.entry(low).or_insert_with(|| fid.clone());
                    }
                }
                let own_slice = folder_items.get(&fid).map(Vec::as_slice);
                let own_len = own_slice.map(|s| s.len()).unwrap_or(0);
                let slot = flat_list.len();
                flat_list.push(FlatFolder {
                    id: fid.clone(),
                    name,
                    depth,
                    count: own_len,
                    own: own_len,
                    source,
                    fs_rel_dir,
                });
                let children = n
                    .get("children")
                    .and_then(|v| v.as_array())
                    .filter(|ch| !ch.is_empty());
                if let Some(ch) = children {
                    let mut sub_ids: HashSet<usize> = own_slice
                        .map(|s| s.iter().map(|&i| i as usize).collect())
                        .unwrap_or_default();
                    let cids = walk(
                        ch,
                        depth + 1,
                        eff_ai,
                        eff_mcp,
                        eff_cloud,
                        nodes_map,
                        names_map,
                        name_to_id,
                        flat_list,
                        privacy_map,
                        folder_items,
                    );
                    sub_ids.extend(cids);
                    flat_list[slot].count = sub_ids.len();
                    if depth > 0 {
                        union_ids.extend(sub_ids);
                    }
                } else if depth > 0 {
                    if let Some(os) = own_slice {
                        union_ids.extend(os.iter().map(|&i| i as usize));
                    }
                }
            }
            union_ids
        }

        walk(
            &self.folders,
            0,
            true,
            true,
            true,
            &mut nodes_map,
            &mut names_map,
            &mut name_to_id,
            &mut flat_list,
            &mut privacy_map,
            folder_items,
        );
        self.folder_nodes = nodes_map;
        self.folder_names = names_map;
        self.folder_name_to_id = name_to_id;
        self.flat_folders = flat_list;
        self.folder_privacy = privacy_map;
        if self.vault_folder_ids.is_empty() {
            self.effective_vault_folder_ids.clear();
        } else {
            let mut expanded = HashSet::with_capacity(self.vault_folder_ids.len());
            for fid in &self.vault_folder_ids {
                expanded.extend(self.descendants(fid));
            }
            self.effective_vault_folder_ids = expanded;
        }

        // Propagate fail-closed folder privacy onto every asset across multi-folder membership.
        // Fast path: when no folder restricts AI/MCP/Cloud visibility, skip all per-item HashMap lookups!
        let any_restricted = self
            .folder_privacy
            .values()
            .any(|p| !p.ai_indexing_allowed || !p.mcp_visible || !p.cloud_ai_allowed);
        if !any_restricted {
            for rec in &mut self.records {
                if rec.privacy_flags != rec.base_privacy_flags {
                    rec.privacy_flags = rec.base_privacy_flags;
                    rec.brief_json_cache = OnceLock::new();
                }
            }
        } else {
            for rec in &mut self.records {
                let next = Self::calc_privacy_flags(
                    rec.base_privacy_flags,
                    &rec.folders,
                    &self.folder_privacy,
                );
                if rec.privacy_flags != next {
                    rec.privacy_flags = next;
                    rec.brief_json_cache = OnceLock::new();
                }
            }
        }
    }

    #[inline]
    pub fn is_folder_in_vault(&self, fid: &str) -> bool {
        !self.effective_vault_folder_ids.is_empty()
            && self.effective_vault_folder_ids.contains(fid)
    }

    #[inline]
    pub fn is_item_in_vault(&self, rec: &ItemRecord) -> bool {
        !self.effective_vault_folder_ids.is_empty()
            && rec
                .folders
                .iter()
                .any(|fid| self.effective_vault_folder_ids.contains(fid))
    }

    #[inline]
    pub fn is_rec_mcp_hidden(&self, rec: &ItemRecord) -> bool {
        rec.no_mcp() || self.is_item_in_vault(rec)
    }

    #[inline]
    pub fn is_folder_mcp_visible(&self, fid: &str) -> bool {
        !self.is_folder_in_vault(fid)
            && self
                .folder_privacy
                .get(fid)
                .map(|p| p.mcp_visible)
                .unwrap_or(true)
    }

    #[inline]
    pub fn is_folder_ai_allowed(&self, fid: &str) -> bool {
        self.folder_privacy
            .get(fid)
            .map(|p| p.ai_indexing_allowed)
            .unwrap_or(true)
    }

    #[inline]
    pub fn is_item_mcp_visible(&self, idx: usize) -> bool {
        self.records
            .get(idx)
            .is_some_and(|r| !self.is_rec_mcp_hidden(r))
    }

    /// Return a cloned folder tree strictly pruned of any `mcp_visible = 0` or private vault folder and its subtree.
    pub fn mcp_visible_folders_tree(&self) -> Vec<Value> {
        fn prune(
            nodes: &[Value],
            privacy: &HashMap<String, FolderPrivacyFlags>,
            vault_ids: &HashSet<String>,
        ) -> Vec<Value> {
            let mut out = Vec::new();
            for n in nodes {
                let fid = n.get("id").and_then(|v| v.as_str()).unwrap_or("");
                if !fid.is_empty()
                    && (vault_ids.contains(fid)
                        || privacy.get(fid).is_some_and(|p| !p.mcp_visible))
                {
                    continue;
                }
                let mut cloned = n.clone();
                if let Some(obj) = cloned.as_object_mut() {
                    if let Some(ch) = obj.get("children").and_then(|v| v.as_array()) {
                        let next_ch = prune(ch, privacy, vault_ids);
                        obj.insert("children".into(), Value::Array(next_ch));
                    }
                }
                out.push(cloned);
            }
            out
        }
        prune(
            &self.folders,
            &self.folder_privacy,
            &self.effective_vault_folder_ids,
        )
    }

    /// Compute flat folder list strictly excluding `mcp_visible = 0` folders and counting only
    /// MCP-visible alive items (zero information leakage even via ancestor counts).
    pub fn mcp_visible_flat_folders(&self) -> Vec<FlatFolder> {
        let tree = self.mcp_visible_folders_tree();
        let mut flat = Vec::new();

        fn walk_mcp(
            nodes: &[Value],
            depth: usize,
            lib: &Library,
            flat: &mut Vec<FlatFolder>,
        ) -> HashSet<usize> {
            let mut union_ids = HashSet::new();
            for n in nodes {
                let fid = n.get("id").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let name = n.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string();
                let source = n
                    .get("source")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or("virtual")
                    .to_string();
                let fs_rel_dir = n
                    .get("fsRelDir")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let own_ids: HashSet<usize> = lib
                    .folder_items
                    .get(&fid)
                    .map(|s| {
                        s.iter()
                            .map(|&i| i as usize)
                            .filter(|&i| lib.records.get(i).is_some_and(|r| !lib.is_rec_mcp_hidden(r)))
                            .collect()
                    })
                    .unwrap_or_default();
                let slot = flat.len();
                flat.push(FlatFolder {
                    id: fid,
                    name,
                    depth,
                    count: 0,
                    own: own_ids.len(),
                    source,
                    fs_rel_dir,
                });
                let mut sub = own_ids;
                if let Some(ch) = n.get("children").and_then(|v| v.as_array()) {
                    if !ch.is_empty() {
                        sub.extend(walk_mcp(ch, depth + 1, lib, flat));
                    }
                }
                flat[slot].count = sub.len();
                union_ids.extend(sub);
            }
            union_ids
        }

        walk_mcp(&tree, 0, self, &mut flat);
        flat
    }

    /// Compute `(visible_tags_json, visible_tag_counts)` strictly over MCP-visible alive items.
    pub fn mcp_tags_summary(&self) -> (Vec<Value>, HashMap<String, usize>) {
        let mut counts_by_low: HashMap<String, (String, usize)> = HashMap::new();
        for m in &self.records {
            if m.is_deleted || self.is_rec_mcp_hidden(m) {
                continue;
            }
            let mut seen: HashSet<Cow<'_, str>> = HashSet::new();
            for t in &m.tags {
                let tl = to_lower_cow(t);
                if seen.insert(tl.clone()) {
                    let e = counts_by_low
                        .entry(tl.into_owned())
                        .or_insert_with(|| (t.clone(), 0));
                    e.1 += 1;
                }
            }
        }
        let mut raw_counts = HashMap::with_capacity(counts_by_low.len());
        let mut out: Vec<(String, usize)> = Vec::with_capacity(counts_by_low.len());
        for (_, (name, cnt)) in counts_by_low {
            raw_counts.insert(name.clone(), cnt);
            out.push((name, cnt));
        }
        out.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        let rows = out
            .into_iter()
            .map(|(n, c)| json!({"name": n, "count": c}))
            .collect();
        (rows, raw_counts)
    }

    /// Compute extension distribution strictly over MCP-visible alive items.
    pub fn mcp_exts_counts(&self) -> HashMap<String, usize> {
        let mut out: HashMap<String, usize> = HashMap::new();
        for m in &self.records {
            if m.is_deleted || self.is_rec_mcp_hidden(m) {
                continue;
            }
            let ek = if m.ext.is_empty() { "?" } else { m.ext.as_str() };
            *out.entry(ek.to_string()).or_insert(0) += 1;
        }
        out
    }

    /// Format non-zero domain and representation count buckets into canonical JSON rows
    /// (`{"code", "key", "label", "count"}`), skipping `AssetDomain::Unknown`.
    pub fn domain_rep_counts_json(
        dom_counts: &[usize],
        rep_counts: &[usize],
    ) -> (Vec<Value>, Vec<Value>) {
        use trove_types::{
            AssetDomain, AssetRepresentation, ASSET_DOMAIN_ORDER, ASSET_REPRESENTATION_COUNT,
        };
        let domains = ASSET_DOMAIN_ORDER
            .iter()
            .copied()
            .filter(|&d| d != AssetDomain::Unknown)
            .filter_map(|d| {
                let c = dom_counts.get(d as usize).copied().unwrap_or(0);
                (c > 0).then(|| json!({"code": d as u8, "key": d.key(), "label": d.label_zh(), "count": c}))
            })
            .collect();
        let reps = (0..ASSET_REPRESENTATION_COUNT)
            .filter_map(|i| {
                let c = rep_counts.get(i).copied().unwrap_or(0);
                if c > 0 {
                    let r = AssetRepresentation::from_u8(i as u8);
                    Some(json!({"code": r as u8, "key": r.key(), "label": r.label_zh(), "count": c}))
                } else {
                    None
                }
            })
            .collect();
        (domains, reps)
    }

    /// Compute non-zero alive `(domain_counts, representation_counts)` JSON summaries,
    /// optionally filtering out MCP-hidden items.
    pub fn domain_rep_counts(&self, mcp_context: bool) -> (Vec<Value>, Vec<Value>) {
        use trove_types::{ASSET_DOMAIN_COUNT, ASSET_REPRESENTATION_COUNT};
        let mut dom = [0usize; ASSET_DOMAIN_COUNT];
        let mut rep = [0usize; ASSET_REPRESENTATION_COUNT];
        for m in &self.records {
            if m.is_deleted || (mcp_context && self.is_rec_mcp_hidden(m)) {
                continue;
            }
            let (d, r) = trove_types::unpack_domain_repr(m.domain_repr);
            if (d as usize) < dom.len() {
                dom[d as usize] += 1;
            }
            if (r as usize) < rep.len() {
                rep[r as usize] += 1;
            }
        }
        Self::domain_rep_counts_json(&dom, &rep)
    }

    /// Compute `(total_visible_items, alive_visible_items, missing_alive_visible_items)`.
    pub fn mcp_item_counts(&self) -> (usize, usize, usize) {
        let mut total = 0usize;
        let mut alive = 0usize;
        let mut missing_alive = 0usize;
        for m in &self.records {
            if self.is_rec_mcp_hidden(m) {
                continue;
            }
            total += 1;
            if !m.is_deleted {
                alive += 1;
                if m.original.is_none() && !m.ext.is_empty() {
                    missing_alive += 1;
                }
            }
        }
        (total, alive, missing_alive)
    }

    /// Compute `SummaryStats` strictly excluding `PRIVACY_NO_MCP` items & hidden/vault folders.
    pub fn mcp_summary_stats(&self) -> SummaryStats {
        let mut items = 0usize;
        let mut deleted = 0usize;
        let mut no_thumb_file = 0usize;
        let mut no_thumb_flagged = 0usize;
        let mut no_thumb_unmarked = 0usize;
        let mut hashkey_leak = 0usize;
        let mut with_original = 0usize;
        for m in &self.records {
            if self.is_rec_mcp_hidden(m) {
                continue;
            }
            items += 1;
            if m.is_deleted {
                deleted += 1;
            }
            if m.original.is_some() {
                with_original += 1;
            }
            if m.thumb.is_none() {
                no_thumb_file += 1;
                if m.no_thumbnail {
                    no_thumb_flagged += 1;
                } else {
                    no_thumb_unmarked += 1;
                }
            }
            if m.has_hashkey_leak {
                hashkey_leak += 1;
            }
        }
        let (_, tag_counts) = self.mcp_tags_summary();
        let folders = self.mcp_visible_flat_folders().len();
        SummaryStats {
            path: self.path.to_string_lossy().into_owned(),
            name: self.name.clone(),
            items,
            deleted,
            no_thumb_file,
            no_thumb_flagged,
            no_thumb_unmarked,
            hashkey_leak,
            with_original,
            distinct_tags: tag_counts.len(),
            folders,
            corrupt: self.corrupt.iter().take(5).cloned().collect(),
        }
    }

    pub fn descendants(&self, fid: &str) -> HashSet<String> {
        let mut ids = HashSet::new();
        ids.insert(fid.to_string());
        let mut stack = vec![fid.to_string()];
        while let Some(cur) = stack.pop() {
            let Some(node) = self.folder_nodes.get(&cur) else {
                continue;
            };
            if let Some(ch) = node.get("children").and_then(|v| v.as_array()) {
                for c in ch {
                    if let Some(cid) = c.get("id").and_then(|v| v.as_str()) {
                        if ids.insert(cid.to_string()) {
                            stack.push(cid.to_string());
                        }
                    }
                }
            }
        }
        ids
    }

    pub fn folder_scope(&self, raw: &str) -> HashSet<String> {
        let r = raw.trim();
        if r.is_empty() {
            return HashSet::new();
        }
        if self.folder_nodes.contains_key(r) {
            return self.descendants(r);
        }
        if let Some(fid) = self.folder_name_to_id.get(&r.to_lowercase()) {
            return self.descendants(fid);
        }
        HashSet::new()
    }

    pub fn default_alive_indices(&self) -> &[usize] {
        self.default_order_cache.get_or_init(|| {
            let mut alive: Vec<usize> = (0..self.records.len())
                .filter(|&i| !self.records[i].is_deleted)
                .collect();
            alive.sort_by(|&a, &b| {
                cmp_items(&self.records[a], &self.records[b], SortField::Btime, false)
                    .then_with(|| a.cmp(&b))
            });
            alive
        })
    }

    pub fn apply_meta(&mut self, iid: &str, reindex_after: bool) -> bool {
        if self.mode != LibraryMode::EagleLegacy {
            return self.sync_from_store_delta(&[iid.to_string()], false, None) > 0;
        }
        let dir = self.path.join("images").join(format!("{iid}.info"));
        let Ok(mut new_rec) = load_item_record(&dir, iid, None) else {
            return false;
        };
        let (pos, existed, need_folder_rebuild) = if let Some(&idx) = self.id_to_idx.get(iid) {
            new_rec.order_pos = idx;
            new_rec.people = self.records[idx].people.clone();
            let folders_changed = self.records[idx].folders != new_rec.folders
                || self.records[idx].is_deleted != new_rec.is_deleted;
            if reindex_after {
                self.index_delta(idx, -1);
            }
            self.records[idx] = new_rec;
            (idx, true, folders_changed)
        } else {
            let idx = self.records.len();
            new_rec.order_pos = idx;
            self.id_to_idx.insert(iid.to_string(), idx);
            self.records.push(new_rec);
            (idx, false, true)
        };
        self.default_order_cache = OnceLock::new();
        self.sync_pos_aux(pos);
        if reindex_after {
            self.index_delta(pos, 1);
            if !existed || need_folder_rebuild {
                self.rebuild_folder_caches();
            }
        }
        let uid = self.records[pos].item_uid;
        self.rev += 1;
        self.record_rev_delta(vec![(uid, pos as u32)], false);
        true
    }

    /// O(1) swap-remove of a single record at `idx`, keeping all inverted index sets,
    /// `id_to_idx`, and `color_keys` exact without full `reindex()`.
    fn swap_remove_record(&mut self, idx: usize) {
        if idx >= self.records.len() {
            return;
        }
        self.index_delta(idx, -1);
        let removed_id = self.records[idx].id.clone();
        self.id_to_idx.remove(&removed_id);
        self.quality_by_id.remove(&removed_id);
        self.ai_enrichment_by_id.remove(&removed_id);
        self.shadow_tags_by_id.remove(&removed_id);
        self.rev_links_by_id.remove(&removed_id);
        self.c2pa_by_id.remove(&removed_id);
        let last = self.records.len() - 1;
        if idx != last {
            self.index_delta(last, -1);
            self.records.swap_remove(idx);
            self.records[idx].order_pos = idx;
            if idx < self.color_keys.len() {
                self.color_keys.swap_remove(idx);
            }
            let moved_id = self.records[idx].id.clone();
            self.id_to_idx.insert(moved_id, idx);
            self.index_delta(idx, 1);
        } else {
            self.records.pop();
            if self.color_keys.len() > self.records.len() {
                self.color_keys.pop();
            }
        }
    }

    /// Unbounded exact O(K) incremental delta sync supporting inserts, updates, permanent
    /// deletions, metadata refresh (folders/tags/smartFolders/tagGroups/savedFilters/privacy),
    /// and Undo/Redo history updates — rebuilding folder caches at most once, ZERO cold reloads.
    pub fn apply_delta_batch(&mut self, delta: LibraryDeltaBatch) -> usize {
        if delta.meta_changed {
            if self.mode == LibraryMode::EagleLegacy {
                self.load_meta_fields();
            } else {
                self.refresh_store_meta_fields();
            }
        }
        if let Some(hist) = delta.history {
            self.history_state = hist;
        }

        let mut applied = 0usize;
        let mut need_folder_rebuild = delta.meta_changed;
        let mut changed_pairs: Vec<(u64, u32)> =
            Vec::with_capacity(delta.upserted.len() + delta.deleted_ids.len() * 2);

        let upsert_id_set: HashSet<String> = if delta.deleted_ids.is_empty() {
            HashSet::new()
        } else {
            delta.upserted.iter().map(|r| r.id.clone()).collect()
        };

        for del_id in &delta.deleted_ids {
            if upsert_id_set.contains(del_id) {
                continue;
            }
            if let Some(&idx) = self.id_to_idx.get(del_id) {
                changed_pairs.push((self.records[idx].item_uid, u32::MAX));
                if !self.records[idx].folders.is_empty() {
                    need_folder_rebuild = true;
                }
                self.swap_remove_record(idx);
                if idx < self.records.len() {
                    changed_pairs.push((self.records[idx].item_uid, idx as u32));
                }
                applied += 1;
            }
        }

        if !delta.upserted.is_empty() {
            self.color_keys.reserve(delta.upserted.len());
        }

        for mut new_rec in delta.upserted {
            let iid = new_rec.id.clone();
            let uid = new_rec.item_uid;
            new_rec.privacy_flags = Self::calc_privacy_flags(
                new_rec.base_privacy_flags,
                &new_rec.folders,
                &self.folder_privacy,
            );
            let (pos, skip_folders, skip_tags, skip_ext) = if let Some(&idx) = self.id_to_idx.get(&iid) {
                new_rec.order_pos = idx;
                if new_rec.people.is_empty() && !self.records[idx].people.is_empty() {
                    new_rec.people = self.records[idx].people.clone();
                }
                let same_alive = self.records[idx].is_deleted == new_rec.is_deleted;
                let folders_same = same_alive && self.records[idx].folders == new_rec.folders;
                let tags_same = same_alive && self.records[idx].tags == new_rec.tags;
                let ext_same = same_alive
                    && self.records[idx].ext == new_rec.ext
                    && self.records[idx].ext_lower == new_rec.ext_lower;
                if !folders_same {
                    need_folder_rebuild = true;
                }
                self.index_delta_ex(idx, -1, folders_same, tags_same, ext_same);
                self.records[idx] = new_rec;
                (idx, folders_same, tags_same, ext_same)
            } else {
                let idx = self.records.len();
                new_rec.order_pos = idx;
                if !new_rec.folders.is_empty() {
                    need_folder_rebuild = true;
                }
                self.id_to_idx.insert(iid, idx);
                self.records.push(new_rec);
                (idx, false, false, false)
            };
            changed_pairs.push((uid, pos as u32));
            self.sync_pos_aux(pos);
            self.index_delta_ex(pos, 1, skip_folders, skip_tags, skip_ext);
            applied += 1;
        }

        if applied > 0 || delta.meta_changed {
            if need_folder_rebuild {
                self.rebuild_folder_caches();
            }
            self.default_order_cache = OnceLock::new();
            self.rev += 1;
            self.record_rev_delta(changed_pairs, delta.meta_changed);
        }
        applied
    }

    /// Incrementally synchronize touched assets and/or library metadata directly from the
    /// open `trove-store` connection in O(K) with ZERO cold reload and ZERO `>32` cap.
    pub fn sync_from_store_delta(
        &mut self,
        touched_asset_ids: &[String],
        meta_changed: bool,
        history: Option<HistoryState>,
    ) -> usize {
        if self.mode == LibraryMode::EagleLegacy {
            let recs = if touched_asset_ids.is_empty() {
                Vec::new()
            } else {
                Self::load_records_from_disk(&self.path, touched_asset_ids)
            };
            return self.apply_delta_batch(LibraryDeltaBatch {
                upserted: recs,
                deleted_ids: Vec::new(),
                meta_changed,
                history,
            });
        }

        let (
            deltas,
            missing_ids,
            v2_exts,
            bm_map,
            ws_map,
            qual_map,
            ai_enr_map,
            shadow_map,
            rev_link_map,
            fresh_history,
            store_sync_safe,
            store_xmp_mode,
            store_has_cold_text,
        ): (
            Vec<AssetDeltaProjection>,
            Vec<String>,
            HashMap<String, AssetV2ExtRow>,
            HashMap<String, (u16, String)>,
            HashMap<String, Option<WatchStat>>,
            HashMap<String, AssetQualityRow>,
            HashMap<String, AssetAiEnrichmentRow>,
            HashMap<String, Vec<String>>,
            HashMap<String, RevLinkSummary>,
            Option<HistoryState>,
            bool,
            XmpMode,
            bool,
        ) = {
            let Some(ref mtx) = self.store else {
                return 0;
            };
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            let (present, missing) = if touched_asset_ids.is_empty() {
                (Vec::new(), Vec::new())
            } else {
                guard
                    .load_asset_deltas_by_ids(touched_asset_ids)
                    .unwrap_or_default()
            };
            let mut v2_map = HashMap::new();
            let mut bm_summaries: HashMap<String, (u16, String)> = HashMap::new();
            let mut ws_updates: HashMap<String, Option<WatchStat>> = HashMap::new();
            let mut qual_updates: HashMap<String, AssetQualityRow> = HashMap::new();
            let mut ai_enr_updates: HashMap<String, AssetAiEnrichmentRow> = HashMap::new();
            let mut shadow_updates: HashMap<String, Vec<String>> = HashMap::new();
            let mut rev_link_updates: HashMap<String, RevLinkSummary> = HashMap::new();
            if !present.is_empty() {
                let present_ids: Vec<String> = present.iter().map(|d| d.asset.id.clone()).collect();
                qual_updates = guard
                    .load_asset_quality_by_ids(&present_ids)
                    .unwrap_or_default();
                ai_enr_updates = guard
                    .load_asset_ai_enrichment_by_ids(&present_ids)
                    .unwrap_or_default();
                shadow_updates = guard
                    .load_shadow_tags_by_ids(&present_ids)
                    .unwrap_or_default();
                rev_link_updates = guard
                    .load_rev_link_summaries_by_ids(&present_ids)
                    .unwrap_or_default();
                if let Ok(mut stmt) = guard.conn().prepare(
                    "SELECT rotation_deg, focal_x, focal_y, media_flags, frame_count, \
                            raw_preview_offset, raw_preview_len, color_profile, xmp_mtime_ns \
                     FROM assets WHERE id = ?1",
                ) {
                    for d in &present {
                        if let Ok(ext_row) = stmt.query_row([d.asset.id.as_str()], |r| {
                            Ok(AssetV2ExtRow {
                                rotation_deg: r.get::<_, Option<i64>>(0)?.unwrap_or(0),
                                focal_x: r.get(1)?,
                                focal_y: r.get(2)?,
                                media_flags: r.get::<_, Option<i64>>(3)?.unwrap_or(0).max(0) as u32,
                                frame_count: r.get::<_, Option<i64>>(4)?.unwrap_or(1).max(1) as u32,
                                raw_preview_offset: r.get(5)?,
                                raw_preview_len: r.get(6)?,
                                color_profile: r.get(7)?,
                                xmp_mtime_ns: r.get::<_, Option<i64>>(8)?.unwrap_or(0),
                            })
                        }) {
                            v2_map.insert(d.asset.id.clone(), ext_row);
                        }
                    }
                }
                for d in &present {
                    if let Ok(Some(val)) = guard.load_video_bookmarks_for_asset(&d.asset.id) {
                        let summary = Self::extract_video_bookmark_summary(&val);
                        if summary.0 > 0 || !summary.1.is_empty() {
                            bm_summaries.insert(d.asset.id.clone(), summary);
                        }
                    }
                    if let Ok(ws_opt) = guard.load_watch_stat_for_asset(&d.asset.id) {
                        ws_updates.insert(d.asset.id.clone(), ws_opt);
                    }
                }
            }
            let h = history.or_else(|| guard.history_state().ok());
            let has_cold = if self.has_cold_text_content {
                true
            } else {
                guard.has_any_text_content().unwrap_or(false)
            };
            (
                present,
                missing,
                v2_map,
                bm_summaries,
                ws_updates,
                qual_updates,
                ai_enr_updates,
                shadow_updates,
                rev_link_updates,
                h,
                guard.is_sync_safe_mode(),
                guard.xmp_mode(),
                has_cold,
            )
        };
        self.sync_safe_mode = store_sync_safe;
        self.xmp_mode = store_xmp_mode;
        self.has_cold_text_content = store_has_cold_text;

        let media_root = self.path.join("media");
        let cat_path = self.catalog_path.as_deref();
        let ip_roots = if self.in_place_roots.is_empty() {
            None
        } else {
            Some(&self.in_place_roots)
        };
        let mut upserted = Vec::with_capacity(deltas.len());
        for d in deltas {
            if let Some(txt) = d.ocr_text {
                self.ocr_by_id.insert(d.asset.id.clone(), txt);
            } else {
                self.ocr_by_id.remove(&d.asset.id);
            }
            let exif = d
                .exif
                .as_ref()
                .and_then(ExifSummary::from_store_row)
                .or_else(|| {
                    self.id_to_idx
                        .get(&d.asset.id)
                        .and_then(|&idx| self.records.get(idx))
                        .and_then(|r| r.exif.clone())
                });
            let ai_meta = d
                .ai_meta
                .as_ref()
                .and_then(AiMetaSummary::from_store_summary)
                .or_else(|| {
                    self.id_to_idx
                        .get(&d.asset.id)
                        .and_then(|&idx| self.records.get(idx))
                        .and_then(|r| r.ai_meta.clone())
                });
            let mut rec = ItemRecord::from_store_row_ex(
                0,
                &self.path,
                &media_root,
                cat_path,
                ip_roots,
                &d.asset,
                d.folder_ids,
                d.tags,
                d.people,
                exif,
                ai_meta,
            );
            if let Some(ext_row) = v2_exts.get(&d.asset.id) {
                rec.apply_v2_ext(ext_row);
            }
            if let Some(ref v3_row) = d.v3_ext {
                rec.apply_v3_ext(v3_row);
            }
            if let Some(ref dm_row) = d.domain_meta {
                rec.domain_meta = DomainMetaSummary::from_store_row(dm_row);
                if let Some(nfo_txt) = crate::nfo_probe::extract_nfo_search_text_from_meta_json(
                    dm_row.meta_json.as_deref(),
                ) {
                    self.nfo_text_by_id.insert(d.asset.id.clone(), nfo_txt);
                } else {
                    self.nfo_text_by_id.remove(&d.asset.id);
                }
                if let Some(c2pa) = extract_c2pa_summary_from_meta_json(dm_row.meta_json.as_deref()) {
                    self.c2pa_by_id.insert(d.asset.id.clone(), c2pa);
                } else if (rec.effective_traits() & trove_types::trait_bits::HAS_C2PA) != 0 {
                    self.c2pa_by_id.insert(
                        d.asset.id.clone(),
                        C2paSummary {
                            digital_source_type: "unknown".to_string(),
                            issuer: None,
                        },
                    );
                } else {
                    self.c2pa_by_id.remove(&d.asset.id);
                }
            } else {
                self.nfo_text_by_id.remove(&d.asset.id);
                if (rec.effective_traits() & trove_types::trait_bits::HAS_C2PA) != 0 {
                    self.c2pa_by_id.insert(
                        d.asset.id.clone(),
                        C2paSummary {
                            digital_source_type: "unknown".to_string(),
                            issuer: None,
                        },
                    );
                } else {
                    self.c2pa_by_id.remove(&d.asset.id);
                }
            }
            if let Some(q) = qual_map.get(&d.asset.id) {
                self.quality_by_id.insert(d.asset.id.clone(), *q);
            } else {
                self.quality_by_id.remove(&d.asset.id);
            }
            if let Some(ae) = ai_enr_map.get(&d.asset.id) {
                self.ai_enrichment_by_id.insert(d.asset.id.clone(), ae.clone());
            } else {
                self.ai_enrichment_by_id.remove(&d.asset.id);
            }
            if let Some(stags) = shadow_map.get(&d.asset.id) {
                if stags.is_empty() {
                    self.shadow_tags_by_id.remove(&d.asset.id);
                } else {
                    self.shadow_tags_by_id.insert(d.asset.id.clone(), stags.clone());
                }
            } else {
                self.shadow_tags_by_id.remove(&d.asset.id);
            }
            if let Some(rl) = rev_link_map.get(&d.asset.id) {
                if rl.rev_count == 0 && rl.link_count == 0 {
                    self.rev_links_by_id.remove(&d.asset.id);
                } else {
                    self.rev_links_by_id.insert(d.asset.id.clone(), *rl);
                }
            } else {
                self.rev_links_by_id.remove(&d.asset.id);
            }
            if let Some(ws_opt) = ws_map.get(&d.asset.id) {
                if let Some(ws) = ws_opt {
                    self.watch_stats_by_id.insert(d.asset.id.clone(), *ws);
                } else {
                    self.watch_stats_by_id.remove(&d.asset.id);
                }
            }
            if let Some((bm_count, bm_text)) = bm_map.get(&d.asset.id) {
                if *bm_count > 0 {
                    let dm = rec
                        .domain_meta
                        .get_or_insert_with(|| Box::new(DomainMetaSummary::default()));
                    dm.video_bookmark_count = *bm_count;
                }
                if !bm_text.is_empty() {
                    self.video_bookmark_text_by_id
                        .insert(d.asset.id.clone(), bm_text.clone());
                } else {
                    self.video_bookmark_text_by_id.remove(&d.asset.id);
                }
            } else {
                self.video_bookmark_text_by_id.remove(&d.asset.id);
            }
            if let Some(ptxt) = d.short_payload_text {
                self.payload_text_by_id.insert(d.asset.id.clone(), ptxt);
            } else {
                self.payload_text_by_id.remove(&d.asset.id);
            }
            upserted.push(rec);
        }
        for mid in &missing_ids {
            self.ocr_by_id.remove(mid);
            self.payload_text_by_id.remove(mid);
            self.video_bookmark_text_by_id.remove(mid);
            self.watch_stats_by_id.remove(mid);
            self.nfo_text_by_id.remove(mid);
            self.quality_by_id.remove(mid);
            self.ai_enrichment_by_id.remove(mid);
            self.shadow_tags_by_id.remove(mid);
            self.rev_links_by_id.remove(mid);
            self.c2pa_by_id.remove(mid);
        }

        self.apply_delta_batch(LibraryDeltaBatch {
            upserted,
            deleted_ids: missing_ids,
            meta_changed,
            history: fresh_history,
        })
    }

    /// Incrementally merge a batch of pre-loaded `ItemRecord`s in O(N), rebuilding
    /// folder caches at most once for the entire batch, invalidating `default_order_cache`,
    /// and advancing `rev` by 1.
    pub fn apply_records_batch(&mut self, records: Vec<ItemRecord>, meta_changed: bool) -> usize {
        self.apply_delta_batch(LibraryDeltaBatch {
            upserted: records,
            deleted_ids: Vec::new(),
            meta_changed,
            history: None,
        })
    }

    /// Load a batch of item records from disk (in parallel when large) without holding any lock.
    /// Automatically dispatches to `trove-store` for `.trovelib` packages.
    pub fn load_records_from_disk(lib_path: &Path, ids: &[String]) -> Vec<ItemRecord> {
        if ids.is_empty() {
            return Vec::new();
        }
        if detect_library_mode(lib_path) == Some(LibraryMode::ManagedV1) {
            let Ok(store) = Store::open_managed(lib_path) else {
                return Vec::new();
            };
            let Ok((deltas, _)) = store.load_asset_deltas_by_ids(ids) else {
                return Vec::new();
            };
            let abs = fs::canonicalize(lib_path).unwrap_or_else(|_| lib_path.to_path_buf());
            let media_root = abs.join("media");
            let cat_path = store.db_path().to_path_buf();
            return deltas
                .into_iter()
                .map(|d| {
                    let exif = d.exif.as_ref().and_then(ExifSummary::from_store_row);
                    let ai_meta = d
                        .ai_meta
                        .as_ref()
                        .and_then(AiMetaSummary::from_store_summary);
                    ItemRecord::from_store_row_ex(
                        0,
                        &abs,
                        &media_root,
                        Some(&cat_path),
                        None,
                        &d.asset,
                        d.folder_ids,
                        d.tags,
                        d.people,
                        exif,
                        ai_meta,
                    )
                })
                .collect();
        }
        let images = lib_path.join("images");
        if ids.len() >= 16 {
            ids.par_iter()
                .filter_map(|iid| {
                    let dir = images.join(format!("{iid}.info"));
                    load_item_record(&dir, iid, None).ok()
                })
                .collect()
        } else {
            ids.iter()
                .filter_map(|iid| {
                    let dir = images.join(format!("{iid}.info"));
                    load_item_record(&dir, iid, None).ok()
                })
                .collect()
        }
    }

    pub fn apply_rename(&mut self, iid: &str, new_name: &str) -> bool {
        let Some(&idx) = self.id_to_idx.get(iid) else {
            return false;
        };
        if new_name.is_empty() {
            return false;
        }
        self.index_delta(idx, -1);
        {
            let m = &mut self.records[idx];
            let dir_buf = m
                .dir_path()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| m.dir.clone());
            m.set_name_and_lower(new_name.to_string());
            m.thumb = resolve_child(&dir_buf, &format!("{new_name}_thumbnail.png"), None);
            m.original = if m.ext.is_empty() {
                None
            } else {
                resolve_child(&dir_buf, &format!("{new_name}.{}", m.ext), None).or_else(|| {
                    resolve_child(&dir_buf, &format!("{new_name}.{}", m.ext_lower.as_str()), None)
                })
            };
            m.thumb_max_dim = if let Some(ref tp) = m.thumb {
                let (tw, th) = image_dims_stdlib(tp);
                tw.max(th).min(u16::MAX as u32) as u16
            } else {
                0
            };
            m.thumb_mtime_ns = if let Some(media_path) = m.thumb.as_ref().or(m.original.as_ref()) {
                fs::metadata(media_path)
                    .map(|md| stat_mtime_ns(&md).clamp(0, i64::MAX as i128) as i64)
                    .unwrap_or(0)
            } else {
                0
            };
            m.brief_json_cache = OnceLock::new();
        }
        let uid = self.records[idx].item_uid;
        self.index_delta(idx, 1);
        self.default_order_cache = OnceLock::new();
        self.rev += 1;
        self.record_rev_delta(vec![(uid, idx as u32)], false);
        true
    }

    pub fn drop_items(&mut self, ids: &[String]) -> usize {
        let drop_set: HashSet<&str> = ids.iter().map(String::as_str).collect();
        let before = self.records.len();
        self.records.retain(|r| !drop_set.contains(r.id.as_str()));
        for id in ids {
            self.quality_by_id.remove(id);
            self.ai_enrichment_by_id.remove(id);
            self.shadow_tags_by_id.remove(id);
            self.rev_links_by_id.remove(id);
            self.c2pa_by_id.remove(id);
        }
        let n = before - self.records.len();
        if n > 0 {
            self.reindex();
        }
        n
    }

    pub fn query<'a>(&'a self, params: &QueryParams<'_>) -> (Vec<&'a ItemRecord>, usize) {
        let (rows, total, _) = query_ex(self, params);
        (rows, total)
    }

    pub fn query_ex<'a>(&'a self, params: &QueryParams<'_>) -> (Vec<&'a ItemRecord>, usize, u64) {
        query_ex(self, params)
    }

    pub fn summary_stats(&self) -> SummaryStats {
        SummaryStats {
            path: self.path.to_string_lossy().into_owned(),
            name: self.name.clone(),
            items: self.records.len(),
            deleted: self.deleted_set_idx.len(),
            no_thumb_file: self.no_thumb_file,
            no_thumb_flagged: self.no_thumb_flagged,
            no_thumb_unmarked: self.no_thumb_unmarked,
            hashkey_leak: self.hashkey_leak,
            with_original: self.with_original,
            distinct_tags: self.tag_counts.len(),
            folders: self.flat_folders.len(),
            corrupt: self.corrupt.iter().take(5).cloned().collect(),
        }
    }

    pub fn tags_summary(&self) -> Vec<Value> {
        let mut counts: HashMap<String, (String, usize)> = HashMap::new();
        for (name, &cnt) in &self.tag_counts {
            let k = name.trim().to_lowercase();
            let e = counts.entry(k).or_insert_with(|| (name.clone(), 0));
            e.1 += cnt;
        }
        for ht in &self.tag_history {
            let k = ht.trim().to_lowercase();
            if !k.is_empty() {
                counts.entry(k).or_insert_with(|| (ht.clone(), 0));
            }
        }
        let mut out: Vec<(String, usize)> = counts.into_values().collect();
        out.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
        out.into_iter().map(|(n, c)| json!({"name": n, "count": c})).collect()
    }
}

pub fn normalize_tag_groups(raw: Option<&Value>) -> Vec<Value> {
    let Some(arr) = raw.and_then(|v| v.as_array()) else {
        return Vec::new();
    };
    let mut rows = Vec::new();
    for g in arr {
        let Some(obj) = g.as_object() else { continue };
        let gid = obj.get("id").and_then(|v| v.as_str()).unwrap_or("").trim().to_string();
        if gid.is_empty() {
            continue;
        }
        let mut seen = HashSet::new();
        let mut tags = Vec::new();
        match obj.get("tags") {
            Some(Value::String(s)) => {
                let st = s.trim();
                if !st.is_empty() {
                    tags.push(st.to_string());
                }
            }
            Some(Value::Array(ta)) => {
                for t in ta {
                    if let Some(s) = t.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                        let k = s.to_lowercase();
                        if seen.insert(k) {
                            tags.push(s.to_string());
                        }
                    }
                }
            }
            _ => {}
        }
        let mut row = serde_json::Map::new();
        row.insert("id".into(), Value::String(gid));
        row.insert("name".into(), Value::String(obj.get("name").and_then(|v| v.as_str()).unwrap_or("").to_string()));
        row.insert("tags".into(), Value::Array(tags.into_iter().map(Value::String).collect()));
        for k in ["color", "description"] {
            if let Some(v) = obj.get(k).filter(|v| !v.is_null() && v.as_str() != Some("")) {
                row.insert(k.into(), v.clone());
            }
        }
        rows.push(Value::Object(row));
    }
    rows
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{make_asset_row, make_folder, make_upsert, unique_temp_path};

    #[test]
    fn apply_records_batch_updates_indexes_folders_and_rev_once() {
        let p = unique_temp_path("trove_core_batch", ".library");
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(p.join("images/IT1.info")).unwrap();
        fs::write(
            p.join("metadata.json"),
            r#"{"folders":[{"id":"F1","name":"Alpha","children":[]}],"smartFolders":[],"modificationTime":1000}"#,
        )
        .unwrap();
        fs::write(
            p.join("images/IT1.info/metadata.json"),
            r#"{"id":"IT1","name":"one","ext":"png","size":100,"btime":1000,"tags":["t1"],"folders":["F1"],"star":2}"#,
        )
        .unwrap();
        fs::write(p.join("images/IT1.info/one.png"), b"PNG").unwrap();

        let mut lib = Library::open(&p, None).unwrap();
        lib.records[0].people = vec!["Alice".into()];
        let _ = lib.default_alive_indices();
        let rev0 = lib.rev;

        // Write updated IT1 + 2 new items IT2, IT3 and new folder F2 on disk
        fs::write(
            p.join("metadata.json"),
            r#"{"folders":[{"id":"F1","name":"Alpha","children":[]},{"id":"F2","name":"Beta","children":[]}],"smartFolders":[],"modificationTime":2000}"#,
        )
        .unwrap();
        fs::write(
            p.join("images/IT1.info/metadata.json"),
            r#"{"id":"IT1","name":"one","ext":"png","size":100,"btime":1000,"tags":["t1","t2"],"folders":["F1"],"star":5}"#,
        )
        .unwrap();
        for (id, name, fld, btime) in [("IT2", "two", "F2", 2000), ("IT3", "three", "F2", 3000)] {
            let d = p.join("images").join(format!("{id}.info"));
            fs::create_dir_all(&d).unwrap();
            fs::write(
                d.join("metadata.json"),
                format!(r#"{{"id":"{id}","name":"{name}","ext":"jpg","size":250,"btime":{btime},"tags":["t2"],"folders":["{fld}"],"star":4}}"#),
            )
            .unwrap();
            fs::write(d.join(format!("{name}.jpg")), b"JPG").unwrap();
        }

        let batch = Library::load_records_from_disk(
            &p,
            &["IT1".into(), "IT2".into(), "IT3".into()],
        );
        assert_eq!(batch.len(), 3);
        let applied = lib.apply_records_batch(batch, true);
        assert_eq!(applied, 3);
        assert_eq!(lib.rev, rev0 + 1);
        assert_eq!(lib.records.len(), 3);
        assert_eq!(lib.alive_count, 3);
        assert_eq!(lib.alive_bytes, 600);
        assert_eq!(lib.records[0].people, vec!["Alice".to_string()]);
        assert_eq!(lib.records[0].star, Some(5));
        assert_eq!(lib.tag_counts.get("t2").copied(), Some(3));
        assert_eq!(lib.flat_folders.len(), 2);
        let f2 = lib.flat_folders.iter().find(|f| f.id == "F2").unwrap();
        assert_eq!(f2.count, 2);
        assert_eq!(lib.default_alive_indices().len(), 3);
        // IT3 has highest btime so it must be first in default_alive_indices
        assert_eq!(lib.records[lib.default_alive_indices()[0]].id, "IT3");

        let _ = fs::remove_dir_all(&p);
    }

    #[test]
    fn library_is_send_and_sync_and_managed_v1_delta_batch_roundtrip() {
        fn assert_send_sync<T: Send + Sync>() {}
        assert_send_sync::<Library>();

        let p = unique_temp_path("trove_core_managed_v1", ".trovelib");
        let _ = fs::remove_dir_all(&p);

        let mut store = Store::create_managed(&p, "NativeStudio").unwrap();
        let expected_id = store.library_id().to_string();
        store
            .create_folders_batch(
                &[trove_store::FolderCreate {
                    icon_color: "#ff5500".into(),
                    ..make_folder("F1", "Design")
                }],
                "新建文件夹",
            )
            .unwrap();
        let rel = trove_store::managed_media_rel_path("A1", "hero", "png");
        let up = trove_store::AssetUpsert {
            folder_ids: vec!["F1".into()],
            tags: vec!["ui".into()],
            ..make_upsert(trove_store::AssetRow {
                rel_path: rel.clone(),
                mime: Some("image/png".into()),
                width: Some(800.0),
                height: Some(600.0),
                size_bytes: 2048,
                star: 3,
                dominant_rgb: Some(0x00FF0000),
                palettes_json: Some(r#"[{"color":[255,0,0],"ratio":100}]"#.into()),
                ..make_asset_row("A1", "hero", "png")
            })
        };
        store.upsert_assets_batch(&[up], "导入").unwrap();
        drop(store);

        let mut lib = Library::open(&p, None).unwrap();
        assert_eq!(lib.mode, LibraryMode::ManagedV1);
        assert_eq!(lib.library_id.as_deref(), Some(expected_id.as_str()));
        assert_eq!(lib.records.len(), 1);
        assert_eq!(lib.records[0].original, Some(lib.path.join("media").join(&rel)));
        assert_eq!(lib.flat_folders.len(), 1);
        assert_eq!(lib.flat_folders[0].count, 1);
        assert!(!lib.write_index_cache());

        // Mutate directly via lib.store -> incremental sync_from_store_delta (insert + update + undo)
        let rep = {
            let mut st = lib.store.as_ref().unwrap().lock().unwrap();
            st.update_assets_batch(
                &[trove_store::AssetPatch {
                    asset_id: "A1".into(),
                    star: Some(5),
                    tags: Some(vec!["ui".into(), "featured".into()]),
                    ..Default::default()
                }],
                "五星精选",
            )
            .unwrap()
        };
        let rev0 = lib.rev;
        lib.sync_from_store_delta(&rep.touched_asset_ids, false, Some(rep.history));
        assert_eq!(lib.rev, rev0 + 1);
        assert_eq!(lib.records[0].star, Some(5));
        assert_eq!(lib.tag_counts.get("featured").copied(), Some(1));
        assert!(lib.history_state.can_undo);
        assert!(!lib.history_state.can_redo);

        // Undo & sync_from_store_delta
        let u = {
            let mut st = lib.store.as_ref().unwrap().lock().unwrap();
            st.undo().unwrap()
        };
        lib.sync_from_store_delta(&u.touched_asset_ids, false, Some(u.history));
        assert_eq!(lib.records[0].star, Some(3));
        assert!(lib.tag_counts.get("featured").is_none());
        assert!(lib.history_state.can_redo);

        // Undo insert (physical delete from assets -> swap_remove_record)
        let u2 = {
            let mut st = lib.store.as_ref().unwrap().lock().unwrap();
            st.undo().unwrap()
        };
        lib.sync_from_store_delta(&u2.touched_asset_ids, false, Some(u2.history));
        assert_eq!(lib.records.len(), 0);
        assert_eq!(lib.alive_count, 0);
        assert_eq!(lib.flat_folders[0].count, 0);

        // Redo insert -> restores A1
        let r2 = {
            let mut st = lib.store.as_ref().unwrap().lock().unwrap();
            st.redo().unwrap()
        };
        lib.sync_from_store_delta(&r2.touched_asset_ids, false, Some(r2.history));
        assert_eq!(lib.records.len(), 1);
        assert_eq!(lib.flat_folders[0].count, 1);

        let _ = fs::remove_dir_all(&p);
    }

    fn test_synthetic_exif_jpeg() -> Vec<u8> {
        let mut tiff = Vec::new();
        tiff.extend_from_slice(b"II");
        tiff.extend_from_slice(&42u16.to_le_bytes());
        tiff.extend_from_slice(&8u32.to_le_bytes());
        let ifd0_entries = 4u16;
        let exif_ifd_off = 8usize + 2 + (ifd0_entries as usize) * 12 + 4; // 62
        let exif_entries = 5u16;
        let data_start = exif_ifd_off + 2 + (exif_entries as usize) * 12 + 4; // 128

        let mut extra = Vec::new();
        let alloc = |buf: &mut Vec<u8>, bytes: &[u8]| -> u32 {
            let off = (data_start + buf.len()) as u32;
            buf.extend_from_slice(bytes);
            if buf.len() % 2 == 1 {
                buf.push(0);
            }
            off
        };
        let make_b = b"Sony\0";
        let model_b = b"ILCE-7RV\0";
        let lens_b = b"FE 50mm F1.4 GM\0";
        let make_off = alloc(&mut extra, make_b);
        let model_off = alloc(&mut extra, model_b);
        let lens_off = alloc(&mut extra, lens_b);
        let mut exp_b = Vec::new();
        exp_b.extend_from_slice(&1u32.to_le_bytes());
        exp_b.extend_from_slice(&250u32.to_le_bytes()); // 0.004s
        let exp_off = alloc(&mut extra, &exp_b);
        let mut fn_b = Vec::new();
        fn_b.extend_from_slice(&14u32.to_le_bytes());
        fn_b.extend_from_slice(&10u32.to_le_bytes()); // f/1.4
        let fn_off = alloc(&mut extra, &fn_b);
        let mut fl_b = Vec::new();
        fl_b.extend_from_slice(&50u32.to_le_bytes());
        fl_b.extend_from_slice(&1u32.to_le_bytes()); // 50mm
        let fl_off = alloc(&mut extra, &fl_b);

        let push_e = |b: &mut Vec<u8>, tag: u16, typ: u16, cnt: u32, val: u32| {
            b.extend_from_slice(&tag.to_le_bytes());
            b.extend_from_slice(&typ.to_le_bytes());
            b.extend_from_slice(&cnt.to_le_bytes());
            b.extend_from_slice(&val.to_le_bytes());
        };
        tiff.extend_from_slice(&ifd0_entries.to_le_bytes());
        push_e(&mut tiff, 0x010F, 2, make_b.len() as u32, make_off);
        push_e(&mut tiff, 0x0110, 2, model_b.len() as u32, model_off);
        push_e(&mut tiff, 0x8769, 4, 1, exif_ifd_off as u32);
        push_e(&mut tiff, 0x0112, 3, 1, 1);
        tiff.extend_from_slice(&0u32.to_le_bytes());
        assert_eq!(tiff.len(), exif_ifd_off);

        tiff.extend_from_slice(&exif_entries.to_le_bytes());
        push_e(&mut tiff, 0x829A, 5, 1, exp_off); // ExposureTime
        push_e(&mut tiff, 0x829D, 5, 1, fn_off);  // FNumber
        push_e(&mut tiff, 0x8827, 3, 1, 800);     // ISO
        push_e(&mut tiff, 0x920A, 5, 1, fl_off);  // FocalLength
        push_e(&mut tiff, 0xA434, 2, lens_b.len() as u32, lens_off);
        tiff.extend_from_slice(&0u32.to_le_bytes());
        assert_eq!(tiff.len(), data_start);
        tiff.extend_from_slice(&extra);

        let mut jpg = vec![0xFF, 0xD8];
        let mut app1 = Vec::new();
        app1.extend_from_slice(b"Exif\0\0");
        app1.extend_from_slice(&tiff);
        let seg_len = (app1.len() + 2) as u16;
        jpg.extend_from_slice(&[0xFF, 0xE1]);
        jpg.extend_from_slice(&seg_len.to_be_bytes());
        jpg.extend_from_slice(&app1);
        jpg.extend_from_slice(&[0xFF, 0xD9]);
        jpg
    }

    fn test_synthetic_ai_png(prompt_text: &str) -> Vec<u8> {
        fn chunk(ctype: &[u8; 4], payload: &[u8]) -> Vec<u8> {
            let mut out = Vec::with_capacity(12 + payload.len());
            out.extend_from_slice(&(payload.len() as u32).to_be_bytes());
            out.extend_from_slice(ctype);
            out.extend_from_slice(payload);
            out.extend_from_slice(&[0u8; 4]);
            out
        }
        let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
        let mut ihdr = [0u8; 13];
        ihdr[3] = 4;
        ihdr[7] = 4;
        ihdr[8] = 8;
        ihdr[9] = 2;
        png.extend_from_slice(&chunk(b"IHDR", &ihdr));
        let mut text = b"parameters\0".to_vec();
        text.extend_from_slice(prompt_text.as_bytes());
        png.extend_from_slice(&chunk(b"tEXt", &text));
        png.extend_from_slice(&chunk(b"IEND", &[]));
        png
    }

    #[test]
    fn m3_inplace_exif_conditions_and_ai_prompt_model_search() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_core_m3_exif_ai_{}_{nanos}",
            std::process::id()
        ));
        let root = base.join("Photos");
        let state = base.join("state");
        fs::create_dir_all(root.join("Camera")).unwrap();
        fs::create_dir_all(root.join("AI")).unwrap();

        fs::write(root.join("Camera/sony_shot.jpg"), test_synthetic_exif_jpeg()).unwrap();
        fs::write(
            root.join("AI/cyber_girl.png"),
            test_synthetic_ai_png(
                "masterpiece, cyberpunk rainy neon alley\nNegative prompt: blurry, watermark\nSteps: 28, Sampler: Euler, CFG scale: 6.5, Seed: 424242, Model: flux1-dev",
            ),
        )
        .unwrap();

        let lib = Library::open_inplace(&root, &state, &InPlaceOpenOptions::default()).unwrap();
        assert_eq!(lib.mode, LibraryMode::InPlace);
        assert!(!lib.is_offline_readonly);
        assert_eq!(lib.records.len(), 2);

        // Zero pollution in user root directory
        let root_entries: Vec<String> = fs::read_dir(&root)
            .unwrap()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        assert!(root_entries.iter().all(|n| !n.contains("trove") && !n.ends_with(".sqlite")));

        // Verify EXIF conditions actually evaluate (no longer dead code!)
        let cond_exif = json!([{
            "match": "AND",
            "rules": [
                {"property": "camera", "method": "contain", "value": "ILCE-7RV"},
                {"property": "iso", "method": "between", "value": [400, 1600]},
                {"property": "aperture", "method": "<=", "value": [2.0]},
                {"property": "focalLength", "method": "=", "value": [50]},
                {"property": "shutter", "method": "<", "value": [0.01]}
            ]
        }]);
        let (rows, total) = lib.query(&QueryParams {
            conditions: Some(&cond_exif),
            ..Default::default()
        });
        assert_eq!(total, 1);
        assert_eq!(rows[0].name, "sony_shot");

        // Negative EXIF test: ISO > 3200 must NOT match
        let cond_miss = json!([{"rules": [{"property": "iso", "method": ">", "value": [3200]}]}]);
        assert_eq!(
            lib.query(&QueryParams {
                conditions: Some(&cond_miss),
                ..Default::default()
            })
            .1,
            0
        );

        // Verify free-text & prefix AI prompt/model search
        let (r1, t1) = lib.query(&QueryParams {
            q: Some("cyberpunk"),
            ..Default::default()
        });
        assert_eq!(t1, 1);
        assert_eq!(r1[0].name, "cyber_girl");

        let (r2, t2) = lib.query(&QueryParams {
            q: Some("prompt:neon model:flux1-dev"),
            ..Default::default()
        });
        assert_eq!(t2, 1);
        assert_eq!(r2[0].name, "cyber_girl");

        let (r3, t3) = lib.query(&QueryParams {
            q: Some("-prompt:cyberpunk"),
            ..Default::default()
        });
        assert_eq!(t3, 1);
        assert_eq!(r3[0].name, "sony_shot");

        let (r4, t4) = lib.query(&QueryParams {
            q: Some("camera:sony"),
            ..Default::default()
        });
        assert_eq!(t4, 1);
        assert_eq!(r4[0].name, "sony_shot");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn m3_folder_privacy_fail_closed_inheritance_mcp_context_and_offline_preview() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_core_m3_priv_{}_{nanos}",
            std::process::id()
        ));
        let root = base.join("StudioRoot");
        let state = base.join("state");
        fs::create_dir_all(root.join("Public")).unwrap();
        fs::create_dir_all(root.join("Secret/Deep")).unwrap();
        fs::write(root.join("Public/pub.png"), test_synthetic_ai_png("public scene")).unwrap();
        fs::write(root.join("Secret/Deep/deep.png"), test_synthetic_ai_png("deep secret")).unwrap();

        let mut lib = Library::open_inplace(&root, &state, &InPlaceOpenOptions::default()).unwrap();
        assert_eq!(lib.records.len(), 2);

        let f_pub_id = lib
            .flat_folders
            .iter()
            .find(|f| f.name == "Public")
            .unwrap()
            .id
            .clone();
        let f_secret_id = lib
            .flat_folders
            .iter()
            .find(|f| f.name == "Secret")
            .unwrap()
            .id
            .clone();
        let f_deep_id = lib
            .flat_folders
            .iter()
            .find(|f| f.name == "Deep")
            .unwrap()
            .id
            .clone();
        let pub_id = lib.records.iter().find(|r| r.name == "pub").unwrap().id.clone();
        let deep_id = lib.records.iter().find(|r| r.name == "deep").unwrap().id.clone();

        // Add a third item belonging to BOTH Public and Secret (multi-folder fail-closed test)
        let shared_id = {
            let mut st = lib.store.as_ref().unwrap().lock().unwrap();
            st.set_folder_privacy(
                &f_secret_id,
                trove_store::FolderPrivacyUpdate {
                    ai_indexing_allowed: false,
                    mcp_visible: false,
                    cloud_ai_allowed: false,
                },
                "隐私隔离",
            )
            .unwrap();
            let primary_root = st.primary_root_id().unwrap();
            let up = trove_store::AssetUpsert {
                folder_ids: vec![f_pub_id.clone(), f_secret_id.clone()],
                tags: vec!["dual_secret".into()],
                ..make_upsert(trove_store::AssetRow {
                    root_id: primary_root,
                    rel_path: "Public/shared_dual.png".into(),
                    mime: Some("image/png".into()),
                    width: Some(4.0),
                    height: Some(4.0),
                    size_bytes: 64,
                    btime_ms: 5000,
                    mtime_ms: 5000,
                    star: 5,
                    triage: 1,
                    ..make_asset_row("SHARED1", "shared_dual", "png")
                })
            };
            st.upsert_assets_batch(&[up], "add shared").unwrap();
            "SHARED1".to_string()
        };
        lib.sync_from_store_delta(&[shared_id.clone()], true, None);

        // Downward inheritance: Deep inherits Secret's privacy flags
        assert!(lib.is_folder_mcp_visible(&f_pub_id));
        assert!(!lib.is_folder_mcp_visible(&f_secret_id));
        assert!(!lib.is_folder_mcp_visible(&f_deep_id));
        assert!(!lib.is_folder_ai_allowed(&f_deep_id));

        // Fail-closed asset privacy flags
        let rec_pub = &lib.records[lib.id_to_idx[&pub_id]];
        let rec_deep = &lib.records[lib.id_to_idx[&deep_id]];
        let rec_shared = &lib.records[lib.id_to_idx[&shared_id]];
        assert!(!rec_pub.no_mcp() && !rec_pub.no_ai_index());
        assert!(rec_deep.no_mcp() && rec_deep.no_ai_index());
        assert!(rec_shared.no_mcp() && rec_shared.no_ai_index());

        // Normal query sees all 3; MCP query sees ONLY pub_id
        assert_eq!(lib.query(&QueryParams::default()).1, 3);
        let (mcp_rows, mcp_total) = lib.query(&QueryParams {
            mcp_context: true,
            ..Default::default()
        });
        assert_eq!(mcp_total, 1);
        assert_eq!(mcp_rows[0].id, pub_id);

        // Querying hidden folder directly under MCP returns 0
        assert_eq!(
            lib.query(&QueryParams {
                folder: Some(&f_deep_id),
                mcp_context: true,
                ..Default::default()
            })
            .1,
            0
        );
        // Querying public folder under MCP excludes SHARED1
        let (pub_mcp, pub_mcp_total) = lib.query(&QueryParams {
            folder: Some(&f_pub_id),
            mcp_context: true,
            ..Default::default()
        });
        assert_eq!(pub_mcp_total, 1);
        assert_eq!(pub_mcp[0].id, pub_id);

        // Offline volume simulation: remove root dir -> reopen preserves catalog in read-only mode
        drop(lib);
        fs::remove_dir_all(&root).unwrap();
        let offline_lib = Library::open_inplace(
            &root,
            &state,
            &InPlaceOpenOptions {
                initial_scan: Some(false),
                ..Default::default()
            },
        )
        .unwrap();
        assert!(offline_lib.is_offline_readonly);
        assert_eq!(offline_lib.records.len(), 3);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn m4_compact_record_sync_safe_conflict_and_xmp_library_apis() {
        // 1. Compact memory invariants (v0.9.0 hard cap <= 440 B; target 424 B)
        assert!(
            std::mem::size_of::<ItemRecord>() <= 440,
            "ItemRecord size regressed: {} bytes (budget <= 440 B)",
            std::mem::size_of::<ItemRecord>()
        );
        assert_eq!(std::mem::size_of::<InternedStr>(), 4);
        assert_eq!(std::mem::size_of::<ThinStr>(), 8);
        let p1 = InternedStr::intern_lower("PNG");
        assert_eq!(p1.as_str(), "png");
        let p_dyn = InternedStr::intern_lower("M4CustomExt");
        assert_eq!(p_dyn.as_str(), "m4customext");
        assert_eq!(InternedStr::intern("m4customext"), p_dyn);
        let t_empty = ThinStr::new("");
        assert!(t_empty.is_empty());
        let t_val = ThinStr::new("https://trove.local");
        assert_eq!(t_val.as_str(), "https://trove.local");

        // 2. Cloud-path heuristic (.stfolder), Sync-Safe Mode, and Sync-Conflict read-only protection
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_core_m4_sync_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(base.join(".stfolder")).unwrap();
        let lib_dir = base.join("Synced.trovelib");
        let store = Store::create_managed(&lib_dir, "Synced").unwrap();
        drop(store);

        let mut lib = Library::open(&lib_dir, None).unwrap();
        assert!(lib.is_cloud_synced_path, "ancestor .stfolder must be detected");
        assert!(
            lib.sync_safe_mode,
            "Syncthing (.stfolder) libraries must auto-enable Sync-Safe (journal_mode=DELETE)"
        );
        assert!(!lib.has_sync_conflict);
        assert!(lib.is_writable_state());
        assert_eq!(lib.xmp_mode, XmpMode::Off);

        lib.set_sync_safe_mode(false).unwrap();
        assert!(!lib.sync_safe_mode);
        lib.set_sync_safe_mode(true).unwrap();
        assert!(lib.sync_safe_mode);
        lib.set_xmp_mode(XmpMode::ReadWrite).unwrap();
        assert_eq!(lib.xmp_mode, XmpMode::ReadWrite);

        // Drop conflict copy -> refresh_sync_state & reopen both enter read-only protection!
        let conflict_file = lib_dir.join("catalog.sqlite.sync-conflict-20261130-120000");
        fs::write(&conflict_file, b"conflict").unwrap();
        lib.refresh_sync_state();
        assert!(lib.has_sync_conflict);
        assert!(!lib.is_writable_state());
        assert!(!lib.conflict_files.is_empty());
        drop(lib);

        let mut ro_lib = Library::open(&lib_dir, None).unwrap();
        assert!(ro_lib.sync_safe_mode);
        assert!(ro_lib.has_sync_conflict);
        assert!(!ro_lib.is_writable_state());
        assert!(ro_lib.set_sync_safe_mode(false).is_err());

        // Removing conflict copy and refreshing restores writable state on reopen
        fs::remove_file(&conflict_file).unwrap();
        ro_lib.refresh_sync_state();
        assert!(!ro_lib.has_sync_conflict);
        assert!(ro_lib.is_writable_state());
        drop(ro_lib);

        let _ = fs::remove_dir_all(&base);
    }
}
