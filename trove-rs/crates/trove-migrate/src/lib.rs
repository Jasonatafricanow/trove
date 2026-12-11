//! `trove-migrate` — Standalone Eagle `.library` → Trove Native `.trovelib` v1 converter.
//!
//! Guarantees:
//! - Source `.library` is strictly read-only (0 bytes modified).
//! - All outputs stage into `<dst>.migrating/`, disable `wal_autocheckpoint` during bulk ACID
//!   writes, execute a single `PRAGMA wal_checkpoint(TRUNCATE)` before commit, verify source vs
//!   target counts (items, folders, tags, smart folders, tag groups, saved filters), and then
//!   atomically `rename` to `<dst>.trovelib`.
//! - Cancellation or any error cleans up `<dst>.migrating/` completely with zero residue.

pub mod clone_fs;
pub mod convert;
pub mod eaglepack;
pub mod state_migrate;
pub mod trovepack;
pub(crate) mod zip_io;

use rayon::prelude::*;
use rusqlite::{params, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{Map, Value};
use std::collections::{HashMap, HashSet};
use std::fmt;
use std::fs::{self, File};
use std::io::{BufReader, Read};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Instant, UNIX_EPOCH};
use trove_core::asset::image_dims_stdlib;
use trove_core::meta_probe::{probe_bytes, probe_file, AiMeta, ExifMeta, MediaMetaProbe};
use trove_core::platform::{path_is_inside, same_path, state_dir_default};
use trove_core::record::{resolve_child, valid_id};
use trove_store::{now_ms, Store};
use trove_types::{norm_ext, value_to_rgb};

pub use clone_fs::{managed_media_rel_path, CopyOutcome, CopyTreeStats, FileCopyMode};
pub use convert::{
    export_library_to_directory, export_trovelib_to_directory, export_trovelib_to_eagle,
    migrate_inplace_to_trovelib, DirExportOptions, DirExportReport, EagleExportOptions,
    EagleExportReport,
};
pub use eaglepack::{
    import_eaglepack_to_trovelib, inspect_eaglepack, is_eaglepack_file, EaglePackReport,
};
pub use state_migrate::{legacy_fnv64_library_key, StateMigrationReport};
pub use trovepack::{
    inspect_trovepack, is_trovepack_file, pack_trovelib_to_trovepack,
    unpack_trovepack_to_trovelib, PackEntryManifest, TrovePackManifest, TrovePackOptions,
    TrovePackReport, TroveUnpackOptions, TroveUnpackReport,
};

const ITEM_CHUNK_SIZE: usize = 256;
const HEADER_PROBE_BYTES: usize = 65_536;
const CHECKPOINT_FILENAME: &str = ".migration_checkpoint.json";

#[derive(Debug)]
pub enum MigrationError {
    Io(std::io::Error),
    Sql(rusqlite::Error),
    Json(serde_json::Error),
    Store(trove_store::StoreError),
    InvalidSource(String),
    InvalidDestination(String),
    VerificationFailed(String),
    Cancelled,
    Other(String),
}

impl fmt::Display for MigrationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(e) => write!(f, "io error: {e}"),
            Self::Sql(e) => write!(f, "sqlite error: {e}"),
            Self::Json(e) => write!(f, "json error: {e}"),
            Self::Store(e) => write!(f, "store error: {e}"),
            Self::InvalidSource(m) => write!(f, "invalid source library: {m}"),
            Self::InvalidDestination(m) => write!(f, "invalid destination path: {m}"),
            Self::VerificationFailed(m) => write!(f, "migration verification failed: {m}"),
            Self::Cancelled => write!(f, "migration cancelled"),
            Self::Other(m) => write!(f, "{m}"),
        }
    }
}

impl std::error::Error for MigrationError {}

impl From<std::io::Error> for MigrationError {
    fn from(e: std::io::Error) -> Self {
        Self::Io(e)
    }
}

impl From<rusqlite::Error> for MigrationError {
    fn from(e: rusqlite::Error) -> Self {
        Self::Sql(e)
    }
}

impl From<serde_json::Error> for MigrationError {
    fn from(e: serde_json::Error) -> Self {
        Self::Json(e)
    }
}

impl From<trove_store::StoreError> for MigrationError {
    fn from(e: trove_store::StoreError) -> Self {
        Self::Store(e)
    }
}

pub type MigrateResult<T> = Result<T, MigrationError>;

fn default_true() -> bool {
    true
}

/// Options controlling Eagle `.library` / In-Place → `.trovelib` migration.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MigrationOptions {
    #[serde(default, alias = "file_mode", alias = "mode")]
    pub file_mode: FileCopyMode,
    #[serde(
        default = "default_true",
        alias = "migrateAICache",
        alias = "migrate_ai_cache"
    )]
    pub migrate_ai_cache: bool,
    #[serde(default, alias = "verifySHA256", alias = "verify_sha256")]
    pub verify_sha256: bool,
    #[serde(default, alias = "dry_run")]
    pub dry_run: bool,
    /// Resume an interrupted migration from an existing `<dst>.migrating/.migration_checkpoint.json`.
    #[serde(default)]
    pub resume: bool,
    /// When `true` and cancelled mid-flight, keep `<dst>.migrating/` + checkpoint for later `--resume`.
    #[serde(default, alias = "keep_checkpoint_on_cancel")]
    pub keep_checkpoint_on_cancel: bool,
    /// Optional explicit Sync-Safe Mode override (`None` = auto-enable when destination is under iCloud Drive).
    #[serde(default, alias = "sync_safe_mode", alias = "syncSafeMode")]
    pub sync_safe_mode: Option<bool>,
}

impl Default for MigrationOptions {
    fn default() -> Self {
        Self {
            file_mode: FileCopyMode::CloneFile,
            migrate_ai_cache: true,
            verify_sha256: false,
            dry_run: false,
            resume: false,
            keep_checkpoint_on_cancel: false,
            sync_safe_mode: None,
        }
    }
}

/// Persistent chunk checkpoint stored inside `<dst>.migrating/.migration_checkpoint.json`
/// so large migrations can resume without re-copying already placed media files.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MigrationCheckpoint {
    pub version: u32,
    pub src_path: String,
    pub dst_path: String,
    pub library_id: String,
    pub completed_ids: Vec<String>,
    pub updated_at_ms: i64,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MigrationStatus {
    Running,
    Done,
    Cancelled,
    Failed,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum MigrationPhase {
    Preparing,
    Scanning,
    CloningMedia,
    ProbingMetadata,
    WritingCatalog,
    MigratingState,
    Verifying,
    Committing,
    Completed,
    Cancelled,
    Failed,
}

/// Source vs target count parity verification summary.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VerificationCounts {
    pub source_items: usize,
    pub target_items: usize,
    pub source_folders: usize,
    pub target_folders: usize,
    pub source_tags: usize,
    pub target_tags: usize,
    pub source_smart_folders: usize,
    pub target_smart_folders: usize,
    pub source_tag_groups: usize,
    pub target_tag_groups: usize,
    pub source_saved_filters: usize,
    pub target_saved_filters: usize,
    pub verified_ok: bool,
}

/// Final migration outcome report returned by `migrate_eagle_to_trovelib` and embedded
/// into `MigrationProgress.report` upon completion.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MigrationReport {
    pub ok: bool,
    pub dry_run: bool,
    pub src_path: String,
    pub dst_path: String,
    pub library_id: String,
    pub library_name: String,
    pub file_mode: FileCopyMode,
    pub total_items: usize,
    pub migrated_items: usize,
    pub deleted_items: usize,
    pub skipped_items: usize,
    pub corrupt_items: Vec<String>,
    pub cloned_files: usize,
    pub hardlinked_files: usize,
    pub copied_files: usize,
    #[serde(default)]
    pub resumed_items: usize,
    pub thumb_files_migrated: usize,
    pub missing_files: usize,
    pub exif_probed: usize,
    pub ai_meta_probed: usize,
    pub sha256_verified: usize,
    pub total_bytes: u64,
    pub folders_migrated: usize,
    pub tags_migrated: usize,
    pub tag_groups_migrated: usize,
    pub smart_folders_migrated: usize,
    pub saved_filters_migrated: usize,
    pub state_migration: StateMigrationReport,
    pub verification: VerificationCounts,
    pub elapsed_ms: u64,
    pub warnings: Vec<String>,
}

/// Live progress snapshot serialized by `MigrationHandle::poll_json`.
/// Matches Swift `MigrationPollSnapshot` 1:1 in camelCase.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MigrationProgress {
    pub status: MigrationStatus,
    pub phase: MigrationPhase,
    pub message: String,
    pub is_done: bool,
    pub succeeded: bool,
    pub cancelled: bool,
    pub error_message: Option<String>,
    pub total_items: usize,
    pub processed_items: usize,
    pub cloned_files: usize,
    pub copied_files: usize,
    pub hardlinked_files: usize,
    pub skipped_files: usize,
    pub missing_files: usize,
    pub folder_count: usize,
    pub tag_count: usize,
    pub smart_folder_count: usize,
    pub v7_meta_migrated: bool,
    pub ocr_migrated_count: usize,
    pub ai_cache_migrated: bool,
    pub dst_path: Option<String>,
    pub library_id: Option<String>,
    pub total_bytes: u64,
    pub processed_bytes: u64,
    pub elapsed_ms: u64,
    pub report: Option<MigrationReport>,
}

impl MigrationProgress {
    fn initial(dst_path: &Path) -> Self {
        Self {
            status: MigrationStatus::Running,
            phase: MigrationPhase::Preparing,
            message: "Preparing migration...".to_string(),
            is_done: false,
            succeeded: false,
            cancelled: false,
            error_message: None,
            total_items: 0,
            processed_items: 0,
            cloned_files: 0,
            copied_files: 0,
            hardlinked_files: 0,
            skipped_files: 0,
            missing_files: 0,
            folder_count: 0,
            tag_count: 0,
            smart_folder_count: 0,
            v7_meta_migrated: false,
            ocr_migrated_count: 0,
            ai_cache_migrated: false,
            dst_path: Some(dst_path.to_string_lossy().into_owned()),
            library_id: None,
            total_bytes: 0,
            processed_bytes: 0,
            elapsed_ms: 0,
            report: None,
        }
    }
}

/// Background-threaded migration job handle suitable for FFI polling and cancellation.
pub struct MigrationHandle {
    progress: Arc<Mutex<MigrationProgress>>,
    cancel_flag: Arc<AtomicBool>,
    worker: Option<JoinHandle<MigrateResult<MigrationReport>>>,
}

impl MigrationHandle {
    /// Start an asynchronous Eagle `.library` → `.trovelib` migration on a background thread.
    pub fn start(
        src_eagle_lib: &Path,
        dst_trovelib: &Path,
        state_dir: Option<&Path>,
        opts: MigrationOptions,
    ) -> MigrateResult<Self> {
        validate_paths_fast_opts(src_eagle_lib, dst_trovelib, opts.resume)?;
        let src = src_eagle_lib.to_path_buf();
        let dst = dst_trovelib.to_path_buf();
        let sdir: Option<PathBuf> = state_dir.map(Path::to_path_buf);

        let progress = Arc::new(Mutex::new(MigrationProgress::initial(&dst)));
        let cancel_flag = Arc::new(AtomicBool::new(false));
        let p_clone = Arc::clone(&progress);
        let c_clone = Arc::clone(&cancel_flag);

        let worker = thread::Builder::new()
            .name("trove-migrate".to_string())
            .spawn(move || {
                let started = Instant::now();
                let res = run_migration(
                    &src,
                    &dst,
                    sdir.as_deref(),
                    opts,
                    Some(&p_clone),
                    Some(&c_clone),
                    started,
                );
                let elapsed = started.elapsed().as_millis() as u64;
                if let Ok(mut g) = p_clone.lock() {
                    g.elapsed_ms = elapsed;
                    g.is_done = true;
                    match &res {
                        Ok(report) => {
                            g.status = MigrationStatus::Done;
                            g.phase = MigrationPhase::Completed;
                            g.succeeded = true;
                            g.message = "Migration completed".to_string();
                            g.total_items = report.total_items;
                            g.processed_items = report.migrated_items;
                            g.cloned_files = report.cloned_files;
                            g.copied_files = report.copied_files;
                            g.hardlinked_files = report.hardlinked_files;
                            g.skipped_files = report.skipped_items;
                            g.missing_files = report.missing_files;
                            g.folder_count = report.folders_migrated;
                            g.tag_count = report.tags_migrated;
                            g.smart_folder_count = report.smart_folders_migrated;
                            g.v7_meta_migrated = report.state_migration.v7_meta_source.is_some();
                            g.ocr_migrated_count = report.state_migration.ocr_entries_migrated;
                            g.ai_cache_migrated = report.state_migration.semantic_files_migrated > 0
                                || report.state_migration.facecache_files_migrated > 0
                                || report.state_migration.vision_files_migrated > 0
                                || report.state_migration.l0_atlas_files_migrated > 0;
                            g.dst_path = Some(report.dst_path.clone());
                            g.library_id = Some(report.library_id.clone());
                            g.total_bytes = report.total_bytes;
                            g.processed_bytes = report.total_bytes;
                            g.report = Some(report.clone());
                        }
                        Err(MigrationError::Cancelled) => {
                            g.status = MigrationStatus::Cancelled;
                            g.phase = MigrationPhase::Cancelled;
                            g.succeeded = false;
                            g.cancelled = true;
                            g.message = "Migration cancelled".to_string();
                            g.error_message = Some("migration cancelled".to_string());
                        }
                        Err(err) => {
                            g.status = MigrationStatus::Failed;
                            g.phase = MigrationPhase::Failed;
                            g.succeeded = false;
                            g.message = format!("Migration failed: {err}");
                            g.error_message = Some(err.to_string());
                        }
                    }
                }
                res
            })?;

        Ok(Self {
            progress,
            cancel_flag,
            worker: Some(worker),
        })
    }

    /// Snapshot current migration progress.
    pub fn poll(&self) -> MigrationProgress {
        self.progress
            .lock()
            .map(|g| g.clone())
            .unwrap_or_else(|e| e.into_inner().clone())
    }

    /// Serialize current progress snapshot to JSON (for `trove_migrate_poll_json`).
    pub fn poll_json(&self) -> String {
        serde_json::to_string(&self.poll()).unwrap_or_else(|_| {
            r#"{"status":"failed","phase":"failed","message":"json serialize error","isDone":true,"succeeded":false,"cancelled":false,"errorMessage":"json serialize error"}"#
                .to_string()
        })
    }

    /// Request cooperative cancellation. The worker cleans up `<dst>.migrating/` promptly.
    pub fn cancel(&self) {
        self.cancel_flag.store(true, Ordering::SeqCst);
    }

    /// Returns `true` if the migration worker has finished (succeeded, failed, or cancelled).
    pub fn is_done(&self) -> bool {
        self.poll().is_done
    }

    /// Block until the background migration thread finishes and return its result.
    pub fn join(mut self) -> MigrateResult<MigrationReport> {
        match self.worker.take() {
            Some(handle) => match handle.join() {
                Ok(res) => res,
                Err(_) => Err(MigrationError::Other("migration thread panicked".into())),
            },
            None => Err(MigrationError::Other("migration worker already joined".into())),
        }
    }
}

impl Drop for MigrationHandle {
    fn drop(&mut self) {
        self.cancel_flag.store(true, Ordering::SeqCst);
        if let Some(handle) = self.worker.take() {
            let _ = handle.join();
        }
    }
}

/// Synchronous Eagle `.library` → `.trovelib` v1 migration entry point for CLI and tests.
pub fn migrate_eagle_to_trovelib(
    src_eagle_lib: &Path,
    dst_trovelib: &Path,
    state_dir: Option<&Path>,
    opts: MigrationOptions,
) -> MigrateResult<MigrationReport> {
    validate_paths_fast_opts(src_eagle_lib, dst_trovelib, opts.resume)?;
    run_migration(
        src_eagle_lib,
        dst_trovelib,
        state_dir,
        opts,
        None,
        None,
        Instant::now(),
    )
}

/// Compute staging directory path `<dst>.migrating`.
pub fn staging_path_for(dst: &Path) -> PathBuf {
    let mut os = dst.as_os_str().to_os_string();
    os.push(".migrating");
    PathBuf::from(os)
}

/// Compute checkpoint file path inside `<dst>.migrating/.migration_checkpoint.json`.
pub fn checkpoint_path_for(dst: &Path) -> PathBuf {
    staging_path_for(dst).join(CHECKPOINT_FILENAME)
}

fn load_checkpoint(staging_dir: &Path) -> Option<MigrationCheckpoint> {
    let p = staging_dir.join(CHECKPOINT_FILENAME);
    let data = fs::read(&p).ok()?;
    serde_json::from_slice(&data).ok()
}

fn save_checkpoint_atomic(staging_dir: &Path, cp: &MigrationCheckpoint) -> std::io::Result<()> {
    let dst = staging_dir.join(CHECKPOINT_FILENAME);
    let tmp = staging_dir.join(format!("{CHECKPOINT_FILENAME}.tmp"));
    let bytes = serde_json::to_vec_pretty(cp)
        .map_err(|e| std::io::Error::new(std::io::ErrorKind::InvalidData, e))?;
    fs::write(&tmp, &bytes)?;
    fs::rename(&tmp, &dst)?;
    Ok(())
}

fn remove_checkpoint_files(staging_dir: &Path) {
    let _ = fs::remove_file(staging_dir.join(CHECKPOINT_FILENAME));
    let _ = fs::remove_file(staging_dir.join(format!("{CHECKPOINT_FILENAME}.tmp")));
}

pub(crate) struct StagingGuard {
    path: Option<PathBuf>,
}

impl StagingGuard {
    pub(crate) fn new(path: PathBuf) -> Self {
        Self { path: Some(path) }
    }

    pub(crate) fn disarm(&mut self) {
        self.path = None;
    }
}

impl Drop for StagingGuard {
    fn drop(&mut self) {
        if let Some(ref p) = self.path {
            let _ = fs::remove_dir_all(p);
        }
    }
}

fn validate_paths_fast_opts(src: &Path, dst: &Path, resume: bool) -> MigrateResult<()> {
    if !src.is_dir() {
        return Err(MigrationError::InvalidSource(format!(
            "source directory does not exist: {}",
            src.display()
        )));
    }
    if !src.join("metadata.json").is_file() && !src.join("images").is_dir() {
        return Err(MigrationError::InvalidSource(format!(
            "not a valid Eagle .library (missing metadata.json and images/): {}",
            src.display()
        )));
    }
    if dst.as_os_str().is_empty() {
        return Err(MigrationError::InvalidDestination(
            "destination path cannot be empty".into(),
        ));
    }
    if dst.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "destination already exists: {}",
            dst.display()
        )));
    }
    let staging = staging_path_for(dst);
    if staging.exists() {
        if !resume {
            return Err(MigrationError::InvalidDestination(format!(
                "staging directory already exists: {} (pass --resume to continue from checkpoint)",
                staging.display()
            )));
        }
        if !staging.is_dir() {
            return Err(MigrationError::InvalidDestination(format!(
                "staging path is not a directory: {}",
                staging.display()
            )));
        }
        if let Some(cp) = load_checkpoint(&staging) {
            if !same_path(Path::new(&cp.src_path), src) {
                return Err(MigrationError::InvalidDestination(format!(
                    "existing migration checkpoint belongs to '{}' instead of '{}'",
                    cp.src_path,
                    src.display()
                )));
            }
        }
    }
    if same_path(src, dst) || path_is_inside(dst, src) || path_is_inside(src, dst) {
        return Err(MigrationError::InvalidDestination(
            "destination cannot overlap with source Eagle .library".into(),
        ));
    }
    Ok(())
}

fn is_cancelled(flag: Option<&Arc<AtomicBool>>) -> bool {
    flag.is_some_and(|f| f.load(Ordering::Relaxed))
}

fn check_cancel(flag: Option<&Arc<AtomicBool>>) -> MigrateResult<()> {
    if is_cancelled(flag) {
        Err(MigrationError::Cancelled)
    } else {
        Ok(())
    }
}

fn update_progress(
    progress: Option<&Arc<Mutex<MigrationProgress>>>,
    started: Instant,
    f: impl FnOnce(&mut MigrationProgress),
) {
    if let Some(p) = progress {
        if let Ok(mut g) = p.lock() {
            f(&mut g);
            g.elapsed_ms = started.elapsed().as_millis() as u64;
        }
    }
}

// ============================================================================
// Eagle Root Metadata Parsing (`metadata.json`, `tags.json`, `saved-filters.json`)
// ============================================================================

struct ParsedFolder {
    id: String,
    parent_id: Option<String>,
    name: String,
    description: String,
    icon: String,
    icon_color: String,
    sort_order: i64,
    order_by: String,
    sort_increase: bool,
    password_hash: String,
    password_tips: String,
    created_at_ms: i64,
    updated_at_ms: i64,
    extra_json: Option<String>,
}

struct ParsedSmartFolder {
    id: String,
    parent_id: Option<String>,
    name: String,
    icon: String,
    icon_color: String,
    description: String,
    conditions_json: String,
    sort_order: i64,
    updated_at_ms: i64,
}

struct ParsedTagGroup {
    id: String,
    name: String,
    color: Option<String>,
    description: Option<String>,
    sort_order: i64,
    members_lower: Vec<String>,
}

struct ParsedSavedFilter {
    id: String,
    name: String,
    rule_json: String,
    sort_order: i64,
    updated_at_ms: i64,
}

struct EagleRootMeta {
    library_name: String,
    app_version: Option<String>,
    modification_time: Option<i64>,
    folders: Vec<ParsedFolder>,
    smart_folders: Vec<ParsedSmartFolder>,
    tag_groups: Vec<ParsedTagGroup>,
    history_tags: Vec<String>,
    starred_tags: Vec<String>,
    saved_filters: Vec<ParsedSavedFilter>,
    warnings: Vec<String>,
}

fn val_str(v: Option<&Value>) -> String {
    match v {
        Some(Value::String(s)) => s.clone(),
        Some(Value::Number(n)) => n.to_string(),
        _ => String::new(),
    }
}

fn val_opt_str(v: Option<&Value>) -> Option<String> {
    match v {
        Some(Value::String(s)) if !s.is_empty() => Some(s.clone()),
        _ => None,
    }
}

pub(crate) fn val_f64(v: Option<&Value>) -> Option<f64> {
    match v {
        Some(Value::Number(n)) => n.as_f64().filter(|x| x.is_finite()),
        Some(Value::String(s)) => s.trim().parse::<f64>().ok().filter(|x| x.is_finite()),
        _ => None,
    }
}

pub(crate) fn val_i64(v: Option<&Value>) -> Option<i64> {
    match v {
        Some(Value::Number(n)) => n
            .as_i64()
            .or_else(|| n.as_f64().filter(|x| x.is_finite()).map(|x| x as i64)),
        Some(Value::String(s)) => s
            .trim()
            .parse::<f64>()
            .ok()
            .filter(|x| x.is_finite())
            .map(|x| x as i64),
        _ => None,
    }
}

fn val_str_list(v: Option<&Value>) -> Vec<String> {
    match v {
        Some(Value::Array(arr)) => arr
            .iter()
            .filter_map(|x| x.as_str().map(str::to_string))
            .collect(),
        Some(Value::String(s)) if !s.is_empty() => vec![s.clone()],
        _ => Vec::new(),
    }
}

fn walk_eagle_folders(
    nodes: &[Value],
    parent_id: Option<&str>,
    now: i64,
    seen: &mut HashSet<String>,
    out: &mut Vec<ParsedFolder>,
    warnings: &mut Vec<String>,
) {
    const KNOWN_KEYS: &[&str] = &[
        "id",
        "name",
        "description",
        "icon",
        "iconColor",
        "orderBy",
        "sortIncrease",
        "password",
        "passwordTips",
        "modificationTime",
        "children",
    ];
    for (idx, node) in nodes.iter().enumerate() {
        let Some(obj) = node.as_object() else {
            continue;
        };
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        if id.is_empty() {
            warnings.push("skipped folder with empty id".to_string());
            continue;
        }
        if !seen.insert(id.clone()) {
            warnings.push(format!("skipped duplicate folder id: {id}"));
            continue;
        }
        let name = val_str(obj.get("name"));
        let description = val_str(obj.get("description"));
        let icon = val_str(obj.get("icon"));
        let icon_color = val_str(obj.get("iconColor"));
        let order_by = obj
            .get("orderBy")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("GLOBAL")
            .to_string();
        let sort_increase = obj
            .get("sortIncrease")
            .and_then(|v| v.as_bool())
            .unwrap_or(true);
        let password_hash = val_str(obj.get("password"));
        let password_tips = val_str(obj.get("passwordTips"));
        let mod_ms = val_i64(obj.get("modificationTime")).unwrap_or(now);

        let mut extra = Map::new();
        for (k, v) in obj {
            if !KNOWN_KEYS.contains(&k.as_str()) {
                extra.insert(k.clone(), v.clone());
            }
        }
        let extra_json = if extra.is_empty() {
            None
        } else {
            serde_json::to_string(&Value::Object(extra)).ok()
        };

        out.push(ParsedFolder {
            id: id.clone(),
            parent_id: parent_id.map(str::to_string),
            name,
            description,
            icon,
            icon_color,
            sort_order: idx as i64,
            order_by,
            sort_increase,
            password_hash,
            password_tips,
            created_at_ms: mod_ms,
            updated_at_ms: mod_ms,
            extra_json,
        });

        if let Some(children) = obj.get("children").and_then(|v| v.as_array()) {
            walk_eagle_folders(children, Some(&id), now, seen, out, warnings);
        }
    }
}

fn walk_eagle_smart_folders(
    nodes: &[Value],
    parent_id: Option<&str>,
    now: i64,
    seen: &mut HashSet<String>,
    out: &mut Vec<ParsedSmartFolder>,
) {
    for (idx, node) in nodes.iter().enumerate() {
        let Some(obj) = node.as_object() else {
            continue;
        };
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        if id.is_empty() || !seen.insert(id.clone()) {
            continue;
        }
        let conditions_val = obj
            .get("conditions")
            .cloned()
            .unwrap_or_else(|| Value::Array(Vec::new()));
        let conditions_json =
            serde_json::to_string(&conditions_val).unwrap_or_else(|_| "[]".to_string());
        let updated_at_ms = val_i64(obj.get("modificationTime")).unwrap_or(now);

        out.push(ParsedSmartFolder {
            id: id.clone(),
            parent_id: parent_id.map(str::to_string),
            name: val_str(obj.get("name")),
            icon: val_str(obj.get("icon")),
            icon_color: val_str(obj.get("iconColor")),
            description: val_str(obj.get("description")),
            conditions_json,
            sort_order: idx as i64,
            updated_at_ms,
        });

        if let Some(children) = obj.get("children").and_then(|v| v.as_array()) {
            walk_eagle_smart_folders(children, Some(&id), now, seen, out);
        }
    }
}

fn parse_tag_groups(raw: Option<&Value>) -> Vec<ParsedTagGroup> {
    let Some(arr) = raw.and_then(|v| v.as_array()) else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();
    for (idx, item) in arr.iter().enumerate() {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        if id.is_empty() || !seen_ids.insert(id.clone()) {
            continue;
        }
        let mut seen_tags = HashSet::new();
        let mut members_lower = Vec::new();
        match obj.get("tags") {
            Some(Value::String(s)) => {
                let low = s.trim().to_lowercase();
                if !low.is_empty() && seen_tags.insert(low.clone()) {
                    members_lower.push(low);
                }
            }
            Some(Value::Array(ta)) => {
                for tv in ta {
                    if let Some(s) = tv.as_str() {
                        let low = s.trim().to_lowercase();
                        if !low.is_empty() && seen_tags.insert(low.clone()) {
                            members_lower.push(low);
                        }
                    }
                }
            }
            _ => {}
        }
        out.push(ParsedTagGroup {
            id,
            name: val_str(obj.get("name")),
            color: val_opt_str(obj.get("color")),
            description: val_opt_str(obj.get("description")),
            sort_order: idx as i64,
            members_lower,
        });
    }
    out
}

fn parse_saved_filters(src_lib: &Path, now: i64, warnings: &mut Vec<String>) -> Vec<ParsedSavedFilter> {
    let path = src_lib.join("saved-filters.json");
    if !path.is_file() {
        return Vec::new();
    }
    let val: Value = match File::open(&path)
        .ok()
        .and_then(|f| serde_json::from_reader(BufReader::new(f)).ok())
    {
        Some(v) => v,
        None => {
            warnings.push("failed parsing saved-filters.json".to_string());
            return Vec::new();
        }
    };
    // Real Eagle libraries may store `{}` for empty saved-filters.json; arrays hold filter items.
    let Some(arr) = val.as_array() else {
        return Vec::new();
    };
    let mut out = Vec::new();
    let mut seen_ids: HashSet<String> = HashSet::new();
    for (idx, item) in arr.iter().enumerate() {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let id = obj
            .get("id")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| format!("sf_{idx}"));
        if !seen_ids.insert(id.clone()) {
            continue;
        }
        let name = val_str(obj.get("name"));
        let rule_val = match obj.get("rule") {
            Some(r) => r.clone(),
            None => Value::Object(obj.clone()),
        };
        let rule_json = serde_json::to_string(&rule_val).unwrap_or_else(|_| "{}".to_string());
        let updated_at_ms = val_i64(obj.get("modificationTime"))
            .or_else(|| val_i64(obj.get("updatedAt")))
            .or_else(|| val_i64(obj.get("mtime")))
            .unwrap_or(now);

        out.push(ParsedSavedFilter {
            id,
            name,
            rule_json,
            sort_order: idx as i64,
            updated_at_ms,
        });
    }
    out
}

fn load_eagle_root_meta(src_lib: &Path, now: i64) -> EagleRootMeta {
    let mut warnings = Vec::new();
    let default_name = src_lib
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or("Trove Library")
        .to_string();

    let mut library_name = default_name;
    let mut app_version = None;
    let mut modification_time = None;
    let mut folders = Vec::new();
    let mut smart_folders = Vec::new();
    let mut tag_groups = Vec::new();

    let mp = src_lib.join("metadata.json");
    if mp.is_file() {
        match File::open(&mp)
            .ok()
            .and_then(|f| serde_json::from_reader::<_, Value>(BufReader::new(f)).ok())
        {
            Some(Value::Object(obj)) => {
                if let Some(n) = obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    library_name = n.to_string();
                }
                app_version = val_opt_str(obj.get("applicationVersion"));
                modification_time = val_i64(obj.get("modificationTime"));
                if let Some(arr) = obj.get("folders").and_then(|v| v.as_array()) {
                    let mut seen_f = HashSet::new();
                    walk_eagle_folders(arr, None, now, &mut seen_f, &mut folders, &mut warnings);
                }
                if let Some(arr) = obj.get("smartFolders").and_then(|v| v.as_array()) {
                    let mut seen_sf = HashSet::new();
                    walk_eagle_smart_folders(arr, None, now, &mut seen_sf, &mut smart_folders);
                }
                tag_groups = parse_tag_groups(obj.get("tagsGroups"));
            }
            _ => {
                warnings.push("failed parsing root metadata.json".to_string());
            }
        }
    }

    let mut history_tags = Vec::new();
    let mut starred_tags = Vec::new();
    let tp = src_lib.join("tags.json");
    if tp.is_file() {
        match File::open(&tp)
            .ok()
            .and_then(|f| serde_json::from_reader::<_, Value>(BufReader::new(f)).ok())
        {
            Some(Value::Object(obj)) => {
                history_tags = val_str_list(obj.get("historyTags"));
                starred_tags = val_str_list(obj.get("starredTags"));
            }
            _ => {
                warnings.push("failed parsing root tags.json".to_string());
            }
        }
    }

    let saved_filters = parse_saved_filters(src_lib, now, &mut warnings);

    EagleRootMeta {
        library_name,
        app_version,
        modification_time,
        folders,
        smart_folders,
        tag_groups,
        history_tags,
        starred_tags,
        saved_filters,
        warnings,
    }
}

// ============================================================================
// Single-Item Preparation (Parallel Stage)
// ============================================================================

fn should_probe_meta(ext_clean: &str) -> bool {
    matches!(
        ext_clean,
        "jpg"
            | "jpeg"
            | "jfif"
            | "png"
            | "apng"
            | "gif"
            | "webp"
            | "tif"
            | "tiff"
            | "heic"
            | "heif"
            | "heics"
            | "avif"
            | "dng"
            | "cr2"
            | "cr3"
            | "nef"
            | "arw"
            | "orf"
            | "rw2"
    )
}

/// Fast check for whether a JPEG header prefix already reached SOS (`0xFF 0xDA`) or EOI (`0xFF 0xD9`),
/// meaning no further APP1/COM metadata markers exist later in the file.
fn jpeg_reached_sos_or_eoi(bytes: &[u8]) -> bool {
    if bytes.len() < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8 {
        return false;
    }
    let mut pos = 2usize;
    let mut steps = 0usize;
    while pos + 2 <= bytes.len() && steps < 512 {
        steps += 1;
        if bytes[pos] != 0xFF {
            return false;
        }
        while pos < bytes.len() && bytes[pos] == 0xFF {
            pos += 1;
        }
        if pos >= bytes.len() {
            return false;
        }
        let marker = bytes[pos];
        pos += 1;
        if marker == 0xDA || marker == 0xD9 {
            return true;
        }
        if marker == 0x00 || marker == 0x01 || (0xD0..=0xD8).contains(&marker) {
            continue;
        }
        if pos + 2 > bytes.len() {
            return false;
        }
        let seg_len = u16::from_be_bytes([bytes[pos], bytes[pos + 1]]) as usize;
        if seg_len < 2 || pos + seg_len > bytes.len() {
            return false;
        }
        pos += seg_len;
    }
    false
}

fn ext_to_mime(ext_clean: &str) -> Option<&'static str> {
    let mime = trove_types::ext_to_mime(ext_clean);
    (mime != "application/octet-stream").then_some(mime)
}

fn stat_file_identity(path: &Path) -> (Option<i64>, Option<i64>, i64, u64) {
    let Ok(md) = fs::metadata(path) else {
        return (None, None, 0, 0);
    };
    let size = md.len();
    let mtime_ns = md
        .modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
        .unwrap_or(0);
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        (Some(md.dev() as i64), Some(md.ino() as i64), mtime_ns, size)
    }
    #[cfg(not(unix))]
    {
        (None, None, mtime_ns, size)
    }
}

pub(crate) fn clean_palettes(val: Option<&Value>) -> (Option<i64>, Option<String>) {
    let Some(arr) = val.and_then(|v| v.as_array()) else {
        return (None, None);
    };
    let mut cleaned: Vec<Value> = Vec::with_capacity(arr.len());
    let mut dominant_rgb: Option<i64> = None;

    for item in arr {
        let Some(obj) = item.as_object() else {
            continue;
        };
        let rgb = obj.get("color").and_then(value_to_rgb);
        if dominant_rgb.is_none() {
            if let Some([r, g, b]) = rgb {
                dominant_rgb = Some(((r as i64) << 16) | ((g as i64) << 8) | (b as i64));
            }
        }
        let mut out_obj = Map::new();
        if let Some([r, g, b]) = rgb {
            out_obj.insert("color".into(), serde_json::json!([r, g, b]));
        } else if let Some(c) = obj.get("color") {
            out_obj.insert("color".into(), c.clone());
        }
        if let Some(ratio) = obj.get("ratio") {
            out_obj.insert("ratio".into(), ratio.clone());
        }
        // Strip AngularJS `$$hashKey` leak, preserve any other benign unknown palette keys.
        for (k, v) in obj {
            if k != "color" && k != "ratio" && k != "$$hashKey" {
                out_obj.insert(k.clone(), v.clone());
            }
        }
        if !out_obj.is_empty() {
            cleaned.push(Value::Object(out_obj));
        }
    }

    let palettes_json = if cleaned.is_empty() {
        None
    } else {
        serde_json::to_string(&Value::Array(cleaned)).ok()
    };
    (dominant_rgb, palettes_json)
}

struct PreparedItem {
    id: String,
    rel_path: String,
    fs_dev: Option<i64>,
    fs_ino: Option<i64>,
    content_prefix_sha1: Option<Vec<u8>>,
    content_sha256: Option<Vec<u8>>,
    name: String,
    ext: String,
    mime: Option<String>,
    width: Option<f64>,
    height: Option<f64>,
    size_bytes: i64,
    duration_sec: Option<f64>,
    btime_ms: i64,
    mtime_ms: i64,
    file_mtime_ns: i64,
    star: i64,
    is_deleted: bool,
    deleted_at_ms: Option<i64>,
    is_missing: bool,
    url: String,
    annotation: String,
    dominant_rgb: Option<i64>,
    palettes_json: Option<String>,
    thumb_rel_path: Option<String>,
    thumb_max_dim: i64,
    extra_json: Option<String>,
    folders: Vec<String>,
    tags: Vec<String>,
    exif: Option<ExifMeta>,
    ai_meta: Option<AiMeta>,
    domain_meta: Option<trove_store::AssetDomainMetaRow>,
    copy_outcome: Option<CopyOutcome>,
    reused_from_checkpoint: bool,
    thumb_migrated: bool,
    sha256_verified: bool,
    disk_bytes: u64,
}

enum ItemWorkResult {
    Ready(Box<PreparedItem>),
    Corrupt(String),
    Cancelled,
    Fatal(MigrationError),
}

#[allow(clippy::too_many_arguments)]
fn prepare_single_item(
    dir_name: &str,
    info_dir: &Path,
    staging_dir: Option<&Path>,
    valid_folder_ids: &HashSet<String>,
    resumed_ids: &HashSet<String>,
    opts: &MigrationOptions,
    now: i64,
    cancel_flag: Option<&Arc<AtomicBool>>,
) -> ItemWorkResult {
    if is_cancelled(cancel_flag) {
        return ItemWorkResult::Cancelled;
    }

    let mp = info_dir.join("metadata.json");
    let f = match File::open(&mp) {
        Ok(f) => f,
        Err(e) => return ItemWorkResult::Corrupt(format!("{dir_name}/metadata.json: {e}")),
    };
    let raw_val: Value = match serde_json::from_reader(BufReader::with_capacity(8192, f)) {
        Ok(v) => v,
        Err(e) => return ItemWorkResult::Corrupt(format!("{dir_name}/metadata.json: {e}")),
    };
    let Some(obj) = raw_val.as_object() else {
        return ItemWorkResult::Corrupt(format!("{dir_name}/metadata.json: root is not object"));
    };

    let fallback_id = dir_name.strip_suffix(".info").unwrap_or(dir_name);
    let id = obj
        .get("id")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(fallback_id)
        .to_string();
    if !valid_id(&id) {
        return ItemWorkResult::Corrupt(format!("{dir_name}: invalid item id '{id}'"));
    }

    let name = val_str(obj.get("name"));
    let ext_orig = val_str(obj.get("ext"));
    let ext_clean = norm_ext(&ext_orig);
    let width = val_f64(obj.get("width"));
    let height = val_f64(obj.get("height"));
    let meta_size = val_i64(obj.get("size")).unwrap_or(0).max(0);
    let duration_sec = val_f64(obj.get("duration"));
    let mtime_raw = val_i64(obj.get("mtime")).or_else(|| val_i64(obj.get("lastModified")));
    let btime_raw = val_i64(obj.get("btime"));
    let btime_ms = btime_raw.or(mtime_raw).unwrap_or(now);
    let mtime_ms = mtime_raw.or(btime_raw).unwrap_or(now);
    let star = val_i64(obj.get("star")).unwrap_or(0).clamp(0, 5);
    let is_deleted = obj
        .get("isDeleted")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let deleted_at_ms = val_i64(obj.get("deletedTime"));
    let url = val_str(obj.get("url"));
    let annotation = val_str(obj.get("annotation"));
    let tags = val_str_list(obj.get("tags"));
    let raw_folders = val_str_list(obj.get("folders"));
    let (dominant_rgb, palettes_json) = clean_palettes(obj.get("palettes"));

    // Split valid vs dangling folder IDs so FK constraints stay 100% intact with zero data loss.
    let mut folders = Vec::with_capacity(raw_folders.len());
    let mut seen_f = HashSet::with_capacity(raw_folders.len());
    let mut dangling_folders = Vec::new();
    for fid in raw_folders {
        if valid_folder_ids.contains(&fid) {
            if seen_f.insert(fid.clone()) {
                folders.push(fid);
            }
        } else if !fid.is_empty() {
            dangling_folders.push(fid);
        }
    }

    // Collect unknown Eagle metadata fields into `extra_json`.
    const KNOWN_ITEM_KEYS: &[&str] = &[
        "id",
        "name",
        "ext",
        "width",
        "height",
        "size",
        "duration",
        "btime",
        "mtime",
        "star",
        "isDeleted",
        "deletedTime",
        "url",
        "annotation",
        "tags",
        "folders",
        "palettes",
    ];
    let mut extra = Map::new();
    for (k, v) in obj {
        if !KNOWN_ITEM_KEYS.contains(&k.as_str()) {
            extra.insert(k.clone(), v.clone());
        }
    }
    if !dangling_folders.is_empty() {
        extra.insert(
            "_danglingFolders".into(),
            Value::Array(dangling_folders.into_iter().map(Value::String).collect()),
        );
    }

    // List files inside `<id>.info` once (supports regular files and macOS package dirs).
    let dir_entries: HashSet<String> = fs::read_dir(info_dir)
        .ok()
        .map(|rd| {
            rd.flatten()
                .filter_map(|e| e.file_name().to_str().map(str::to_string))
                .collect()
        })
        .unwrap_or_default();

    let orig_path = if ext_clean.is_empty() {
        None
    } else {
        resolve_child(info_dir, &format!("{name}.{ext_orig}"), Some(&dir_entries))
            .or_else(|| resolve_child(info_dir, &format!("{name}.{ext_clean}"), Some(&dir_entries)))
    };
    let thumb_path = resolve_child(info_dir, &format!("{name}_thumbnail.png"), Some(&dir_entries));

    let rel_path = managed_media_rel_path(&id, &name, &ext_clean);
    let mut fs_dev = None;
    let mut fs_ino = None;
    let mut file_mtime_ns = 0i64;
    let mut size_bytes = meta_size;
    let mut content_prefix_sha1 = None;
    let mut content_sha256 = None;
    let mut exif = None;
    let mut ai_meta = None;
    let mut domain_meta: Option<trove_store::AssetDomainMetaRow> = None;
    let mut copy_outcome = None;
    let mut reused_from_checkpoint = false;
    let mut sha256_verified = false;
    let mut disk_bytes = 0u64;
    let is_missing: bool;

    if let Some(ref src_orig) = orig_path {
        is_missing = false;
        let src_meta = fs::symlink_metadata(src_orig).ok();
        let src_is_dir = src_meta.as_ref().is_some_and(|m| m.is_dir());
        let src_file_len = src_meta.as_ref().map(|m| m.len()).unwrap_or(0);

        let placed_path = if let Some(stage_root) = staging_dir {
            let dst_media = stage_root.join("media").join(&rel_path);
            let can_reuse = resumed_ids.contains(&id)
                && dst_media.exists()
                && if src_is_dir {
                    dst_media.is_dir()
                } else {
                    fs::metadata(&dst_media)
                        .map(|m| m.is_file() && m.len() == src_file_len)
                        .unwrap_or(false)
                };
            if can_reuse {
                reused_from_checkpoint = true;
            } else {
                if dst_media.exists() {
                    if dst_media.is_dir() {
                        let _ = fs::remove_dir_all(&dst_media);
                    } else {
                        let _ = fs::remove_file(&dst_media);
                    }
                }
                match clone_fs::place_entry(src_orig, &dst_media, opts.file_mode) {
                    Ok(out) => copy_outcome = Some(out),
                    Err(e) => return ItemWorkResult::Fatal(MigrationError::Io(e)),
                }
            }
            Some(dst_media)
        } else {
            None
        };

        let stat_target = placed_path.as_deref().unwrap_or(src_orig.as_path());
        let (dev, ino, mt_ns, fsize) = stat_file_identity(stat_target);
        fs_dev = dev;
        fs_ino = ino;
        file_mtime_ns = mt_ns;
        if fsize > 0 {
            size_bytes = fsize.min(i64::MAX as u64) as i64;
            disk_bytes = fsize;
        }

        if !src_is_dir && !trove_store::is_cloud_evicted_path(src_orig) {
            // Single-pass header read (4–64 KiB) + streaming 64 KiB SHA-256:
            // populates `content_prefix_sha1` + `content_sha256` on all local migrated files
            // without reopening the source file; skips cloud-evicted placeholders.
            if let Ok(mut fh) = File::open(src_orig) {
                let want_probe = should_probe_meta(&ext_clean);
                let read_cap = if want_probe || opts.verify_sha256 {
                    HEADER_PROBE_BYTES
                } else {
                    8192
                };
                let mut buf = vec![0u8; read_cap];
                let mut filled = 0usize;
                while filled < read_cap {
                    match fh.read(&mut buf[filled..]) {
                        Ok(0) => break,
                        Ok(n) => filled += n,
                        Err(_) => break,
                    }
                }
                let head = &buf[..filled];
                content_prefix_sha1 = Some(clone_fs::prefix_sha1_from_slice(head));

                let read_whole_file = (filled as u64) >= fsize;

                if want_probe && filled >= 8 {
                    let mut probed: MediaMetaProbe = probe_bytes(head);
                    let jpeg_header_complete = matches!(ext_clean.as_str(), "jpg" | "jpeg")
                        && jpeg_reached_sos_or_eoi(head);
                    // For larger files where metadata chunks can sit beyond 64 KiB (e.g., PNG
                    // trailing tEXt after IDAT, HEIC/TIFF/WebP, or large APP1 JPEG), fall back
                    // to seeking `probe_file`.
                    if !read_whole_file
                        && !jpeg_header_complete
                        && ((ext_clean == "png" && probed.ai.is_none())
                            || (probed.exif.is_none() && probed.ai.is_none()))
                    {
                        let deep = probe_file(src_orig);
                        if probed.exif.is_none() {
                            probed.exif = deep.exif;
                        }
                        if probed.ai.is_none() {
                            probed.ai = deep.ai;
                        }
                    }
                    exif = probed.exif;
                    ai_meta = probed.ai;
                }

                // Always compute full CAS SHA-256 by continuing from the already-open file handle
                // in 64 KiB streaming chunks (0 extra open / 64 KiB constant memory).
                let src_hash_res: std::io::Result<[u8; 32]> = if read_whole_file {
                    Ok(clone_fs::sha256_from_slice(head))
                } else {
                    use sha2::Digest as _;
                    let mut hasher = sha2::Sha256::new();
                    hasher.update(head);
                    let mut stream_buf = [0u8; 65_536];
                    loop {
                        match fh.read(&mut stream_buf) {
                            Ok(0) => break,
                            Ok(n) => hasher.update(&stream_buf[..n]),
                            Err(e) => return ItemWorkResult::Fatal(MigrationError::Io(e)),
                        }
                    }
                    let d = hasher.finalize();
                    let mut out = [0u8; 32];
                    out.copy_from_slice(&d);
                    Ok(out)
                };
                match src_hash_res {
                    Ok(src_hash) => {
                        if opts.verify_sha256 {
                            if let Some(ref dst_media) = placed_path {
                                let dst_hash = match clone_fs::sha256_file(dst_media) {
                                    Ok(h) => h,
                                    Err(e) => return ItemWorkResult::Fatal(MigrationError::Io(e)),
                                };
                                if src_hash != dst_hash {
                                    return ItemWorkResult::Fatal(
                                        MigrationError::VerificationFailed(format!(
                                            "SHA-256 mismatch for item {id} ({rel_path})"
                                        )),
                                    );
                                }
                                sha256_verified = true;
                            }
                        }
                        content_sha256 = Some(src_hash.to_vec());
                    }
                    Err(e) if opts.verify_sha256 => {
                        return ItemWorkResult::Fatal(MigrationError::Io(e));
                    }
                    Err(_) => {}
                }
            }
            if matches!(
                ext_clean.as_str(),
                "ttf" | "otf" | "ttc" | "otc" | "woff" | "woff2"
            ) {
                let probe_path = placed_path.as_deref().unwrap_or(src_orig.as_path());
                let orig_fname = src_orig.file_name().and_then(|s| s.to_str());
                let v3 = trove_core::meta_probe::probe_file_v3_with_name(probe_path, orig_fname);
                if let Some(mut dm) = v3.domain_meta {
                    dm.asset_id = id.clone();
                    domain_meta = Some(dm);
                }
            }
        }
    } else {
        is_missing = !ext_clean.is_empty();
    }

    // Migrate custom Eagle thumbnail (`<name>_thumbnail.png`) -> `attachments/<shard2>/<id>_thumbnail.png`
    let mut thumb_rel_path = None;
    let mut thumb_max_dim = 0i64;
    let mut thumb_migrated = false;
    if let Some(ref src_thumb) = thumb_path {
        let shard = clone_fs::media_shard_hex(&id);
        let rel = format!("attachments/{shard}/{id}_thumbnail.png");
        let (tw, th) = image_dims_stdlib(src_thumb);
        thumb_max_dim = tw.max(th) as i64;
        if let Some(stage_root) = staging_dir {
            let dst_thumb = stage_root.join(&rel);
            let src_thumb_len = fs::metadata(src_thumb).map(|m| m.len()).unwrap_or(0);
            let can_reuse_thumb = resumed_ids.contains(&id)
                && fs::metadata(&dst_thumb)
                    .map(|m| m.is_file() && m.len() == src_thumb_len)
                    .unwrap_or(false);
            if can_reuse_thumb {
                thumb_rel_path = Some(rel);
                thumb_migrated = true;
            } else {
                if dst_thumb.exists() {
                    let _ = fs::remove_file(&dst_thumb);
                }
                match clone_fs::place_entry(src_thumb, &dst_thumb, opts.file_mode) {
                    Ok(_) => {
                        thumb_rel_path = Some(rel);
                        thumb_migrated = true;
                    }
                    Err(e) => return ItemWorkResult::Fatal(MigrationError::Io(e)),
                }
            }
        } else {
            thumb_rel_path = Some(rel);
            thumb_migrated = true;
        }
    }

    // Persist logical source context + original unprefixed stem so post-hoc `compound.reconcile`
    // can reconstruct RAW+JPG / PBR / image sequences / font families after Eagle migration.
    let source_stem = orig_path
        .as_ref()
        .and_then(|p| p.file_stem())
        .and_then(|s| s.to_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or(name.as_str())
        .to_string();
    let source_ctx = if folders.is_empty() {
        "eagle:root".to_string()
    } else {
        let mut sorted = folders.clone();
        sorted.sort();
        sorted.dedup();
        format!("eagle:folder:{}", sorted.join(","))
    };
    extra
        .entry(trove_store::EXTRA_KEY_SOURCE_CONTEXT.to_string())
        .or_insert_with(|| Value::String(source_ctx));
    extra
        .entry(trove_store::EXTRA_KEY_SOURCE_STEM.to_string())
        .or_insert_with(|| Value::String(source_stem));

    let extra_json = if extra.is_empty() {
        None
    } else {
        serde_json::to_string(&Value::Object(extra)).ok()
    };

    ItemWorkResult::Ready(Box::new(PreparedItem {
        id,
        rel_path,
        fs_dev,
        fs_ino,
        content_prefix_sha1,
        content_sha256,
        name,
        ext: ext_clean.clone(),
        mime: ext_to_mime(&ext_clean).map(str::to_string),
        width,
        height,
        size_bytes,
        duration_sec,
        btime_ms,
        mtime_ms,
        file_mtime_ns,
        star,
        is_deleted,
        deleted_at_ms,
        is_missing,
        url,
        annotation,
        dominant_rgb,
        palettes_json,
        thumb_rel_path,
        thumb_max_dim,
        extra_json,
        folders,
        tags,
        exif,
        ai_meta,
        domain_meta,
        copy_outcome,
        reused_from_checkpoint,
        thumb_migrated,
        sha256_verified,
        disk_bytes,
    }))
}

// ============================================================================
// Core Migration Orchestrator
// ============================================================================

fn run_migration(
    src_eagle_lib: &Path,
    dst_trovelib: &Path,
    state_dir: Option<&Path>,
    opts: MigrationOptions,
    progress: Option<&Arc<Mutex<MigrationProgress>>>,
    cancel_flag: Option<&Arc<AtomicBool>>,
    started: Instant,
) -> MigrateResult<MigrationReport> {
    check_cancel(cancel_flag)?;
    let now = now_ms();

    let effective_state_dir = state_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| state_dir_default(None));

    // Phase 1: Scan Eagle root metadata & item directories
    update_progress(progress, started, |g| {
        g.phase = MigrationPhase::Scanning;
        g.message = "Scanning Eagle library metadata...".to_string();
    });

    let root_meta = load_eagle_root_meta(src_eagle_lib, now);
    let valid_folder_ids: HashSet<String> =
        root_meta.folders.iter().map(|f| f.id.clone()).collect();

    let images_dir = src_eagle_lib.join("images");
    let mut info_dirs: Vec<(String, PathBuf)> = if images_dir.is_dir() {
        fs::read_dir(&images_dir)?
            .flatten()
            .filter_map(|e| {
                let name = e.file_name().to_str()?.to_string();
                if name.ends_with(".info") && e.file_type().is_ok_and(|t| t.is_dir()) {
                    Some((name, e.path()))
                } else {
                    None
                }
            })
            .collect()
    } else {
        Vec::new()
    };
    info_dirs.sort_by(|a, b| a.0.cmp(&b.0));

    let total_info_dirs = info_dirs.len();
    update_progress(progress, started, |g| {
        g.total_items = total_info_dirs;
        g.folder_count = root_meta.folders.len();
        g.smart_folder_count = root_meta.smart_folders.len();
    });
    check_cancel(cancel_flag)?;

    // Phase 2: Create or resume staging `<dst>.migrating/` and configure SQLite bulk PRAGMA
    let staging_dir = staging_path_for(dst_trovelib);
    let mut resumed_ids: HashSet<String> = HashSet::new();
    let mut staging_guard = if opts.dry_run {
        None
    } else {
        if opts.resume && staging_dir.is_dir() {
            if let Some(cp) = load_checkpoint(&staging_dir) {
                if !same_path(Path::new(&cp.src_path), src_eagle_lib) {
                    return Err(MigrationError::InvalidDestination(format!(
                        "existing migration checkpoint belongs to '{}' instead of '{}'",
                        cp.src_path,
                        src_eagle_lib.display()
                    )));
                }
                for cid in cp.completed_ids {
                    resumed_ids.insert(cid);
                }
            }
            // Rebuild fresh catalog.sqlite & manifest.json while keeping placed `media/` & `attachments/`.
            for fname in [
                "catalog.sqlite",
                "catalog.sqlite-wal",
                "catalog.sqlite-shm",
                "manifest.json",
                ".stignore",
            ] {
                let p = staging_dir.join(fname);
                if p.exists() {
                    let _ = fs::remove_file(&p);
                }
            }
        }
        Some(StagingGuard::new(staging_dir.clone()))
    };

    let mut store_opt: Option<Store> = if opts.dry_run {
        None
    } else {
        // Use WAL + wal_autocheckpoint(0) during bulk migration; enable Sync-Safe Mode cleanly at finalization.
        let store =
            Store::create_managed_with_options(&staging_dir, &root_meta.library_name, Some(false))?;
        // Bulk migration PRAGMA: disable per-1000-page WAL auto-checkpoint; checkpoint once at end.
        store.set_wal_autocheckpoint(0)?;
        clone_fs::precreate_media_shards(&staging_dir.join("media"))?;
        Some(store)
    };

    let library_id = store_opt
        .as_ref()
        .map(|s| s.library_id().to_string())
        .unwrap_or_else(|| "dry_run".to_string());

    let mut checkpoint_state = if !opts.dry_run {
        let cp = MigrationCheckpoint {
            version: 1,
            src_path: src_eagle_lib.to_string_lossy().into_owned(),
            dst_path: dst_trovelib.to_string_lossy().into_owned(),
            library_id: library_id.clone(),
            completed_ids: resumed_ids.iter().cloned().collect(),
            updated_at_ms: now_ms(),
        };
        let _ = save_checkpoint_atomic(&staging_dir, &cp);
        Some(cp)
    } else {
        None
    };

    update_progress(progress, started, |g| {
        g.phase = MigrationPhase::CloningMedia;
        g.library_id = Some(library_id.clone());
        g.message = format!(
            "Migrating {total_info_dirs} items ({})...",
            opts.file_mode.as_str()
        );
    });

    // Phase 3: Parallel chunked media placement + single-pass header EXIF/AI probe
    let mut prepared_items: Vec<PreparedItem> = Vec::with_capacity(total_info_dirs);
    let mut seen_item_ids: HashSet<String> = HashSet::with_capacity(total_info_dirs);
    let mut corrupt_items: Vec<String> = Vec::new();
    let mut cloned_files = 0usize;
    let mut hardlinked_files = 0usize;
    let mut copied_files = 0usize;
    let mut resumed_items = 0usize;
    let mut thumb_files_migrated = 0usize;
    let mut missing_files = 0usize;
    let mut deleted_items = 0usize;
    let mut exif_probed = 0usize;
    let mut ai_meta_probed = 0usize;
    let mut sha256_verified = 0usize;
    let mut total_bytes = 0u64;

    let stage_ref = if opts.dry_run {
        None
    } else {
        Some(staging_dir.as_path())
    };

    for chunk in info_dirs.chunks(ITEM_CHUNK_SIZE) {
        if is_cancelled(cancel_flag) {
            if opts.keep_checkpoint_on_cancel {
                if let Some(ref mut g) = staging_guard {
                    g.disarm();
                }
            }
            return Err(MigrationError::Cancelled);
        }
        let chunk_results: Vec<ItemWorkResult> = chunk
            .par_iter()
            .map(|(dname, dpath)| {
                prepare_single_item(
                    dname,
                    dpath,
                    stage_ref,
                    &valid_folder_ids,
                    &resumed_ids,
                    &opts,
                    now,
                    cancel_flag,
                )
            })
            .collect();

        for res in chunk_results {
            match res {
                ItemWorkResult::Cancelled => {
                    if opts.keep_checkpoint_on_cancel {
                        if let Some(ref mut g) = staging_guard {
                            g.disarm();
                        }
                    }
                    return Err(MigrationError::Cancelled);
                }
                ItemWorkResult::Fatal(err) => return Err(err),
                ItemWorkResult::Corrupt(msg) => {
                    corrupt_items.push(msg);
                }
                ItemWorkResult::Ready(item) => {
                    if !seen_item_ids.insert(item.id.clone()) {
                        corrupt_items.push(format!("duplicate item id: {}", item.id));
                        continue;
                    }
                    if item.reused_from_checkpoint {
                        resumed_items += 1;
                    }
                    match item.copy_outcome {
                        Some(CopyOutcome::Cloned) => cloned_files += 1,
                        Some(CopyOutcome::HardLinked) => hardlinked_files += 1,
                        Some(CopyOutcome::Copied) => copied_files += 1,
                        None => {}
                    }
                    if item.thumb_migrated {
                        thumb_files_migrated += 1;
                    }
                    if item.is_missing {
                        missing_files += 1;
                    }
                    if item.is_deleted {
                        deleted_items += 1;
                    }
                    if item.exif.is_some() {
                        exif_probed += 1;
                    }
                    if item.ai_meta.is_some() {
                        ai_meta_probed += 1;
                    }
                    if item.sha256_verified {
                        sha256_verified += 1;
                    }
                    total_bytes = total_bytes.saturating_add(item.disk_bytes);
                    if let Some(ref mut cp) = checkpoint_state {
                        if !resumed_ids.contains(&item.id) {
                            cp.completed_ids.push(item.id.clone());
                        }
                    }
                    prepared_items.push(*item);
                }
            }
        }

        if let Some(ref mut cp) = checkpoint_state {
            cp.updated_at_ms = now_ms();
            let _ = save_checkpoint_atomic(&staging_dir, cp);
        }

        update_progress(progress, started, |g| {
            g.processed_items = prepared_items.len();
            g.cloned_files = cloned_files;
            g.copied_files = copied_files;
            g.hardlinked_files = hardlinked_files;
            g.skipped_files = corrupt_items.len();
            g.missing_files = missing_files;
            g.processed_bytes = total_bytes;
            g.total_bytes = total_bytes;
        });
    }

    check_cancel(cancel_flag)?;

    // Build unified Eagle tag catalog (`historyTags` ∪ `starredTags` ∪ item tags)
    struct TagCatalogEntry {
        name: String,
        is_starred: bool,
        in_history: bool,
    }
    let mut tag_catalog: HashMap<String, TagCatalogEntry> = HashMap::new();
    for ht in &root_meta.history_tags {
        let t = ht.trim();
        let low = t.to_lowercase();
        if low.is_empty() {
            continue;
        }
        let e = tag_catalog.entry(low).or_insert_with(|| TagCatalogEntry {
            name: t.to_string(),
            is_starred: false,
            in_history: true,
        });
        e.in_history = true;
    }
    for st in &root_meta.starred_tags {
        let t = st.trim();
        let low = t.to_lowercase();
        if low.is_empty() {
            continue;
        }
        let e = tag_catalog.entry(low).or_insert_with(|| TagCatalogEntry {
            name: t.to_string(),
            is_starred: true,
            in_history: false,
        });
        e.is_starred = true;
    }
    for item in &prepared_items {
        for raw_t in &item.tags {
            let t = raw_t.trim();
            let low = t.to_lowercase();
            if low.is_empty() {
                continue;
            }
            let e = tag_catalog.entry(low).or_insert_with(|| TagCatalogEntry {
                name: t.to_string(),
                is_starred: false,
                in_history: true,
            });
            e.in_history = true;
        }
    }

    let source_items_count = prepared_items.len();
    let source_folders_count = root_meta.folders.len();
    let source_tags_count = tag_catalog.len();
    let source_smart_folders_count = root_meta.smart_folders.len();
    let source_tag_groups_count = root_meta.tag_groups.len();
    let source_saved_filters_count = root_meta.saved_filters.len();

    update_progress(progress, started, |g| {
        g.phase = MigrationPhase::WritingCatalog;
        g.tag_count = source_tags_count;
        g.message = format!("Writing SQLite catalog ({source_items_count} assets)...");
    });

    // Phase 4: Bulk ACID SQLite write transaction
    if let Some(ref mut store) = store_opt {
        let tx = store
            .conn_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)?;

        // Provenance metadata in `library_meta`
        {
            let mut stmt = tx.prepare(
                "INSERT INTO library_meta (key, value) VALUES (?1, ?2)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            )?;
            stmt.execute(params!["migrated_from_eagle", "1"])?;
            stmt.execute(params!["migrated_at_ms", now.to_string()])?;
            if let Some(ref ver) = root_meta.app_version {
                stmt.execute(params!["eagle_application_version", ver])?;
            }
            if let Some(mt) = root_meta.modification_time {
                stmt.execute(params!["eagle_modification_time", mt.to_string()])?;
            }
        }

        // Folders (pre-order guarantees parent exists before children)
        {
            let mut stmt = tx.prepare(
                "INSERT INTO folders (
                    id, parent_id, name, description, icon, icon_color, source, fs_rel_dir,
                    sort_order, order_by, sort_increase, password_hash, password_tips,
                    ai_indexing_allowed, mcp_visible, cloud_ai_allowed, blueprint_json,
                    created_at_ms, updated_at_ms, extra_json
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, 'virtual', NULL, ?7, ?8, ?9, ?10, ?11, 1, 1, 0, NULL, ?12, ?13, ?14)",
            )?;
            for f in &root_meta.folders {
                stmt.execute(params![
                    f.id,
                    f.parent_id,
                    f.name,
                    f.description,
                    f.icon,
                    f.icon_color,
                    f.sort_order,
                    f.order_by,
                    i64::from(f.sort_increase),
                    f.password_hash,
                    f.password_tips,
                    f.created_at_ms,
                    f.updated_at_ms,
                    f.extra_json,
                ])?;
            }
        }

        // Smart folders
        {
            let mut stmt = tx.prepare(
                "INSERT INTO smart_folders (
                    id, parent_id, name, icon, icon_color, description, conditions_json, sort_order, updated_at_ms
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            )?;
            for sf in &root_meta.smart_folders {
                stmt.execute(params![
                    sf.id,
                    sf.parent_id,
                    sf.name,
                    sf.icon,
                    sf.icon_color,
                    sf.description,
                    sf.conditions_json,
                    sf.sort_order,
                    sf.updated_at_ms,
                ])?;
            }
        }

        // Saved filters
        {
            let mut stmt = tx.prepare(
                "INSERT INTO saved_filters (id, name, rule_json, sort_order, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
            )?;
            for sf in &root_meta.saved_filters {
                stmt.execute(params![
                    sf.id,
                    sf.name,
                    sf.rule_json,
                    sf.sort_order,
                    sf.updated_at_ms,
                ])?;
            }
        }

        // Tag groups + members
        {
            let mut stmt_g = tx.prepare(
                "INSERT INTO tag_groups (id, name, color, description, sort_order)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
            )?;
            let mut stmt_m = tx.prepare(
                "INSERT OR IGNORE INTO tag_group_members (group_id, tag_name_lower, sort_order)
                 VALUES (?1, ?2, ?3)",
            )?;
            for tg in &root_meta.tag_groups {
                stmt_g.execute(params![tg.id, tg.name, tg.color, tg.description, tg.sort_order])?;
                for (midx, low) in tg.members_lower.iter().enumerate() {
                    stmt_m.execute(params![tg.id, low, midx as i64])?;
                }
            }
        }

        // Tags (pre-insert entire catalog and map `name_lower -> tag_id` in RAM)
        let mut tag_id_by_lower: HashMap<String, i64> = HashMap::with_capacity(tag_catalog.len());
        {
            let mut stmt = tx.prepare(
                "INSERT INTO tags (name, name_lower, is_starred, in_history, color, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, NULL, ?5)",
            )?;
            let mut sorted_keys: Vec<&String> = tag_catalog.keys().collect();
            sorted_keys.sort();
            for low in sorted_keys {
                let entry = &tag_catalog[low];
                stmt.execute(params![
                    entry.name,
                    low,
                    i64::from(entry.is_starred),
                    i64::from(entry.in_history),
                    now,
                ])?;
                let tid = tx.last_insert_rowid();
                tag_id_by_lower.insert(low.clone(), tid);
            }
        }

        // Assets + asset_folders + asset_tags + asset_exif + asset_ai_meta
        {
            let mut stmt_asset = tx.prepare(
                "INSERT INTO assets (
                    id, root_id, rel_path, fs_dev, fs_ino, content_prefix_sha1, content_sha256,
                    name, ext, mime, width, height, size_bytes, duration_sec, btime_ms, mtime_ms,
                    file_mtime_ns, star, triage, is_deleted, deleted_at_ms, is_missing, url,
                    annotation, dominant_rgb, palettes_json, thumb_rel_path, thumb_max_dim,
                    ai_privacy, extra_json
                 ) VALUES (
                    ?1, 'managed', ?2, ?3, ?4, ?5, ?6,
                    ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14, ?15,
                    ?16, ?17, 0, ?18, ?19, ?20, ?21,
                    ?22, ?23, ?24, ?25, ?26,
                    0, ?27
                 )",
            )?;
            let mut stmt_af = tx.prepare(
                "INSERT OR IGNORE INTO asset_folders (asset_id, folder_id, added_at_ms)
                 VALUES (?1, ?2, ?3)",
            )?;
            let mut stmt_at = tx.prepare(
                "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow)
                 VALUES (?1, ?2, 0)",
            )?;
            let mut stmt_exif = tx.prepare(
                "INSERT INTO asset_exif (
                    asset_id, camera, lens, iso, aperture, focal_length, shutter_sec,
                    taken_at_ms, orientation, color_space, gps_lat, gps_lon, raw_exif_json
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, NULL)",
            )?;
            let mut stmt_ai = tx.prepare(
                "INSERT INTO asset_ai_meta (
                    asset_id, generator, prompt, negative_prompt, model_name, model_hash,
                    sampler, scheduler, seed, steps, cfg_scale, loras_json, workflow_json, raw_params_text
                 ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12, ?13, ?14)",
            )?;

            for item in &prepared_items {
                stmt_asset.execute(params![
                    item.id,
                    item.rel_path,
                    item.fs_dev,
                    item.fs_ino,
                    item.content_prefix_sha1,
                    item.content_sha256,
                    item.name,
                    item.ext,
                    item.mime,
                    item.width,
                    item.height,
                    item.size_bytes,
                    item.duration_sec,
                    item.btime_ms,
                    item.mtime_ms,
                    item.file_mtime_ns,
                    item.star,
                    i64::from(item.is_deleted),
                    item.deleted_at_ms,
                    i64::from(item.is_missing),
                    item.url,
                    item.annotation,
                    item.dominant_rgb,
                    item.palettes_json,
                    item.thumb_rel_path,
                    item.thumb_max_dim,
                    item.extra_json,
                ])?;

                for fid in &item.folders {
                    stmt_af.execute(params![item.id, fid, item.btime_ms])?;
                }

                for raw_t in &item.tags {
                    let low = raw_t.trim().to_lowercase();
                    if let Some(&tid) = tag_id_by_lower.get(&low) {
                        stmt_at.execute(params![item.id, tid])?;
                    }
                }

                if let Some(ref ex) = item.exif {
                    stmt_exif.execute(params![
                        item.id,
                        ex.camera,
                        ex.lens,
                        ex.iso,
                        ex.aperture,
                        ex.focal_length,
                        ex.shutter_sec,
                        ex.taken_at_ms,
                        ex.orientation.map(i64::from),
                        ex.color_space,
                        ex.gps_lat,
                        ex.gps_lon,
                    ])?;
                }

                if let Some(ref ai) = item.ai_meta {
                    let loras_json = if ai.loras.is_empty() {
                        None
                    } else {
                        serde_json::to_string(&ai.loras).ok()
                    };
                    stmt_ai.execute(params![
                        item.id,
                        ai.generator,
                        ai.prompt,
                        ai.negative_prompt,
                        ai.model_name,
                        ai.model_hash,
                        ai.sampler,
                        ai.scheduler,
                        ai.seed,
                        ai.steps,
                        ai.cfg_scale,
                        loras_json,
                        ai.workflow_json,
                        ai.raw_params_text,
                    ])?;
                }
                if let Some(ref dm) = item.domain_meta {
                    let _ = trove_store::compound_reconcile::upsert_domain_meta_in_tx(
                        &tx,
                        &item.id,
                        dm,
                        now_ms(),
                    );
                }
            }
        }

        tx.commit()?;
    }

    check_cancel(cancel_flag)?;

    // Capture Eagle-origin tag count in DB before shadow-only tags are added by `state_migrate`.
    let db_eagle_tags_before_state: usize = if let Some(ref store) = store_opt {
        store
            .conn()
            .query_row("SELECT COUNT(*) FROM tags", [], |r| r.get::<_, i64>(0))? as usize
    } else {
        source_tags_count
    };

    // Phase 5: Inherit `STATE_DIR` metadata into SQLite (`v7_meta`, `ocr`, `people`/`asset_people`)
    update_progress(progress, started, |g| {
        g.phase = MigrationPhase::MigratingState;
        g.message = "Inheriting v7 workflow metadata, OCR, and AI caches...".to_string();
    });

    let (mut state_report, state_clone_plan) = state_migrate::migrate_state_into_sqlite(
        store_opt.as_mut(),
        src_eagle_lib,
        &effective_state_dir,
        &library_id,
        &seen_item_ids,
        &valid_folder_ids,
        opts.migrate_ai_cache,
    )?;

    check_cancel(cancel_flag)?;

    // Phase 6: Source vs Target parity verification + single `PRAGMA wal_checkpoint(TRUNCATE)`
    update_progress(progress, started, |g| {
        g.phase = MigrationPhase::Verifying;
        g.message = "Verifying catalog parity and checkpointing WAL...".to_string();
    });

    let verification = if let Some(ref mut store) = store_opt {
        let conn = store.conn();
        let target_items =
            conn.query_row("SELECT COUNT(*) FROM assets", [], |r| r.get::<_, i64>(0))? as usize;
        let target_folders =
            conn.query_row("SELECT COUNT(*) FROM folders", [], |r| r.get::<_, i64>(0))? as usize;
        let target_tags =
            conn.query_row("SELECT COUNT(*) FROM tags", [], |r| r.get::<_, i64>(0))? as usize;
        let target_smart_folders = conn.query_row(
            "SELECT COUNT(*) FROM smart_folders",
            [],
            |r| r.get::<_, i64>(0),
        )? as usize;
        let target_tag_groups = conn.query_row(
            "SELECT COUNT(*) FROM tag_groups",
            [],
            |r| r.get::<_, i64>(0),
        )? as usize;
        let target_saved_filters = conn.query_row(
            "SELECT COUNT(*) FROM saved_filters",
            [],
            |r| r.get::<_, i64>(0),
        )? as usize;

        let ok = target_items == source_items_count
            && target_folders == source_folders_count
            && db_eagle_tags_before_state == source_tags_count
            && target_tags >= source_tags_count
            && target_smart_folders == source_smart_folders_count
            && target_tag_groups == source_tag_groups_count
            && target_saved_filters == source_saved_filters_count;

        let v = VerificationCounts {
            source_items: source_items_count,
            target_items,
            source_folders: source_folders_count,
            target_folders,
            source_tags: source_tags_count,
            target_tags,
            source_smart_folders: source_smart_folders_count,
            target_smart_folders,
            source_tag_groups: source_tag_groups_count,
            target_tag_groups,
            source_saved_filters: source_saved_filters_count,
            target_saved_filters,
            verified_ok: ok,
        };

        if !ok {
            return Err(MigrationError::VerificationFailed(format!(
                "count mismatch: items {target_items}/{source_items_count}, folders {target_folders}/{source_folders_count}, tags {db_eagle_tags_before_state}/{source_tags_count} (total {target_tags}), smart_folders {target_smart_folders}/{source_smart_folders_count}, tag_groups {target_tag_groups}/{source_tag_groups_count}, saved_filters {target_saved_filters}/{source_saved_filters_count}"
            )));
        }

        // Single final WAL truncate checkpoint before atomic rename.
        store.checkpoint(true)?;
        let effective_sync_safe = opts
            .sync_safe_mode
            .unwrap_or_else(|| trove_store::is_cloud_synced_path(dst_trovelib));
        if effective_sync_safe {
            store.set_sync_safe_mode(true)?;
        } else if opts.sync_safe_mode == Some(false) {
            store.set_sync_safe_mode(false)?;
        }
        v
    } else {
        VerificationCounts {
            source_items: source_items_count,
            target_items: source_items_count,
            source_folders: source_folders_count,
            target_folders: source_folders_count,
            source_tags: source_tags_count,
            target_tags: source_tags_count,
            source_smart_folders: source_smart_folders_count,
            target_smart_folders: source_smart_folders_count,
            source_tag_groups: source_tag_groups_count,
            target_tag_groups: source_tag_groups_count,
            source_saved_filters: source_saved_filters_count,
            target_saved_filters: source_saved_filters_count,
            verified_ok: true,
        }
    };

    // Close SQLite connection cleanly before atomic rename.
    drop(store_opt);
    check_cancel(cancel_flag)?;

    // Phase 7: Clone out-of-library STATE_DIR derived caches + atomic rename to `<dst>.trovelib`
    update_progress(progress, started, |g| {
        g.phase = MigrationPhase::Committing;
        g.message = "Committing native .trovelib package...".to_string();
    });

    if !opts.dry_run {
        remove_checkpoint_files(&staging_dir);
        let created_state_paths = state_migrate::execute_state_clone_plan(
            &state_clone_plan,
            &effective_state_dir,
            &library_id,
            opts.file_mode,
            &mut state_report,
        );

        if let Err(e) = fs::rename(&staging_dir, dst_trovelib) {
            state_migrate::rollback_created_state_paths(&created_state_paths);
            return Err(MigrationError::Io(e));
        }

        if let Some(ref mut guard) = staging_guard {
            guard.disarm();
        }
    }

    let mut warnings = root_meta.warnings;
    warnings.extend(state_report.warnings.clone());

    let report = MigrationReport {
        ok: true,
        dry_run: opts.dry_run,
        src_path: src_eagle_lib.to_string_lossy().into_owned(),
        dst_path: dst_trovelib.to_string_lossy().into_owned(),
        library_id,
        library_name: root_meta.library_name,
        file_mode: opts.file_mode,
        total_items: total_info_dirs,
        migrated_items: source_items_count,
        deleted_items,
        skipped_items: corrupt_items.len(),
        corrupt_items,
        cloned_files,
        hardlinked_files,
        copied_files,
        resumed_items,
        thumb_files_migrated,
        missing_files,
        exif_probed,
        ai_meta_probed,
        sha256_verified,
        total_bytes,
        folders_migrated: source_folders_count,
        tags_migrated: verification.target_tags,
        tag_groups_migrated: source_tag_groups_count,
        smart_folders_migrated: source_smart_folders_count,
        saved_filters_migrated: source_saved_filters_count,
        state_migration: state_report,
        verification,
        elapsed_ms: started.elapsed().as_millis() as u64,
        warnings,
    };

    Ok(report)
}

/// Captured result of running the shared `trove-migrate` / `trove migrate` CLI driver.
#[derive(Debug, Clone)]
pub struct MigrateCliRun {
    pub exit_code: u8,
    pub stdout: String,
    pub stderr: String,
}

impl MigrateCliRun {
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
                stdout: serde_json::json!({ "ok": false, "error": m }).to_string(),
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

/// Shared CLI argument parser and dispatcher used by both `trove-migrate` and `trove migrate`.
pub fn run_migrate_cli(args: &[String], prog_name: &str) -> MigrateCliRun {
    let usage = format!(
        "Usage: {prog_name} --from <Old.library|InPlaceDir|Pack.eaglepack|Pack.trovepack> --to <New.trovelib> [OPTIONS]\n\
         \n\
         Options:\n\
           --from <PATH>        Source Eagle .library, In-Place folder, .eaglepack, or .trovepack (read-only)\n\
           --to <PATH>          Destination .trovelib package path (creates new, or merges for .eaglepack/.trovepack)\n\
           --inplace            Treat --from as an In-Place folder library to archive into .trovelib\n\
           --mode <MODE>        File placement mode: clonefile (default) | hardlink | copy\n\
           --state-dir <PATH>   Override Trove STATE_DIR for v7_meta/OCR/AI/phash/watch-state cache inheritance\n\
           --no-ai-cache        Skip migrating semantic/facecache/vision/L0/phash/watch-state caches\n\
           --verify-sha256      Compute and verify SHA-256 digests of migrated media files\n\
           --resume             Resume an interrupted Eagle migration from existing .migrating checkpoint\n\
           --merge              For .trovepack, merge into an existing .trovelib destination\n\
           --dry-run            Scan and validate without writing destination files\n\
           --json               Print report as JSON to stdout\n\
           -h, --help           Show this help message"
    );

    if args.is_empty() {
        return MigrateCliRun {
            exit_code: 2,
            stdout: String::new(),
            stderr: usage,
        };
    }

    let take_val = |idx: &mut usize, inline: Option<&str>, flag: &str| -> Result<String, String> {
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
    };

    let mut from: Option<PathBuf> = None;
    let mut to: Option<PathBuf> = None;
    let mut state_dir: Option<PathBuf> = None;
    let mut opts = MigrationOptions::default();
    let mut as_json = false;
    let mut force_inplace = false;
    let mut merge_pack = false;

    let mut i = 0usize;
    while i < args.len() {
        let raw = args[i].as_str();
        let (flag, inline) = match raw.split_once('=') {
            Some((k, v)) if k.starts_with("--") => (k, Some(v)),
            _ => (raw, None),
        };
        match flag {
            "-h" | "--help" => return MigrateCliRun::ok(usage),
            "--from" => match take_val(&mut i, inline, "--from") {
                Ok(v) => from = Some(PathBuf::from(v)),
                Err(msg) => return MigrateCliRun::err(2, msg, as_json),
            },
            "--to" => match take_val(&mut i, inline, "--to") {
                Ok(v) => to = Some(PathBuf::from(v)),
                Err(msg) => return MigrateCliRun::err(2, msg, as_json),
            },
            "--mode" => match take_val(&mut i, inline, "--mode") {
                Ok(v) => match FileCopyMode::parse(&v) {
                    Some(m) => opts.file_mode = m,
                    None => {
                        return MigrateCliRun::err(
                            2,
                            format!("error: invalid --mode '{v}' (expected clonefile|hardlink|copy)"),
                            as_json,
                        );
                    }
                },
                Err(msg) => return MigrateCliRun::err(2, msg, as_json),
            },
            "--state-dir" => match take_val(&mut i, inline, "--state-dir") {
                Ok(v) => state_dir = Some(PathBuf::from(v)),
                Err(msg) => return MigrateCliRun::err(2, msg, as_json),
            },
            "--inplace" => force_inplace = true,
            "--no-ai-cache" => opts.migrate_ai_cache = false,
            "--verify-sha256" => opts.verify_sha256 = true,
            "--resume" => opts.resume = true,
            "--merge" => merge_pack = true,
            "--dry-run" => opts.dry_run = true,
            "--json" => as_json = true,
            other => {
                return MigrateCliRun::err(
                    2,
                    format!("error: unknown argument '{other}'\n\n{usage}"),
                    as_json,
                );
            }
        }
        i += 1;
    }

    let (Some(src), Some(dst)) = (from, to) else {
        return MigrateCliRun::err(
            2,
            format!("error: both --from and --to are required\n\n{usage}"),
            as_json,
        );
    };

    fn emit_json<T: Serialize>(val: &T) -> MigrateCliRun {
        match serde_json::to_string_pretty(val) {
            Ok(s) => MigrateCliRun::ok(s),
            Err(e) => MigrateCliRun::err(1, format!("error serializing report: {e}"), false),
        }
    }

    if is_trovepack_file(&src) {
        return match unpack_trovepack_to_trovelib(
            &src,
            &dst,
            TroveUnpackOptions {
                merge_into_existing: merge_pack,
                dry_run: opts.dry_run,
            },
        ) {
            Ok(report) => {
                if as_json {
                    emit_json(&report)
                } else {
                    MigrateCliRun::ok(format!(
                        "Unpacked trovepack '{}' -> '{}' ({} items, {} folders, {} SHA-256 verified) in {} ms",
                        report.src_path,
                        report.dst_path,
                        report.item_count,
                        report.folder_count,
                        report.sha256_verified,
                        report.elapsed_ms,
                    ))
                }
            }
            Err(err) => MigrateCliRun::err(1, format!("TrovePack unpack failed: {err}"), as_json),
        };
    }

    if is_eaglepack_file(&src) {
        return match import_eaglepack_to_trovelib(&src, &dst, opts) {
            Ok(report) => {
                if as_json {
                    emit_json(&report)
                } else {
                    MigrateCliRun::ok(format!(
                        "Imported eaglepack '{}' -> '{}' ({} items, {} folders, {} tags, {} missing) in {} ms",
                        report.src_path,
                        report.dst_path,
                        report.imported_items,
                        report.folders_created,
                        report.tags_imported,
                        report.missing_files,
                        report.elapsed_ms,
                    ))
                }
            }
            Err(err) => MigrateCliRun::err(1, format!("EaglePack import failed: {err}"), as_json),
        };
    }

    let is_eagle_dir = src.join("metadata.json").is_file() && src.join("images").is_dir();
    let res = if force_inplace || (!is_eagle_dir && src.is_dir()) {
        migrate_inplace_to_trovelib(&src, &dst, state_dir.as_deref(), opts)
    } else {
        migrate_eagle_to_trovelib(&src, &dst, state_dir.as_deref(), opts)
    };

    match res {
        Ok(report) => {
            if as_json {
                emit_json(&report)
            } else {
                MigrateCliRun::ok(format!(
                    "Migrated '{}' -> '{}' ({} items: {} cloned, {} hardlinked, {} copied, {} resumed, {} missing; {} folders, {} tags, {} smart folders) in {} ms",
                    report.src_path,
                    report.dst_path,
                    report.migrated_items,
                    report.cloned_files,
                    report.hardlinked_files,
                    report.copied_files,
                    report.resumed_items,
                    report.missing_files,
                    report.folders_migrated,
                    report.tags_migrated,
                    report.smart_folders_migrated,
                    report.elapsed_ms,
                ))
            }
        }
        Err(err) => MigrateCliRun::err(1, format!("Migration failed: {err}"), as_json),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;
    use std::time::SystemTime;

    fn temp_test_dir(tag: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let p = std::env::temp_dir().join(format!(
            "trove_migrate_test_{tag}_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&p);
        fs::create_dir_all(&p).unwrap();
        p
    }

    /// Minimal valid 1x1 PNG with an embedded A1111 `tEXt` parameters chunk so `meta_probe`
    /// extracts `asset_ai_meta` during migration.
    fn make_png_with_ai_text(params_text: &str) -> Vec<u8> {
        fn crc32(data: &[u8]) -> u32 {
            let mut crc: u32 = 0xFFFF_FFFF;
            for &b in data {
                crc ^= b as u32;
                for _ in 0..8 {
                    if (crc & 1) != 0 {
                        crc = (crc >> 1) ^ 0xEDB8_8320;
                    } else {
                        crc >>= 1;
                    }
                }
            }
            !crc
        }
        fn push_chunk(out: &mut Vec<u8>, typ: &[u8; 4], body: &[u8]) {
            out.extend_from_slice(&(body.len() as u32).to_be_bytes());
            let start = out.len();
            out.extend_from_slice(typ);
            out.extend_from_slice(body);
            let crc = crc32(&out[start..]);
            out.extend_from_slice(&crc.to_be_bytes());
        }
        let mut out = Vec::new();
        out.extend_from_slice(b"\x89PNG\r\n\x1a\n");
        let ihdr: [u8; 13] = [
            0, 0, 0, 1, // width = 1
            0, 0, 0, 1, // height = 1
            8, 2, 0, 0, 0,
        ];
        push_chunk(&mut out, b"IHDR", &ihdr);
        let mut text_body = Vec::new();
        text_body.extend_from_slice(b"parameters\0");
        text_body.extend_from_slice(params_text.as_bytes());
        push_chunk(&mut out, b"tEXt", &text_body);
        // Minimal zlib stream for 1x1 RGB row (filter 0 + 3 bytes)
        let idat: [u8; 12] = [
            0x78, 0x01, 0x63, 0x60, 0x60, 0x60, 0x00, 0x00, 0x00, 0x05, 0x00, 0x01,
        ];
        push_chunk(&mut out, b"IDAT", &idat);
        push_chunk(&mut out, b"IEND", &[]);
        out
    }

    /// Minimal valid JPEG with APP1 EXIF IFD containing camera Make/Model and ISO.
    fn make_jpeg_with_exif() -> Vec<u8> {
        let mut tiff = Vec::new();
        // Little-endian TIFF header
        tiff.extend_from_slice(b"II");
        tiff.extend_from_slice(&42u16.to_le_bytes());
        tiff.extend_from_slice(&8u32.to_le_bytes()); // IFD0 offset = 8
        // IFD0: 3 entries (Make, Model, ExifIFD) -> 2 + 3*12 + 4 = 42 bytes -> ends at offset 50
        tiff.extend_from_slice(&3u16.to_le_bytes());
        let make = b"Fujifilm\0"; // 9 bytes at offset 50
        let model = b"X-T5\0"; // 5 bytes at offset 60
        let exif_ifd_off = 68u32;
        // Entry 1: Make (0x010F), ASCII (2), count 9, off 50
        tiff.extend_from_slice(&0x010Fu16.to_le_bytes());
        tiff.extend_from_slice(&2u16.to_le_bytes());
        tiff.extend_from_slice(&(make.len() as u32).to_le_bytes());
        tiff.extend_from_slice(&50u32.to_le_bytes());
        // Entry 2: Model (0x0110), ASCII (2), count 5, off 60
        tiff.extend_from_slice(&0x0110u16.to_le_bytes());
        tiff.extend_from_slice(&2u16.to_le_bytes());
        tiff.extend_from_slice(&(model.len() as u32).to_le_bytes());
        tiff.extend_from_slice(&60u32.to_le_bytes());
        // Entry 3: ExifIFD (0x8769), LONG (4), count 1, val exif_ifd_off
        tiff.extend_from_slice(&0x8769u16.to_le_bytes());
        tiff.extend_from_slice(&4u16.to_le_bytes());
        tiff.extend_from_slice(&1u32.to_le_bytes());
        tiff.extend_from_slice(&exif_ifd_off.to_le_bytes());
        // Next IFD offset = 0
        tiff.extend_from_slice(&0u32.to_le_bytes());
        assert_eq!(tiff.len(), 50);
        tiff.extend_from_slice(make);
        tiff.resize(60, 0);
        tiff.extend_from_slice(model);
        tiff.resize(exif_ifd_off as usize, 0);
        // Exif IFD: 1 entry (ISO 0x8827 = 400)
        tiff.extend_from_slice(&1u16.to_le_bytes());
        tiff.extend_from_slice(&0x8827u16.to_le_bytes());
        tiff.extend_from_slice(&3u16.to_le_bytes()); // SHORT
        tiff.extend_from_slice(&1u32.to_le_bytes());
        tiff.extend_from_slice(&400u16.to_le_bytes());
        tiff.extend_from_slice(&0u16.to_le_bytes());
        tiff.extend_from_slice(&0u32.to_le_bytes());

        let mut app1 = Vec::new();
        app1.extend_from_slice(b"Exif\0\0");
        app1.extend_from_slice(&tiff);
        let seg_len = (app1.len() + 2) as u16;

        let mut jpeg = Vec::new();
        jpeg.extend_from_slice(&[0xFF, 0xD8]); // SOI
        jpeg.extend_from_slice(&[0xFF, 0xE1]); // APP1
        jpeg.extend_from_slice(&seg_len.to_be_bytes());
        jpeg.extend_from_slice(&app1);
        jpeg.extend_from_slice(&[0xFF, 0xD9]); // EOI
        jpeg
    }

    fn snapshot_tree_digests(root: &Path) -> BTreeMap<String, Vec<u8>> {
        fn walk(base: &Path, cur: &Path, out: &mut BTreeMap<String, Vec<u8>>) {
            let mut entries: Vec<_> = fs::read_dir(cur).unwrap().flatten().collect();
            entries.sort_by_key(|e| e.file_name());
            for e in entries {
                let p = e.path();
                let rel = p
                    .strip_prefix(base)
                    .unwrap()
                    .to_string_lossy()
                    .into_owned();
                if p.is_dir() {
                    out.insert(format!("{rel}/"), Vec::new());
                    walk(base, &p, out);
                } else {
                    out.insert(rel, fs::read(&p).unwrap());
                }
            }
        }
        let mut out = BTreeMap::new();
        walk(root, root, &mut out);
        out
    }

    fn build_synthetic_eagle_library(root: &Path, state_dir: &Path) -> PathBuf {
        let lib = root.join("DesignAssets.library");
        fs::create_dir_all(lib.join("images")).unwrap();

        // Root metadata.json: nested folder tree, smartFolders, tagsGroups
        let meta_json = serde_json::json!({
            "name": "Design Assets",
            "applicationVersion": "4.0.0",
            "modificationTime": 1700000000000i64,
            "folders": [
                {
                    "id": "FLD_ROOT",
                    "name": "Projects",
                    "description": "All projects",
                    "icon": "folder",
                    "iconColor": "#3b82f6",
                    "orderBy": "NAME",
                    "sortIncrease": false,
                    "password": "hashed_secret",
                    "passwordTips": "hint",
                    "modificationTime": 1700000001000i64,
                    "customFolderExtra": 42,
                    "children": [
                        {
                            "id": "FLD_CHILD",
                            "name": "Poster",
                            "description": "Posters",
                            "icon": "star",
                            "iconColor": "#ef4444",
                            "orderBy": "GLOBAL",
                            "sortIncrease": true,
                            "password": "",
                            "passwordTips": "",
                            "modificationTime": 1700000002000i64,
                            "children": []
                        }
                    ]
                }
            ],
            "smartFolders": [
                {
                    "id": "SF_5STAR",
                    "name": "Five Star",
                    "icon": "sparkle",
                    "iconColor": "#f59e0b",
                    "description": "Top picks",
                    "modificationTime": 1700000003000i64,
                    "conditions": [
                        {"match": "AND", "rules": [{"property": "rating", "method": "equal", "value": 5}]}
                    ],
                    "children": []
                }
            ],
            "tagsGroups": [
                {
                    "id": "TG_STYLE",
                    "name": "Styles",
                    "color": "blue",
                    "description": "Visual styles",
                    "tags": ["Minimal", "Cyberpunk"]
                }
            ]
        });
        fs::write(
            lib.join("metadata.json"),
            serde_json::to_vec_pretty(&meta_json).unwrap(),
        )
        .unwrap();

        let tags_json = serde_json::json!({
            "historyTags": ["Minimal", "ArchiveOnly"],
            "starredTags": ["Minimal", "StarredOnly"]
        });
        fs::write(
            lib.join("tags.json"),
            serde_json::to_vec_pretty(&tags_json).unwrap(),
        )
        .unwrap();

        let saved_filters = serde_json::json!([
            {
                "id": "SVF_1",
                "name": "Hero Shots",
                "modificationTime": 1700000004000i64,
                "rule": {"q": "hero", "f": {"star": 5}}
            }
        ]);
        fs::write(
            lib.join("saved-filters.json"),
            serde_json::to_vec_pretty(&saved_filters).unwrap(),
        )
        .unwrap();

        // Item 1: PNG with AI prompt metadata, thumbnail, $$hashKey palette leak, unknown field
        let png_bytes = make_png_with_ai_text(
            "cyberpunk neon city, masterpiece\nNegative prompt: blurry, lowres\nSteps: 28, Sampler: Euler a, CFG scale: 7.5, Seed: 123456, Model: flux1-dev",
        );
        let d1 = lib.join("images/ITEM_AI_01.info");
        fs::create_dir_all(&d1).unwrap();
        fs::write(d1.join("Hero Poster.png"), &png_bytes).unwrap();
        fs::write(d1.join("Hero Poster_thumbnail.png"), &png_bytes).unwrap();
        fs::write(
            d1.join("metadata.json"),
            serde_json::to_vec_pretty(&serde_json::json!({
                "id": "ITEM_AI_01",
                "name": "Hero Poster",
                "ext": "png",
                "width": 1920,
                "height": 1080,
                "size": png_bytes.len(),
                "btime": 1700000010000i64,
                "mtime": 1700000020000i64,
                "star": 5,
                "url": "https://example.com/poster",
                "annotation": "Main key visual",
                "tags": ["Minimal", "Cyberpunk"],
                "folders": ["FLD_CHILD", "GHOST_DELETED_FOLDER"],
                "palettes": [
                    {"color": [17, 34, 51], "ratio": 65.5, "$$hashKey": "object:101"},
                    {"color": [240, 240, 240], "ratio": 34.5, "$$hashKey": "object:102"}
                ],
                "unknownVendorFlag": "preserve-me"
            }))
            .unwrap(),
        )
        .unwrap();

        // Item 2: JPEG with camera EXIF metadata
        let jpg_bytes = make_jpeg_with_exif();
        let d2 = lib.join("images/ITEM_EXIF_02.info");
        fs::create_dir_all(&d2).unwrap();
        fs::write(d2.join("Street Shot.jpg"), &jpg_bytes).unwrap();
        fs::write(
            d2.join("metadata.json"),
            serde_json::to_vec_pretty(&serde_json::json!({
                "id": "ITEM_EXIF_02",
                "name": "Street Shot",
                "ext": "jpg",
                "width": 4000,
                "height": 3000,
                "size": jpg_bytes.len(),
                "btime": 1700000030000i64,
                "mtime": 1700000040000i64,
                "star": 4,
                "tags": ["Street"],
                "folders": ["FLD_ROOT"]
            }))
            .unwrap(),
        )
        .unwrap();

        // Item 3: Deleted item with deletedTime and missing original file
        let d3 = lib.join("images/ITEM_DEL_03.info");
        fs::create_dir_all(&d3).unwrap();
        fs::write(
            d3.join("metadata.json"),
            serde_json::to_vec_pretty(&serde_json::json!({
                "id": "ITEM_DEL_03",
                "name": "Old Draft",
                "ext": "psd",
                "size": 99999,
                "btime": 1700000050000i64,
                "mtime": 1700000060000i64,
                "isDeleted": true,
                "deletedTime": 1700000070000i64,
                "tags": [],
                "folders": []
            }))
            .unwrap(),
        )
        .unwrap();

        // Pre-populate STATE_DIR using legacy FNV64 key (testing Swift TrovePaths parity!)
        let fnv_key = legacy_fnv64_library_key(&lib);
        fs::create_dir_all(state_dir.join("v7_meta")).unwrap();
        fs::create_dir_all(state_dir.join("ocr")).unwrap();
        fs::create_dir_all(state_dir.join("semantic").join(&fnv_key)).unwrap();
        fs::create_dir_all(state_dir.join("facecache").join(&fnv_key)).unwrap();
        fs::create_dir_all(state_dir.join("vision").join(&fnv_key)).unwrap();
        fs::create_dir_all(state_dir.join("thumbcache/native")).unwrap();

        let v7_meta = serde_json::json!({
            "version": 7,
            "triageFlags": {"ITEM_AI_01": 1, "ITEM_EXIF_02": 2},
            "stacks": [
                {"id": "stk_1", "name": "Hero Variants", "leadItemId": "ITEM_AI_01", "memberIds": ["ITEM_AI_01", "ITEM_EXIF_02"]}
            ],
            "tagSynonyms": {"sci-fi": "Cyberpunk"},
            "tagParents": {"cyberpunk": ["Art"]},
            "shadowTags": {"ITEM_AI_01": ["InternalHiddenTag"]},
            "exclusiveFolderGroups": [
                {"id": "eg_1", "name": "Status", "folderIds": ["FLD_ROOT", "FLD_CHILD"]}
            ],
            "folderBlueprints": {
                "FLD_CHILD": {"autoTags": ["Poster"], "autoStar": 5}
            },
            "autoTriageRules": [
                {"id": "ar_1", "name": "Auto Pick 5 Star", "enabled": true, "minStar": 5}
            ],
            "moodboards": [
                {
                    "id": "mb_1",
                    "name": "Board A",
                    "updatedAt": 1700000100.0,
                    "items": [
                        {"id": "n_1", "itemId": "ITEM_AI_01", "x": 10.0, "y": 20.0, "w": 200.0, "h": 150.0, "zIndex": 1, "note": "Hero"}
                    ]
                }
            ]
        });
        fs::write(
            state_dir.join("v7_meta").join(format!("{fnv_key}.json")),
            serde_json::to_vec_pretty(&v7_meta).unwrap(),
        )
        .unwrap();

        fs::write(
            state_dir.join("ocr").join(format!("{fnv_key}.json")),
            serde_json::to_vec(&serde_json::json!({"ITEM_AI_01": "NEON CYBER CITY"})).unwrap(),
        )
        .unwrap();
        fs::write(
            state_dir.join("ocr").join(format!("{fnv_key}.empty.json")),
            serde_json::to_vec(&serde_json::json!({"ITEM_EXIF_02": "1700000040:128"})).unwrap(),
        )
        .unwrap();

        fs::write(
            state_dir.join("semantic").join(&fnv_key).join("index.json"),
            br#"{"v":1}"#,
        )
        .unwrap();
        fs::write(
            state_dir
                .join("facecache")
                .join(&fnv_key)
                .join("index.json"),
            serde_json::to_vec(&serde_json::json!({
                "v": 2,
                "people": [{"id": "p_alice", "name": "Alice", "seq": 1, "favorite": true, "hidden": false}],
                "assign": {"ITEM_EXIF_02": ["p_alice"]}
            }))
            .unwrap(),
        )
        .unwrap();
        fs::write(
            state_dir
                .join("vision")
                .join(&fnv_key)
                .join("prints_v7.archive"),
            b"OPAQUE_VISION_BYTES",
        )
        .unwrap();
        fs::write(
            state_dir
                .join("thumbcache/native")
                .join(format!("l0_{fnv_key}_128v1.bin")),
            b"OPAQUE_L0_BIN_DO_NOT_PARSE",
        )
        .unwrap();
        fs::write(
            state_dir
                .join("thumbcache/native")
                .join(format!("l0_{fnv_key}_128v1.idx")),
            b"OPAQUE_L0_IDX_DO_NOT_PARSE",
        )
        .unwrap();

        lib
    }

    #[test]
    fn full_lossless_migration_preserves_source_and_inherits_all_state() {
        let base = temp_test_dir("full");
        let state_dir = base.join("state");
        let src_lib = build_synthetic_eagle_library(&base, &state_dir);
        let dst_lib = base.join("Migrated.trovelib");

        let before_src_snapshot = snapshot_tree_digests(&src_lib);
        let before_state_files: Vec<PathBuf> = vec![
            state_dir
                .join("v7_meta")
                .join(format!("{}.json", legacy_fnv64_library_key(&src_lib))),
            state_dir
                .join("thumbcache/native")
                .join(format!("l0_{}_128v1.bin", legacy_fnv64_library_key(&src_lib))),
        ];

        let opts = MigrationOptions {
            file_mode: FileCopyMode::CloneFile,
            migrate_ai_cache: true,
            verify_sha256: true,
            dry_run: false,
            ..MigrationOptions::default()
        };
        let report =
            migrate_eagle_to_trovelib(&src_lib, &dst_lib, Some(&state_dir), opts).unwrap();

        // 1. Source Eagle library MUST have 0 bytes changed
        let after_src_snapshot = snapshot_tree_digests(&src_lib);
        assert_eq!(before_src_snapshot, after_src_snapshot);
        // Source STATE_DIR caches must NEVER be deleted
        for p in &before_state_files {
            assert!(p.is_file(), "source cache deleted: {}", p.display());
        }
        // No leftover `.migrating` directory
        assert!(!staging_path_for(&dst_lib).exists());
        assert!(dst_lib.is_dir());

        // 2. Verify counts & parity
        assert!(report.ok);
        assert!(report.verification.verified_ok);
        assert_eq!(report.migrated_items, 3);
        assert_eq!(report.deleted_items, 1);
        assert_eq!(report.missing_files, 1);
        assert_eq!(report.folders_migrated, 2);
        assert_eq!(report.smart_folders_migrated, 1);
        assert_eq!(report.tag_groups_migrated, 1);
        assert_eq!(report.saved_filters_migrated, 1);
        assert_eq!(report.thumb_files_migrated, 1);
        assert_eq!(report.sha256_verified, 2);
        assert_eq!(report.exif_probed, 1);
        assert_eq!(report.ai_meta_probed, 1);
        #[cfg(target_os = "macos")]
        assert_eq!(report.cloned_files + report.copied_files, 2);

        // 3. Open migrated `.trovelib` via `trove_store::Store` and inspect EVERY table
        let store = Store::open_managed(&dst_lib).unwrap();
        assert_eq!(store.library_id(), report.library_id);
        assert!(store.library_id().starts_with("trv_"));
        let proj = store.load_projection().unwrap();

        assert_eq!(proj.assets.len(), 3);
        assert_eq!(proj.folders.len(), 2);
        assert_eq!(proj.smart_folders.len(), 1);
        assert_eq!(proj.tag_groups.len(), 1);
        assert_eq!(proj.saved_filters.len(), 1);

        // Verify Item 1 (AI PNG + cleaned palette + extra_json + thumbnail + shadow tag + triage + OCR)
        let a1 = proj.assets.iter().find(|a| a.id == "ITEM_AI_01").unwrap();
        assert_eq!(a1.name, "Hero Poster");
        assert_eq!(a1.star, 5);
        assert_eq!(a1.triage, 1);
        assert_eq!(a1.dominant_rgb, Some(0x00112233));
        assert!(a1.palettes_json.as_deref().unwrap().contains("[17,34,51]"));
        assert!(!a1.palettes_json.as_deref().unwrap().contains("$$hashKey"));
        assert!(a1
            .extra_json
            .as_deref()
            .unwrap()
            .contains("preserve-me"));
        assert!(a1
            .extra_json
            .as_deref()
            .unwrap()
            .contains("GHOST_DELETED_FOLDER"));
        assert!(a1.content_sha256.as_ref().is_some_and(|h| h.len() == 32));
        assert!(a1.content_prefix_sha1.as_ref().is_some_and(|h| h.len() == 20));
        assert!(dst_lib.join("media").join(&a1.rel_path).is_file());
        let trel = a1.thumb_rel_path.as_deref().unwrap();
        assert!(trel.starts_with("attachments/"));
        assert!(dst_lib.join(trel).is_file());

        let ai1 = proj.asset_ai_meta.get("ITEM_AI_01").unwrap();
        assert!(ai1.prompt.contains("cyberpunk neon city"));
        assert_eq!(ai1.model_name.as_deref(), Some("flux1-dev"));
        assert_eq!(ai1.steps, Some(28));

        let ocr1 = proj.asset_ocr.get("ITEM_AI_01").unwrap();
        assert_eq!(ocr1.text, "NEON CYBER CITY");
        assert_eq!(
            proj.asset_shadow_tags.get("ITEM_AI_01").cloned(),
            Some(vec!["InternalHiddenTag".to_string()])
        );

        // Verify Item 2 (EXIF + OCR empty stamp + people)
        let a2 = proj.assets.iter().find(|a| a.id == "ITEM_EXIF_02").unwrap();
        assert_eq!(a2.triage, 2);
        let ex2 = proj.asset_exif.get("ITEM_EXIF_02").unwrap();
        assert_eq!(ex2.camera.as_deref(), Some("Fujifilm X-T5"));
        assert_eq!(ex2.iso, Some(400.0));
        let ocr2 = proj.asset_ocr.get("ITEM_EXIF_02").unwrap();
        assert_eq!(ocr2.empty_stamp.as_deref(), Some("1700000040:128"));
        assert_eq!(proj.people.len(), 1);
        assert_eq!(proj.people[0].name, "Alice");
        assert!(proj.people[0].favorite);
        assert_eq!(
            proj.asset_people.get("ITEM_EXIF_02").cloned(),
            Some(vec!["p_alice".to_string()])
        );

        // Verify Item 3 (deleted + missing + deletedTime preserved)
        let a3 = proj.assets.iter().find(|a| a.id == "ITEM_DEL_03").unwrap();
        assert!(a3.is_deleted);
        assert_eq!(a3.deleted_at_ms, Some(1700000070000));
        assert!(a3.is_missing);

        // Verify folder hierarchy + attributes + blueprint + v7 workflow tables
        let f_root = proj.folders.iter().find(|f| f.id == "FLD_ROOT").unwrap();
        assert_eq!(f_root.icon_color, "#3b82f6");
        assert_eq!(f_root.order_by, "NAME");
        assert!(!f_root.sort_increase);
        assert_eq!(f_root.password_hash, "hashed_secret");
        assert!(f_root
            .extra_json
            .as_deref()
            .unwrap()
            .contains("customFolderExtra"));
        let f_child = proj.folders.iter().find(|f| f.id == "FLD_CHILD").unwrap();
        assert_eq!(f_child.parent_id.as_deref(), Some("FLD_ROOT"));
        assert!(f_child
            .blueprint_json
            .as_deref()
            .unwrap()
            .contains("Poster"));

        // Verify tags (`starredTags` + `historyTags`)
        let t_min = proj.tags.iter().find(|t| t.name_lower == "minimal").unwrap();
        assert!(t_min.is_starred);
        assert!(t_min.in_history);
        let t_arch = proj
            .tags
            .iter()
            .find(|t| t.name_lower == "archiveonly")
            .unwrap();
        assert!(!t_arch.is_starred);
        assert!(t_arch.in_history);
        let t_star = proj
            .tags
            .iter()
            .find(|t| t.name_lower == "starredonly")
            .unwrap();
        assert!(t_star.is_starred);

        assert_eq!(proj.stacks.len(), 1);
        assert_eq!(proj.stacks[0].member_ids.len(), 2);
        assert_eq!(
            proj.tag_synonyms.get("sci-fi").map(String::as_str),
            Some("Cyberpunk")
        );
        assert_eq!(
            proj.tag_parents.get("cyberpunk"),
            Some(&vec!["Art".to_string()])
        );
        assert_eq!(proj.exclusive_folder_groups.len(), 1);
        assert_eq!(proj.auto_triage_rules.len(), 1);
        assert_eq!(proj.moodboards.len(), 1);
        assert_eq!(proj.moodboards[0].nodes.len(), 1);

        // Verify STATE_DIR derived caches cloned to new `<library_id>`
        let new_id = &report.library_id;
        assert!(state_dir.join("semantic").join(new_id).join("index.json").is_file());
        assert!(state_dir.join("facecache").join(new_id).join("index.json").is_file());
        assert!(state_dir
            .join("vision")
            .join(new_id)
            .join("prints_v7.archive")
            .is_file());
        assert!(state_dir
            .join("thumbcache/native")
            .join(format!("l0_{new_id}_128v1.bin"))
            .is_file());
        assert!(state_dir
            .join("thumbcache/native")
            .join(format!("l0_{new_id}_128v1.idx"))
            .is_file());
        assert!(state_dir
            .join("v7_meta")
            .join(format!("{new_id}.json"))
            .is_file());
        assert!(state_dir
            .join("ocr")
            .join(format!("{new_id}.json"))
            .is_file());

        // WAL must have been truncated by final `wal_checkpoint(TRUNCATE)`
        let wal_path = dst_lib.join("catalog.sqlite-wal");
        if wal_path.exists() {
            assert_eq!(fs::metadata(&wal_path).unwrap().len(), 0);
        }

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn async_handle_poll_json_and_cancel_cleanup_migrating_dir() {
        let base = temp_test_dir("cancel");
        let state_dir = base.join("state");
        let src_lib = base.join("Large.library");
        fs::create_dir_all(src_lib.join("images")).unwrap();
        fs::write(
            src_lib.join("metadata.json"),
            r#"{"name":"Large","folders":[],"smartFolders":[]}"#,
        )
        .unwrap();
        // Create 600 items so cancellation hits mid-flight reliably
        for i in 0..600 {
            let id = format!("IT_{i:04}");
            let d = src_lib.join("images").join(format!("{id}.info"));
            fs::create_dir_all(&d).unwrap();
            fs::write(d.join(format!("pic_{i}.png")), b"dummy-payload").unwrap();
            fs::write(
                d.join("metadata.json"),
                format!(
                    r#"{{"id":"{id}","name":"pic_{i}","ext":"png","size":13,"btime":{},"tags":[],"folders":[]}}"#,
                    1700000000000i64 + i as i64
                ),
            )
            .unwrap();
        }

        let dst_cancel = base.join("Cancelled.trovelib");
        let handle = MigrationHandle::start(
            &src_lib,
            &dst_cancel,
            Some(&state_dir),
            MigrationOptions {
                file_mode: FileCopyMode::Copy,
                migrate_ai_cache: false,
                verify_sha256: false,
                dry_run: false,
                ..MigrationOptions::default()
            },
        )
        .unwrap();
        handle.cancel();
        let res = handle.join();
        // Either cancelled mid-flight or finished ultra-fast; if cancelled, zero residue!
        match res {
            Err(MigrationError::Cancelled) => {
                assert!(!dst_cancel.exists());
                assert!(!staging_path_for(&dst_cancel).exists());
            }
            Ok(rep) => {
                assert!(rep.ok);
                assert!(!staging_path_for(&dst_cancel).exists());
            }
            Err(e) => panic!("unexpected error: {e}"),
        }

        // Also test normal async completion + poll_json schema parity
        let dst_ok = base.join("AsyncDone.trovelib");
        let h2 = MigrationHandle::start(
            &src_lib,
            &dst_ok,
            Some(&state_dir),
            MigrationOptions::default(),
        )
        .unwrap();
        while !h2.is_done() {
            thread::sleep(std::time::Duration::from_millis(5));
        }
        let poll_str = h2.poll_json();
        let v: Value = serde_json::from_str(&poll_str).unwrap();
        assert_eq!(v["status"], "done");
        assert_eq!(v["isDone"], true);
        assert_eq!(v["succeeded"], true);
        assert_eq!(v["cancelled"], false);
        assert_eq!(v["totalItems"], 600);
        assert_eq!(v["processedItems"], 600);
        assert!(v["libraryId"].as_str().unwrap().starts_with("trv_"));
        let rep = h2.join().unwrap();
        assert_eq!(rep.migrated_items, 600);
        assert!(!staging_path_for(&dst_ok).exists());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn dry_run_and_hardlink_and_copy_modes_work() {
        let base = temp_test_dir("modes");
        let state_dir = base.join("state");
        let src_lib = build_synthetic_eagle_library(&base, &state_dir);

        // 1. Dry-run creates nothing on disk
        let dst_dry = base.join("Dry.trovelib");
        let rep_dry = migrate_eagle_to_trovelib(
            &src_lib,
            &dst_dry,
            Some(&state_dir),
            MigrationOptions {
                dry_run: true,
                ..MigrationOptions::default()
            },
        )
        .unwrap();
        assert!(rep_dry.ok);
        assert!(rep_dry.dry_run);
        assert_eq!(rep_dry.migrated_items, 3);
        assert!(!dst_dry.exists());
        assert!(!staging_path_for(&dst_dry).exists());

        // 2. HardLink mode
        let dst_hl = base.join("HardLink.trovelib");
        let rep_hl = migrate_eagle_to_trovelib(
            &src_lib,
            &dst_hl,
            Some(&state_dir),
            MigrationOptions {
                file_mode: FileCopyMode::HardLink,
                migrate_ai_cache: false,
                verify_sha256: false,
                dry_run: false,
                ..MigrationOptions::default()
            },
        )
        .unwrap();
        assert!(rep_hl.ok);
        assert_eq!(rep_hl.hardlinked_files, 2);
        assert_eq!(rep_hl.copied_files, 0);

        // 3. Copy mode
        let dst_cp = base.join("Copy.trovelib");
        let rep_cp = migrate_eagle_to_trovelib(
            &src_lib,
            &dst_cp,
            Some(&state_dir),
            MigrationOptions {
                file_mode: FileCopyMode::Copy,
                migrate_ai_cache: false,
                verify_sha256: false,
                dry_run: false,
                ..MigrationOptions::default()
            },
        )
        .unwrap();
        assert!(rep_cp.ok);
        assert_eq!(rep_cp.copied_files, 2);
        assert_eq!(rep_cp.cloned_files, 0);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn legacy_fnv64_key_matches_swift_algorithm() {
        // Exact golden vectors cross-checked against Swift `TrovePaths.legacyFNV64LibraryKey(for:)`:
        assert_eq!(
            legacy_fnv64_library_key(Path::new("/tmp/MyAssets.library")),
            "MyAssets_65a90bd25adcb6c0"
        );
        assert_eq!(
            legacy_fnv64_library_key(Path::new("/tmp/MyAssets.library/")),
            "MyAssets_65a90bd25adcb6c0"
        );
        assert_eq!(
            legacy_fnv64_library_key(Path::new("/Users/rain/Desktop/设计素材库.library")),
            "设计素材库_aeb7857b70a4452f"
        );
        assert_eq!(
            legacy_fnv64_library_key(Path::new(
                "/tmp/a/b/../VeryLongLibraryNameExceedingTwentyFourChars.library"
            )),
            "VeryLongLibraryNameExcee_1de6aa152cee8016"
        );
    }

    #[test]
    fn package_directory_asset_and_corrupt_item_and_error_cleanup() {
        let base = temp_test_dir("edge");
        let state_dir = base.join("state");
        let src_lib = base.join("Edge.library");
        fs::create_dir_all(src_lib.join("images")).unwrap();
        fs::write(
            src_lib.join("metadata.json"),
            r#"{"name":"Edge","folders":[],"smartFolders":[]}"#,
        )
        .unwrap();

        // Item 1: macOS bundle directory (e.g. `.rtfd` package) as original
        let d1 = src_lib.join("images/PKG_01.info");
        fs::create_dir_all(d1.join("Notes.rtfd")).unwrap();
        fs::write(d1.join("Notes.rtfd/TXT.rtf"), b"hello bundle").unwrap();
        fs::write(
            d1.join("metadata.json"),
            r#"{"id":"PKG_01","name":"Notes","ext":"rtfd","size":12,"btime":1700000000000,"tags":["Doc"],"folders":[]}"#,
        )
        .unwrap();

        // Item 2: corrupt metadata.json -> skipped cleanly, does not break valid items
        let d2 = src_lib.join("images/BAD_02.info");
        fs::create_dir_all(&d2).unwrap();
        fs::write(d2.join("metadata.json"), b"{not-valid-json").unwrap();

        // Overlapping destination must fail without creating anything
        assert!(matches!(
            migrate_eagle_to_trovelib(
                &src_lib,
                &src_lib.join("nested.trovelib"),
                Some(&state_dir),
                MigrationOptions::default(),
            ),
            Err(MigrationError::InvalidDestination(_))
        ));

        // Migrate package item across all 3 copy modes
        for (idx, mode) in [
            FileCopyMode::CloneFile,
            FileCopyMode::HardLink,
            FileCopyMode::Copy,
        ]
        .into_iter()
        .enumerate()
        {
            let dst = base.join(format!("Edge_{idx}.trovelib"));
            let rep = migrate_eagle_to_trovelib(
                &src_lib,
                &dst,
                Some(&state_dir),
                MigrationOptions {
                    file_mode: mode,
                    migrate_ai_cache: false,
                    verify_sha256: true,
                    dry_run: false,
                    ..MigrationOptions::default()
                },
            )
            .unwrap();
            assert!(rep.ok);
            assert_eq!(rep.migrated_items, 1);
            assert_eq!(rep.skipped_items, 1);
            assert_eq!(rep.corrupt_items.len(), 1);
            let store = Store::open_managed(&dst).unwrap();
            let proj = store.load_projection().unwrap();
            assert_eq!(proj.assets.len(), 1);
            let dst_bundle = dst.join("media").join(&proj.assets[0].rel_path);
            assert!(dst_bundle.is_dir());
            assert_eq!(
                fs::read(dst_bundle.join("TXT.rtf")).unwrap(),
                b"hello bundle"
            );
        }

        // Deterministic pre-set cancel flag cleans up `.migrating` completely
        let dst_cancelled = base.join("DetCancel.trovelib");
        let cancel_flag = Arc::new(AtomicBool::new(true));
        let res = run_migration(
            &src_lib,
            &dst_cancelled,
            Some(&state_dir),
            MigrationOptions::default(),
            None,
            Some(&cancel_flag),
            Instant::now(),
        );
        assert!(matches!(res, Err(MigrationError::Cancelled)));
        assert!(!dst_cancelled.exists());
        assert!(!staging_path_for(&dst_cancelled).exists());

        // StagingGuard removes created `.migrating` directory on drop
        let fake_staging = staging_path_for(&base.join("DropCheck.trovelib"));
        fs::create_dir_all(fake_staging.join("media")).unwrap();
        {
            let _guard = StagingGuard::new(fake_staging.clone());
            assert!(fake_staging.is_dir());
        }
        assert!(!fake_staging.exists());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn options_json_accepts_camel_and_snake_case_aliases() {
        let a: MigrationOptions = serde_json::from_str(
            r#"{"fileMode":"clonefile","migrateAICache":false,"verifySHA256":true,"dryRun":true}"#,
        )
        .unwrap();
        assert_eq!(a.file_mode, FileCopyMode::CloneFile);
        assert!(!a.migrate_ai_cache);
        assert!(a.verify_sha256);
        assert!(a.dry_run);

        let b: MigrationOptions = serde_json::from_str(
            r#"{"file_mode":"hard_link","migrate_ai_cache":true,"verify_sha256":false,"dry_run":false}"#,
        )
        .unwrap();
        assert_eq!(b.file_mode, FileCopyMode::HardLink);
        assert!(b.migrate_ai_cache);
        assert!(!b.verify_sha256);
        assert!(!b.dry_run);
    }

    #[test]
    fn state_migrate_matches_registry_stable_key_and_legacy_sha1_without_mutating_registry() {
        let base = temp_test_dir("multikey");
        let state_dir = base.join("state");
        let src_lib = base.join("RegistryCase.library");
        fs::create_dir_all(src_lib.join("images/IT1.info")).unwrap();
        fs::write(
            src_lib.join("metadata.json"),
            r#"{"name":"RegLib","folders":[],"smartFolders":[]}"#,
        )
        .unwrap();
        fs::write(src_lib.join("images/IT1.info/pic.png"), b"PNGDATA").unwrap();
        fs::write(
            src_lib.join("images/IT1.info/metadata.json"),
            r#"{"id":"IT1","name":"pic","ext":"png","size":7,"btime":1700000000000,"tags":[],"folders":[]}"#,
        )
        .unwrap();

        // Register a custom stable_library_key in `library_registry.json` and place v7_meta under it,
        // and place ocr under the 40-char legacy SHA-1 key.
        let canon = trove_core::platform::canonicalize_best_effort(&src_lib);
        let norm = trove_core::platform::norm_path_str(&canon);
        let sha1_40 = trove_core::platform::legacy_library_key(&canon, 40);
        let stable_key = "lib_customstable1234";

        fs::create_dir_all(state_dir.join("v7_meta")).unwrap();
        fs::create_dir_all(state_dir.join("ocr")).unwrap();
        let reg_bytes = serde_json::to_vec_pretty(&serde_json::json!({
            "version": 1,
            "libraries": [{
                "library_key": stable_key,
                "legacy_library_key": sha1_40,
                "path": canon.to_string_lossy(),
                "norm_path": norm
            }]
        }))
        .unwrap();
        fs::write(state_dir.join("library_registry.json"), &reg_bytes).unwrap();
        fs::write(
            state_dir.join("v7_meta").join(format!("{stable_key}.json")),
            r#"{"version":7,"triageFlags":{"IT1":1}}"#,
        )
        .unwrap();
        fs::write(
            state_dir.join("ocr").join(format!("{sha1_40}.json")),
            r#"{"IT1":"SHA1 OCR TEXT"}"#,
        )
        .unwrap();

        let dst_lib = base.join("Out.trovelib");
        let rep = migrate_eagle_to_trovelib(
            &src_lib,
            &dst_lib,
            Some(&state_dir),
            MigrationOptions::default(),
        )
        .unwrap();
        assert!(rep.ok);
        assert_eq!(rep.state_migration.triage_migrated, 1);
        assert_eq!(rep.state_migration.ocr_entries_migrated, 1);
        // `library_registry.json` MUST remain byte-for-byte untouched (read-only lookup)
        assert_eq!(fs::read(state_dir.join("library_registry.json")).unwrap(), reg_bytes);

        let store = Store::open_managed(&dst_lib).unwrap();
        let proj = store.load_projection().unwrap();
        assert_eq!(proj.assets[0].triage, 1);
        assert_eq!(proj.asset_ocr.get("IT1").unwrap().text, "SHA1 OCR TEXT");

        // Verify CoW isolation: editing the migrated media file MUST NOT affect the source file!
        let migrated_media = dst_lib.join("media").join(&proj.assets[0].rel_path);
        fs::write(&migrated_media, b"MODIFIED_IN_TROVELIB").unwrap();
        assert_eq!(
            fs::read(src_lib.join("images/IT1.info/pic.png")).unwrap(),
            b"PNGDATA"
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn state_migrate_inherits_phash_and_watch_state_ledgers() {
        let base = temp_test_dir("phash_watch");
        let state_dir = base.join("state");
        let src_lib = build_synthetic_eagle_library(&base, &state_dir);
        let fnv_key = legacy_fnv64_library_key(&src_lib);

        // Seed phash and watch-state caches under legacy key
        fs::create_dir_all(state_dir.join("phash")).unwrap();
        fs::create_dir_all(state_dir.join("watch-state")).unwrap();
        fs::write(
            state_dir.join("phash").join(format!("{fnv_key}.sqlite")),
            b"PHASH_DB_PAYLOAD",
        )
        .unwrap();
        fs::write(
            state_dir.join("watch-state").join(format!("{fnv_key}.sqlite")),
            b"WATCH_LEDGER_PAYLOAD",
        )
        .unwrap();

        let dst_lib = base.join("Inherited.trovelib");
        let rep = migrate_eagle_to_trovelib(
            &src_lib,
            &dst_lib,
            Some(&state_dir),
            MigrationOptions::default(),
        )
        .unwrap();
        assert!(rep.ok);
        assert!(rep.state_migration.phash_files_migrated >= 1);
        assert!(rep.state_migration.watch_state_files_migrated >= 1);
        assert_eq!(
            fs::read(
                state_dir
                    .join("phash")
                    .join(format!("{}.sqlite", rep.library_id))
            )
            .unwrap(),
            b"PHASH_DB_PAYLOAD"
        );
        assert_eq!(
            fs::read(
                state_dir
                    .join("watch-state")
                    .join(format!("{}.sqlite", rep.library_id))
            )
            .unwrap(),
            b"WATCH_LEDGER_PAYLOAD"
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn checkpoint_and_resume_reuses_placed_media_and_rejects_mismatched_source() {
        let base = temp_test_dir("resume");
        let state_dir = base.join("state");
        let src_lib = build_synthetic_eagle_library(&base, &state_dir);
        let dst_lib = base.join("Resumed.trovelib");

        // Pre-populate a partial `.migrating` staging dir + checkpoint with ITEM_AI_01 already placed
        let staging = staging_path_for(&dst_lib);
        fs::create_dir_all(staging.join("media")).unwrap();
        let rel_ai = managed_media_rel_path("ITEM_AI_01", "Hero Poster", "png");
        let placed_ai = staging.join("media").join(&rel_ai);
        fs::create_dir_all(placed_ai.parent().unwrap()).unwrap();
        fs::copy(
            src_lib.join("images/ITEM_AI_01.info/Hero Poster.png"),
            &placed_ai,
        )
        .unwrap();

        let cp = MigrationCheckpoint {
            version: 1,
            src_path: src_lib.to_string_lossy().into_owned(),
            dst_path: dst_lib.to_string_lossy().into_owned(),
            library_id: "trv_partial_prev".to_string(),
            completed_ids: vec!["ITEM_AI_01".to_string()],
            updated_at_ms: now_ms(),
        };
        save_checkpoint_atomic(&staging, &cp).unwrap();

        // Without `--resume`, existing `.migrating` MUST fail cleanly
        assert!(matches!(
            migrate_eagle_to_trovelib(
                &src_lib,
                &dst_lib,
                Some(&state_dir),
                MigrationOptions::default(),
            ),
            Err(MigrationError::InvalidDestination(_))
        ));

        // Mismatched source with `--resume` MUST fail cleanly
        let other_src = base.join("Other.library");
        fs::create_dir_all(other_src.join("images")).unwrap();
        fs::write(other_src.join("metadata.json"), r#"{"name":"Other","folders":[]}"#).unwrap();
        assert!(matches!(
            migrate_eagle_to_trovelib(
                &other_src,
                &dst_lib,
                Some(&state_dir),
                MigrationOptions {
                    resume: true,
                    ..MigrationOptions::default()
                },
            ),
            Err(MigrationError::InvalidDestination(_))
        ));

        // With matching source and `--resume`, reuses ITEM_AI_01 and completes full verified library!
        let rep = migrate_eagle_to_trovelib(
            &src_lib,
            &dst_lib,
            Some(&state_dir),
            MigrationOptions {
                resume: true,
                verify_sha256: true,
                file_mode: FileCopyMode::Copy,
                ..MigrationOptions::default()
            },
        )
        .unwrap();
        assert!(rep.ok);
        assert!(rep.verification.verified_ok);
        assert_eq!(rep.migrated_items, 3);
        assert_eq!(rep.resumed_items, 1);
        assert_eq!(rep.copied_files, 1); // only ITEM_EXIF_02 needed copying; ITEM_DEL_03 is missing
        assert_eq!(rep.sha256_verified, 2);
        // Checkpoint file MUST NOT leak into final committed `.trovelib`
        assert!(!dst_lib.join(CHECKPOINT_FILENAME).exists());
        assert!(!staging.exists());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn trovepack_streaming_roundtrip_subset_merge_and_security_checks() {
        let base = temp_test_dir("trovepack");
        let state_dir = base.join("state");
        let src_eagle = build_synthetic_eagle_library(&base, &state_dir);
        let src_trovelib = base.join("Source.trovelib");
        migrate_eagle_to_trovelib(
            &src_eagle,
            &src_trovelib,
            Some(&state_dir),
            MigrationOptions::default(),
        )
        .unwrap();

        // 1. Full streaming pack & unpack roundtrip
        let full_pack = base.join("Full.trovepack");
        let pack_rep = pack_trovelib_to_trovepack(
            &src_trovelib,
            &full_pack,
            TrovePackOptions::default(),
        )
        .unwrap();
        assert!(pack_rep.ok);
        assert!(is_trovepack_file(&full_pack));
        assert_eq!(pack_rep.item_count, 3);
        assert_eq!(pack_rep.folder_count, 2);
        assert!(pack_rep.archive_bytes > 0);

        let inspected = inspect_trovepack(&full_pack).unwrap();
        assert!(inspected.ok);
        assert!(inspected.dry_run);
        assert_eq!(inspected.item_count, 3);

        let unpacked_full = base.join("UnpackedFull.trovelib");
        let unpack_rep = unpack_trovepack_to_trovelib(
            &full_pack,
            &unpacked_full,
            TroveUnpackOptions::default(),
        )
        .unwrap();
        assert!(unpack_rep.ok);
        assert!(unpack_rep.created_new_library);
        assert_eq!(unpack_rep.item_count, 3);
        assert!(unpack_rep.sha256_verified >= 4);

        let reopened = Store::open_managed(&unpacked_full).unwrap();
        let proj = reopened.load_projection().unwrap();
        assert_eq!(proj.assets.len(), 3);
        assert_eq!(proj.folders.len(), 2);
        assert!(proj.asset_ai_meta.contains_key("ITEM_AI_01"));
        assert!(proj.asset_exif.contains_key("ITEM_EXIF_02"));

        // 2. Subset pack (only ITEM_AI_01) + merge into existing fresh `.trovelib`
        let sub_pack = base.join("Subset.trovepack");
        let sub_rep = pack_trovelib_to_trovepack(
            &src_trovelib,
            &sub_pack,
            TrovePackOptions {
                item_ids: Some(vec!["ITEM_AI_01".to_string()]),
                compress_media: true,
                ..Default::default()
            },
        )
        .unwrap();
        assert!(sub_rep.subset);
        assert_eq!(sub_rep.item_count, 1);

        let target_merge = base.join("TargetMerge.trovelib");
        let _seed = Store::create_managed(&target_merge, "Merge Dest").unwrap();
        drop(_seed);
        let merge_rep = unpack_trovepack_to_trovelib(
            &sub_pack,
            &target_merge,
            TroveUnpackOptions {
                merge_into_existing: true,
                dry_run: false,
            },
        )
        .unwrap();
        assert!(merge_rep.ok);
        assert!(!merge_rep.created_new_library);
        assert_eq!(merge_rep.item_count, 1);
        let merged_store = Store::open_managed(&target_merge).unwrap();
        let merged_proj = merged_store.load_projection().unwrap();
        assert_eq!(merged_proj.assets.len(), 1);
        assert_eq!(merged_proj.assets[0].id, "ITEM_AI_01");

        // 3. Zip-slip rejection test (craft malicious ZIP with `../evil.txt`)
        let evil_pack = base.join("EvilSlip.trovepack");
        {
            let mut zw = trovepack::StreamingZipWriter::create(&evil_pack).unwrap();
            zw.add_bytes("../evil.txt", b"pwned", false).unwrap();
            zw.finish().unwrap();
        }
        let evil_dst = base.join("ShouldNotExist.trovelib");
        let slip_err = unpack_trovepack_to_trovelib(
            &evil_pack,
            &evil_dst,
            TroveUnpackOptions::default(),
        );
        assert!(slip_err.is_err());
        assert!(!evil_dst.exists());
        assert!(!base.join("evil.txt").exists());

        // 4. Tampered SHA-256 checksum rejection
        let tampered_pack = base.join("Tampered.trovepack");
        {
            let mut zw = trovepack::StreamingZipWriter::create(&tampered_pack).unwrap();
            let e_db = zw.add_bytes("catalog.sqlite", b"not-a-db", false).unwrap();
            let bad_manifest = TrovePackManifest {
                format: "trovepack".to_string(),
                version: 1,
                created_at_ms: now_ms(),
                library_id: "trv_fake".to_string(),
                library_name: "Fake".to_string(),
                subset: false,
                item_count: 0,
                folder_count: 0,
                entries: vec![PackEntryManifest {
                    path: e_db.path,
                    size: e_db.size,
                    sha256: "0".repeat(64), // intentionally wrong SHA-256
                }],
            };
            let mb = serde_json::to_vec(&bad_manifest).unwrap();
            zw.add_bytes("trovepack.json", &mb, true).unwrap();
            zw.finish().unwrap();
        }
        let bad_dst = base.join("BadHash.trovelib");
        let hash_err = unpack_trovepack_to_trovelib(
            &tampered_pack,
            &bad_dst,
            TroveUnpackOptions::default(),
        );
        assert!(matches!(hash_err, Err(MigrationError::VerificationFailed(_))));
        assert!(!bad_dst.exists());

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn inplace_upgrade_and_anti_lockin_exports_work() {
        let base = temp_test_dir("convert_all");
        let state_dir = base.join("state");
        let ip_root = base.join("MyPhotos");
        fs::create_dir_all(ip_root.join("Travel/Tokyo")).unwrap();
        let jpg_bytes = make_jpeg_with_exif();
        let png_bytes = make_png_with_ai_text(
            "serene temple\nNegative prompt: blurry\nSteps: 20, Sampler: Euler a, Model: sdxl",
        );
        fs::write(ip_root.join("Travel/Tokyo/street.jpg"), &jpg_bytes).unwrap();
        fs::write(ip_root.join("poster.png"), &png_bytes).unwrap();

        // Mount & scan as In-Place library, add tag & star
        let mut ip_lib = trove_core::Library::open_inplace(
            &ip_root,
            &state_dir,
            &trove_store::InPlaceOpenOptions {
                initial_scan: Some(true),
                ..Default::default()
            },
        )
        .unwrap();
        let _ = ip_lib.reconcile_inplace(&[], true);
        drop(ip_lib);
        let mut ip_store = Store::open_inplace_in_state_dir(
            &ip_root,
            &state_dir,
            &trove_store::InPlaceOpenOptions {
                initial_scan: Some(false),
                ..Default::default()
            },
        )
        .unwrap();
        let ip_proj = ip_store.load_projection().unwrap();
        assert_eq!(ip_proj.assets.len(), 2);
        let street_id = ip_proj
            .assets
            .iter()
            .find(|a| a.name == "street")
            .unwrap()
            .id
            .clone();
        ip_store
            .update_assets_batch(
                &[trove_store::AssetPatch {
                    asset_id: street_id.clone(),
                    star: Some(4),
                    annotation: Some("Favorite shot".to_string()),
                    tags: Some(vec!["Japan".to_string()]),
                    ..Default::default()
                }],
                "test",
            )
            .unwrap();
        let first_id = street_id;
        let old_ip_id = ip_store.library_id().to_string();
        drop(ip_store);

        // Seed phash cache under old In-Place library_id
        fs::create_dir_all(state_dir.join("phash")).unwrap();
        fs::write(
            state_dir.join("phash").join(format!("{old_ip_id}.sqlite")),
            b"IP_PHASH_DATA",
        )
        .unwrap();

        let before_ip_snap = snapshot_tree_digests(&ip_root);

        // 1. One-click In-Place → `.trovelib` archival upgrade
        let upgraded = base.join("Upgraded.trovelib");
        let up_rep = migrate_inplace_to_trovelib(
            &ip_root,
            &upgraded,
            Some(&state_dir),
            MigrationOptions {
                verify_sha256: true,
                ..MigrationOptions::default()
            },
        )
        .unwrap();
        assert!(up_rep.ok);
        assert!(up_rep.verification.verified_ok);
        assert_eq!(up_rep.migrated_items, 2);
        assert_eq!(up_rep.sha256_verified, 2);
        assert!(up_rep.state_migration.phash_files_migrated >= 1);
        // Zero pollution in In-Place source folder!
        assert_eq!(before_ip_snap, snapshot_tree_digests(&ip_root));

        // Verify upgraded `.trovelib` converted `fs` folders -> `virtual` and preserved star/tag
        let up_store = Store::open_managed(&upgraded).unwrap();
        let up_proj = up_store.load_projection().unwrap();
        assert_eq!(up_proj.assets.len(), 2);
        assert!(up_proj.folders.iter().all(|f| f.source == "virtual"));
        let upgraded_first = up_proj.assets.iter().find(|a| a.id == first_id).unwrap();
        assert_eq!(upgraded_first.star, 4);
        assert_eq!(upgraded_first.annotation, "Favorite shot");
        drop(up_store);

        // 2. Anti-lock-in export: `.trovelib` → plain directory + `.xmp` sidecars
        let dir_out = base.join("PlainExport");
        let dir_rep = export_trovelib_to_directory(
            &upgraded,
            &dir_out,
            DirExportOptions {
                write_xmp_sidecars: true,
                ..Default::default()
            },
        )
        .unwrap();
        assert!(dir_rep.ok);
        assert_eq!(dir_rep.exported_items, 2);
        assert_eq!(dir_rep.xmp_written, 1);
        assert!(dir_out.join("trove-export-manifest.json").is_file());
        assert!(dir_out.join("Travel/Tokyo/street.jpg").is_file());
        assert!(dir_out.join("Travel/Tokyo/street.xmp").is_file());

        // 3. Anti-lock-in export: `.trovelib` → Eagle `.library` (readable by `trove_core::Library::open`)
        let eagle_out = base.join("ExportedBack.library");
        let eagle_rep = export_trovelib_to_eagle(
            &upgraded,
            &eagle_out,
            EagleExportOptions::default(),
        )
        .unwrap();
        assert!(eagle_rep.ok);
        assert_eq!(eagle_rep.exported_items, 2);
        assert!(eagle_out.join("metadata.json").is_file());
        assert!(eagle_out.join("tags.json").is_file());
        assert!(eagle_out.join("saved-filters.json").is_file());

        let reopened_eagle = trove_core::Library::open(&eagle_out, None).unwrap();
        assert_eq!(reopened_eagle.records.len(), 2);
        let reloaded_first = reopened_eagle
            .records
            .iter()
            .find(|r| r.id == first_id)
            .unwrap();
        assert_eq!(reloaded_first.star, Some(4));
        assert!(reloaded_first.tags.iter().any(|t| t == "Japan"));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn trovepack_merge_rejects_tampered_sqlite_traversal_and_darwin_symlinks() {
        let base = temp_test_dir("pack_sec");

        // Case A: Legitimate ZIP structure + valid SHA-256 manifest, BUT tampered `catalog.sqlite`
        // with `rel_path = "../../pwned.png"` (and Case B: `thumb_rel_path = "../../thumb_pwn.png"`).
        for (tag, bad_rel, bad_thumb) in [
            ("rel_traversal", "../../pwned.png", None),
            ("thumb_traversal", "00/A1__ok.png", Some("../../thumb_pwn.png")),
            ("thumb_wrong_prefix", "00/A1__ok.png", Some("catalog.sqlite")),
        ] {
            let src_lib = base.join(format!("Src_{tag}.trovelib"));
            let mut st = Store::create_managed(&src_lib, "TamperSrc").unwrap();
            let valid_rel = "00/A1__ok.png";
            let abs_m = src_lib.join("media").join(valid_rel);
            fs::create_dir_all(abs_m.parent().unwrap()).unwrap();
            fs::write(&abs_m, b"PAYLOAD").unwrap();
            st.upsert_assets_batch(
                &[trove_store::AssetUpsert {
                    asset: trove_store::AssetRow {
                        id: "A1".into(),
                        root_id: "managed".into(),
                        rel_path: valid_rel.into(),
                        fs_dev: None,
                        fs_ino: None,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        name: "ok".into(),
                        ext: "png".into(),
                        mime: Some("image/png".into()),
                        width: Some(1.0),
                        height: Some(1.0),
                        size_bytes: 7,
                        duration_sec: None,
                        btime_ms: 1700000000000,
                        mtime_ms: 1700000000000,
                        file_mtime_ns: 0,
                        star: 0,
                        triage: 0,
                        is_deleted: false,
                        deleted_at_ms: None,
                        is_missing: false,
                        url: String::new(),
                        annotation: String::new(),
                        dominant_rgb: None,
                        palettes_json: None,
                        thumb_rel_path: None,
                        thumb_max_dim: 0,
                        ai_privacy: 0,
                        extra_json: None,
                    },
                    folder_ids: vec![],
                    tags: vec![],
                    shadow_tags: vec![],
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: vec![],
                }],
                "seed",
            )
            .unwrap();
            // Tamper SQLite rows directly before packing
            st.conn()
                .execute(
                    "UPDATE assets SET rel_path = ?1, thumb_rel_path = ?2 WHERE id = 'A1'",
                    params![bad_rel, bad_thumb],
                )
                .unwrap();
            st.checkpoint(true).unwrap();
            drop(st);

            // Pack a structurally valid `.trovepack` with matching SHA-256 for the tampered catalog
            let evil_pack = base.join(format!("Tampered_{tag}.trovepack"));
            let mut zw = trovepack::StreamingZipWriter::create(&evil_pack).unwrap();
            let e_db = zw
                .add_file_stream("catalog.sqlite", &src_lib.join("catalog.sqlite"), false)
                .unwrap();
            let e_man = zw
                .add_file_stream("manifest.json", &src_lib.join("manifest.json"), true)
                .unwrap();
            let manifest = TrovePackManifest {
                format: "trovepack".into(),
                version: 1,
                created_at_ms: now_ms(),
                library_id: "trv_tampered".into(),
                library_name: "Tampered".into(),
                subset: true,
                item_count: 1,
                folder_count: 0,
                entries: vec![e_db, e_man],
            };
            zw.add_bytes(
                "trovepack.json",
                &serde_json::to_vec(&manifest).unwrap(),
                true,
            )
            .unwrap();
            zw.finish().unwrap();

            let dst_merge = base.join(format!("Dst_{tag}.trovelib"));
            let _dst = Store::create_managed(&dst_merge, "MergeDst").unwrap();
            drop(_dst);

            let res = unpack_trovepack_to_trovelib(
                &evil_pack,
                &dst_merge,
                TroveUnpackOptions {
                    merge_into_existing: true,
                    dry_run: false,
                },
            );
            assert!(
                matches!(res, Err(MigrationError::InvalidSource(_))),
                "expected InvalidSource for {tag}, got: {res:?}"
            );
            assert!(!base.join("pwned.png").exists());
            assert!(!base.join("thumb_pwn.png").exists());
            // Destination catalog MUST remain completely untouched (0 assets inserted)
            let check_store = Store::open_managed(&dst_merge).unwrap();
            assert_eq!(check_store.load_projection().unwrap().assets.len(), 0);
        }

        // Case C: macOS Darwin (ver_made_by host OS = 19) symlink entry in ZIP MUST be rejected
        let darwin_sym_pack = base.join("DarwinSymlink.trovepack");
        {
            let mut raw = Vec::new();
            let name = b"media/00/link.png";
            let payload = b"/etc/passwd";
            let crc = crc32fast::hash(payload);
            // Local file header
            raw.extend_from_slice(&0x0403_4B50u32.to_le_bytes());
            raw.extend_from_slice(&20u16.to_le_bytes()); // version needed
            raw.extend_from_slice(&0u16.to_le_bytes()); // flags
            raw.extend_from_slice(&0u16.to_le_bytes()); // stored
            raw.extend_from_slice(&0u16.to_le_bytes()); // mtime
            raw.extend_from_slice(&0u16.to_le_bytes()); // mdate
            raw.extend_from_slice(&crc.to_le_bytes());
            raw.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            raw.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            raw.extend_from_slice(&(name.len() as u16).to_le_bytes());
            raw.extend_from_slice(&0u16.to_le_bytes()); // extra len
            raw.extend_from_slice(name);
            raw.extend_from_slice(payload);

            let cd_off = raw.len() as u32;
            // Central directory header with ver_made_by host OS = 19 (macOS Darwin) + S_IFLNK (0o120777)
            let ver_made_by: u16 = (19u16 << 8) | 20u16;
            let ext_attr: u32 = (0o120_777u32) << 16;
            raw.extend_from_slice(&0x0201_4B50u32.to_le_bytes());
            raw.extend_from_slice(&ver_made_by.to_le_bytes());
            raw.extend_from_slice(&20u16.to_le_bytes());
            raw.extend_from_slice(&0u16.to_le_bytes());
            raw.extend_from_slice(&0u16.to_le_bytes());
            raw.extend_from_slice(&0u16.to_le_bytes());
            raw.extend_from_slice(&0u16.to_le_bytes());
            raw.extend_from_slice(&crc.to_le_bytes());
            raw.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            raw.extend_from_slice(&(payload.len() as u32).to_le_bytes());
            raw.extend_from_slice(&(name.len() as u16).to_le_bytes());
            raw.extend_from_slice(&0u16.to_le_bytes());
            raw.extend_from_slice(&0u16.to_le_bytes());
            raw.extend_from_slice(&0u16.to_le_bytes());
            raw.extend_from_slice(&0u16.to_le_bytes());
            raw.extend_from_slice(&ext_attr.to_le_bytes());
            raw.extend_from_slice(&0u32.to_le_bytes()); // local header offset
            raw.extend_from_slice(name);
            let cd_size = (raw.len() as u32) - cd_off;

            // EOCD
            raw.extend_from_slice(&0x0605_4B50u32.to_le_bytes());
            raw.extend_from_slice(&0u16.to_le_bytes());
            raw.extend_from_slice(&0u16.to_le_bytes());
            raw.extend_from_slice(&1u16.to_le_bytes());
            raw.extend_from_slice(&1u16.to_le_bytes());
            raw.extend_from_slice(&cd_size.to_le_bytes());
            raw.extend_from_slice(&cd_off.to_le_bytes());
            raw.extend_from_slice(&0u16.to_le_bytes());
            fs::write(&darwin_sym_pack, &raw).unwrap();
        }
        let dst_sym = base.join("ShouldRejectDarwinSym.trovelib");
        let sym_res = unpack_trovepack_to_trovelib(
            &darwin_sym_pack,
            &dst_sym,
            TroveUnpackOptions::default(),
        );
        assert!(
            matches!(sym_res, Err(MigrationError::InvalidSource(_))),
            "expected Darwin symlink rejection, got: {sym_res:?}"
        );
        assert!(!dst_sym.exists());

        let _ = fs::remove_dir_all(&base);
    }
}
