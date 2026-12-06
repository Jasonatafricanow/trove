//! ACID single-transaction batch write APIs with atomic Undo/Redo log capture.
//!
//! Every mutating API runs inside a single `IMMEDIATE` transaction, truncates any stale
//! redo history beyond `library_meta['undo_cursor']`, inserts symmetric `undo_ops_json`
//! and `redo_ops_json` into `undo_log`, and advances `undo_cursor`.

use rusqlite::{params, Connection, OptionalExtension, Transaction, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::fs;
use std::path::{Component, Path, PathBuf};

use crate::compound::{split_rel_dir_and_stem, BundlePolicy, CompoundHint};
use crate::compound_reconcile::{
    promote_primary_if_needed_in_tx, reconcile_dirs_in_tx, CompoundReconcileReport,
};
use crate::inplace::{
    is_asset_package_dir, normalize_path_best_effort, prefix_sha1_8kb, sync_single_asset_fs_folder,
};
use crate::read::{
    map_asset_member_row, map_asset_row, map_domain_meta_row, map_folder_row, AssetAiMetaRow,
    AssetDomainMetaRow, AssetExifRow, AssetLinkRow, AssetMemberRow, AssetOcrRow, AssetPayloadRow,
    AssetRow, AssetTextChunkRow, AssetV3ExtRow, AutoTriageRuleRow, BundleSuppressionRow,
    ExclusiveFolderGroupRow, FolderRow, MoodboardNodeRow, MoodboardRow, SavedFilterRow,
    SmartFolderRow, StackRow, TagGroupRow, TagRow, ASSET_SELECT_COLS, DOMAIN_META_COLS,
    FOLDER_SELECT_COLS,
};
use crate::undo::{
    ensure_tag_id, ensure_tag_id_cached, get_undo_cursor, load_asset_aggregate, load_folder_row,
    load_moodboard_row, load_stack_row, query_history_state, replace_asset_folders,
    replace_asset_members, replace_asset_tags_cached, set_undo_cursor, write_asset_aggregate,
    write_asset_ai_meta, write_asset_domain_meta, write_asset_exif, write_asset_ocr,
    write_asset_payload, write_asset_v3_ext, write_folder_row, write_moodboard_row,
    write_stack_row, write_tag_group_row, AssetAggregate, HistoryState, UndoOp,
};
use crate::{
    move_path_no_overwrite_exdev, now_ms, path_is_inside, stat_dev_ino_mtime_ns, Store,
    StoreError, StoreMode, StoreResult,
};
use std::collections::{BTreeMap, BTreeSet, HashMap, HashSet};
use trove_types::{
    classify_ext_v3, classify_virtual_payload_kind, norm_ext, trait_bits, AssetRepresentation,
    AssetSubtype, CompoundKind,
};

/// Outcome of any ACID batch mutation in `trove-store`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct MutationReport {
    pub seq: i64,
    pub op: String,
    pub label: String,
    pub touched_asset_ids: Vec<String>,
    pub touched_folder_ids: Vec<String>,
    pub history: HistoryState,
}

/// Input payload for `upsert_assets_batch`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetUpsert {
    pub asset: AssetRow,
    #[serde(default)]
    pub folder_ids: Vec<String>,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub shadow_tags: Vec<String>,
    #[serde(default)]
    pub exif: Option<AssetExifRow>,
    #[serde(default)]
    pub ai_meta: Option<AssetAiMetaRow>,
    #[serde(default)]
    pub ocr: Option<AssetOcrRow>,
    #[serde(default)]
    pub person_ids: Vec<String>,
}

/// Partial update patch for `update_assets_batch`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AssetPatch {
    pub asset_id: String,
    pub name: Option<String>,
    pub star: Option<i64>,
    pub triage: Option<i64>,
    pub is_deleted: Option<bool>,
    pub deleted_at_ms: Option<Option<i64>>,
    pub is_missing: Option<bool>,
    pub url: Option<String>,
    pub annotation: Option<String>,
    pub ai_privacy: Option<i64>,
    pub folder_ids: Option<Vec<String>>,
    pub tags: Option<Vec<String>>,
    pub shadow_tags: Option<Vec<String>>,
}

/// Folder creation payload for `create_folders_batch`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderCreate {
    pub id: String,
    pub parent_id: Option<String>,
    pub name: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub icon: String,
    #[serde(default)]
    pub icon_color: String,
    /// `"virtual"` or `"fs"` (defaults to `"virtual"`).
    #[serde(default = "default_folder_source")]
    pub source: String,
    #[serde(default)]
    pub fs_rel_dir: Option<String>,
    #[serde(default)]
    pub sort_order: i64,
    #[serde(default = "default_order_by")]
    pub order_by: String,
    #[serde(default = "default_true")]
    pub sort_increase: bool,
    #[serde(default = "default_true")]
    pub ai_indexing_allowed: bool,
    #[serde(default = "default_true")]
    pub mcp_visible: bool,
    #[serde(default)]
    pub cloud_ai_allowed: bool,
    #[serde(default)]
    pub blueprint_json: Option<String>,
    #[serde(default)]
    pub extra_json: Option<String>,
}

fn default_folder_source() -> String {
    "virtual".to_string()
}

fn default_order_by() -> String {
    "GLOBAL".to_string()
}

fn default_true() -> bool {
    true
}

/// Partial update patch for `update_folder`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderPatch {
    pub name: Option<String>,
    pub description: Option<String>,
    pub icon: Option<String>,
    pub icon_color: Option<String>,
    pub order_by: Option<String>,
    pub sort_increase: Option<bool>,
    pub sort_order: Option<i64>,
}

/// Privacy update payload for `set_folder_privacy`.
#[derive(Debug, Clone, Copy, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FolderPrivacyUpdate {
    pub ai_indexing_allowed: bool,
    pub mcp_visible: bool,
    pub cloud_ai_allowed: bool,
}

/// Supported tag mutations for `mutate_tags`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum TagMutation {
    AddToAssets {
        asset_ids: Vec<String>,
        tags: Vec<String>,
        #[serde(default)]
        is_shadow: bool,
    },
    RemoveFromAssets {
        asset_ids: Vec<String>,
        tags: Vec<String>,
        #[serde(default)]
        is_shadow: bool,
    },
    RenameTag {
        from: String,
        to: String,
    },
    MergeTags {
        sources: Vec<String>,
        target: String,
    },
    DeleteTag {
        name: String,
    },
    SetStarred {
        name: String,
        starred: bool,
    },
}

/// Supported v7 workflow & extended metadata mutations for `mutate_workflow`.
#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
pub enum WorkflowMutation {
    UpsertStack(StackRow),
    DissolveStack {
        stack_id: String,
    },
    SetTagSynonym {
        alias: String,
        canonical: String,
    },
    RemoveTagSynonym {
        alias: String,
    },
    SetTagParents {
        child: String,
        parents: Vec<String>,
    },
    UpsertExclusiveFolderGroup(ExclusiveFolderGroupRow),
    DeleteExclusiveFolderGroup {
        group_id: String,
    },
    UpsertAutoTriageRule(AutoTriageRuleRow),
    DeleteAutoTriageRule {
        rule_id: String,
    },
    UpsertMoodboard(MoodboardRow),
    DeleteMoodboard {
        board_id: String,
    },
    SetFolderBlueprint {
        folder_id: String,
        blueprint_json: Option<String>,
    },
    UpsertSmartFolder(SmartFolderRow),
    DeleteSmartFolder {
        id: String,
    },
    UpsertSavedFilter(SavedFilterRow),
    DeleteSavedFilter {
        id: String,
    },
    UpsertTagGroup(TagGroupRow),
    DeleteTagGroup {
        id: String,
    },
    UpsertAssetExif(AssetExifRow),
    UpsertAssetAiMeta(AssetAiMetaRow),
    UpsertAssetOcr(AssetOcrRow),
}

/// Default maximum undo steps retained in `undo_log` (prevents unbounded SQLite bloat).
pub const DEFAULT_MAX_UNDO_STEPS: i64 = 200;
/// Default maximum cumulative serialized JSON bytes retained in `undo_log` (64 MiB).
pub const DEFAULT_MAX_UNDO_BYTES: i64 = 64 * 1024 * 1024;

pub(crate) fn prune_undo_log_in_tx(
    tx: &Transaction<'_>,
    max_steps: i64,
    max_bytes: i64,
) -> StoreResult<usize> {
    let cursor = get_undo_cursor(tx)?;
    let max_steps = max_steps.max(1);
    let max_bytes = max_bytes.max(64 * 1024);

    let mut rows_meta: Vec<(i64, i64)> = Vec::new();
    {
        let mut stmt = tx.prepare_cached(
            "SELECT seq, (LENGTH(undo_ops_json) + LENGTH(redo_ops_json)) FROM undo_log WHERE seq <= ?1 ORDER BY seq DESC",
        )?;
        let mut rows = stmt.query(params![cursor])?;
        while let Some(r) = rows.next()? {
            rows_meta.push((r.get::<_, i64>(0)?, r.get::<_, i64>(1)?.max(0)));
        }
    }
    if rows_meta.len() <= 1 {
        return Ok(0);
    }

    let mut keep_count: i64 = 0;
    let mut keep_bytes: i64 = 0;
    let mut cutoff_seq: Option<i64> = None;
    for (idx, &(seq, sz)) in rows_meta.iter().enumerate() {
        // Always retain at least the most recent entry at the active cursor.
        if idx == 0 {
            keep_count = 1;
            keep_bytes = sz;
            continue;
        }
        if keep_count >= max_steps || keep_bytes.saturating_add(sz) > max_bytes {
            cutoff_seq = Some(seq);
            break;
        }
        keep_count += 1;
        keep_bytes = keep_bytes.saturating_add(sz);
    }

    if let Some(max_drop_seq) = cutoff_seq {
        let deleted = tx.execute("DELETE FROM undo_log WHERE seq <= ?1", params![max_drop_seq])?;
        Ok(deleted)
    } else {
        Ok(0)
    }
}

fn commit_undo_log_entry(
    tx: &Transaction<'_>,
    op: &str,
    label: &str,
    undo_ops: &[UndoOp],
    redo_ops: &[UndoOp],
    now: i64,
) -> StoreResult<(i64, HistoryState)> {
    let cursor = get_undo_cursor(tx)?;
    tx.execute("DELETE FROM undo_log WHERE seq > ?1", params![cursor])?;
    let undo_json = serde_json::to_string(undo_ops)?;
    let redo_json = serde_json::to_string(redo_ops)?;
    tx.execute(
        "INSERT INTO undo_log (op, label, created_at_ms, undo_ops_json, redo_ops_json, fs_state)
         VALUES (?1, ?2, ?3, ?4, ?5, 'committed')",
        params![op, label, now, undo_json, redo_json],
    )?;
    let seq = tx.last_insert_rowid();
    set_undo_cursor(tx, seq, now)?;
    let max_steps: i64 = tx
        .query_row(
            "SELECT value FROM library_meta WHERE key = 'undo_max_steps'",
            [],
            |r| r.get::<_, String>(0),
        )
        .optional()?
        .and_then(|s| s.parse::<i64>().ok())
        .unwrap_or(DEFAULT_MAX_UNDO_STEPS);
    let max_bytes: i64 = tx
        .query_row(
            "SELECT value FROM library_meta WHERE key = 'undo_max_bytes'",
            [],
            |r| r.get::<_, String>(0),
        )
        .optional()?
        .and_then(|s| s.parse::<i64>().ok())
        .unwrap_or(DEFAULT_MAX_UNDO_BYTES);
    let _ = prune_undo_log_in_tx(tx, max_steps, max_bytes)?;
    let history = query_history_state(tx)?;
    Ok((seq, history))
}

fn load_tag_row_by_lower(tx: &Transaction<'_>, low: &str) -> StoreResult<Option<TagRow>> {
    Ok(tx
        .query_row(
            "SELECT id, name, name_lower, is_starred, in_history, color, updated_at_ms
             FROM tags WHERE name_lower = ?1",
            params![low],
            |r| {
                Ok(TagRow {
                    id: r.get(0)?,
                    name: r.get(1)?,
                    name_lower: r.get(2)?,
                    is_starred: r.get::<_, i64>(3)? != 0,
                    in_history: r.get::<_, i64>(4)? != 0,
                    color: r.get(5)?,
                    updated_at_ms: r.get(6)?,
                })
            },
        )
        .optional()?)
}

impl AssetUpsert {
    fn to_aggregate(&self) -> AssetAggregate {
        AssetAggregate {
            asset: self.asset.clone(),
            folder_ids: self.folder_ids.clone(),
            tags: self.tags.clone(),
            shadow_tags: self.shadow_tags.clone(),
            exif: self.exif.clone(),
            ai_meta: self.ai_meta.clone(),
            ocr: self.ocr.clone(),
            person_ids: self.person_ids.clone(),
            v2_ext: None,
            v3_ext: None,
            payload: None,
            members: Vec::new(),
            quality: None,
            ai_enrichment: None,
            video_keyframes: Vec::new(),
            audio_waveform: None,
            domain_meta: None,
            text_chunks: Vec::new(),
            links: Vec::new(),
        }
    }
}

impl FolderCreate {
    fn to_row(&self, now: i64) -> FolderRow {
        FolderRow {
            id: self.id.clone(),
            parent_id: self.parent_id.clone(),
            name: self.name.clone(),
            description: self.description.clone(),
            icon: self.icon.clone(),
            icon_color: self.icon_color.clone(),
            source: self.source.clone(),
            fs_rel_dir: self.fs_rel_dir.clone(),
            sort_order: self.sort_order,
            order_by: self.order_by.clone(),
            sort_increase: self.sort_increase,
            password_hash: String::new(),
            password_tips: String::new(),
            ai_indexing_allowed: self.ai_indexing_allowed,
            mcp_visible: self.mcp_visible,
            cloud_ai_allowed: self.cloud_ai_allowed,
            blueprint_json: self.blueprint_json.clone(),
            created_at_ms: now,
            updated_at_ms: now,
            extra_json: self.extra_json.clone(),
        }
    }
}

struct UndoTxOutcome<T = ()> {
    value: T,
    op: &'static str,
    undo_ops: Vec<UndoOp>,
    redo_ops: Vec<UndoOp>,
    touched_assets: Vec<String>,
    touched_folders: Vec<String>,
    sync_fts: bool,
    sync_xmp: bool,
    maybe_ensure_fts: bool,
    record_undo: bool,
}

impl<T> UndoTxOutcome<T> {
    fn new(
        value: T,
        op: &'static str,
        undo_ops: Vec<UndoOp>,
        redo_ops: Vec<UndoOp>,
        touched_assets: Vec<String>,
        touched_folders: Vec<String>,
    ) -> Self {
        Self {
            value,
            op,
            undo_ops,
            redo_ops,
            touched_assets,
            touched_folders,
            sync_fts: false,
            sync_xmp: false,
            maybe_ensure_fts: false,
            record_undo: true,
        }
    }

    fn with_fts(mut self) -> Self {
        self.sync_fts = true;
        self
    }

    fn with_xmp(mut self) -> Self {
        self.sync_xmp = true;
        self
    }

    fn with_maybe_ensure_fts(mut self) -> Self {
        self.maybe_ensure_fts = true;
        self
    }

    fn with_record_undo(mut self, record: bool) -> Self {
        self.record_undo = record;
        self
    }
}

fn asset_exists(conn: &Connection, asset_id: &str) -> StoreResult<bool> {
    Ok(conn
        .prepare_cached("SELECT 1 FROM assets WHERE id = ?1")?
        .query_row(params![asset_id], |_| Ok(true))
        .optional()?
        .unwrap_or(false))
}

fn load_domain_meta_in_tx(
    tx: &Transaction<'_>,
    asset_id: &str,
) -> StoreResult<Option<AssetDomainMetaRow>> {
    let sql = format!("SELECT {DOMAIN_META_COLS} FROM asset_domain_meta WHERE asset_id = ?1");
    Ok(tx
        .prepare_cached(&sql)?
        .query_row(params![asset_id], map_domain_meta_row)
        .optional()?)
}

fn kv_set_json(
    conn: &Connection,
    section: &str,
    key: &str,
    val_json: &str,
    now: i64,
) -> StoreResult<()> {
    conn.prepare_cached(
        "INSERT INTO workflow_kv (section, key, value_json, updated_at_ms)
         VALUES (?1, ?2, ?3, ?4)
         ON CONFLICT(section, key) DO UPDATE SET
            value_json = excluded.value_json,
            updated_at_ms = excluded.updated_at_ms",
    )?
    .execute(params![section, key, val_json, now])?;
    Ok(())
}

fn kv_delete_key(conn: &Connection, section: &str, key: &str) -> StoreResult<()> {
    conn.prepare_cached("DELETE FROM workflow_kv WHERE section = ?1 AND key = ?2")?
        .execute(params![section, key])?;
    Ok(())
}

macro_rules! commit_store_tx {
    ($self:expr, $tx:expr, $now:expr) => {{
        let __ts = $now;
        Store::record_last_writer_in_tx(
            &$tx,
            $self.device_id.as_deref(),
            $self.device_host.as_deref(),
            __ts,
        )?;
        $tx.commit()?;
        $self.note_local_write_committed(__ts);
    }};
}

impl Store {
    fn run_tx<T>(
        &mut self,
        f: impl FnOnce(&Transaction<'_>, i64) -> StoreResult<T>,
    ) -> StoreResult<T> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let val = f(&tx, now)?;
        commit_store_tx!(self, tx, now);
        Ok(val)
    }

    fn run_undo_tx<T>(
        &mut self,
        label: &str,
        f: impl FnOnce(&Transaction<'_>, i64) -> StoreResult<UndoTxOutcome<T>>,
    ) -> StoreResult<(T, MutationReport)> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let out = f(&tx, now)?;
        if out.sync_fts && !out.touched_assets.is_empty() {
            Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &out.touched_assets)?;
        }
        let (seq, history) = if out.record_undo {
            commit_undo_log_entry(&tx, out.op, label, &out.undo_ops, &out.redo_ops, now)?
        } else {
            (0, query_history_state(&tx)?)
        };
        commit_store_tx!(self, tx, now);
        if out.sync_xmp && !out.touched_assets.is_empty() {
            self.sync_xmp_sidecars_for_assets(&out.touched_assets);
        }
        if out.maybe_ensure_fts {
            let _ = self.maybe_ensure_fts_index();
        }
        Ok((
            out.value,
            MutationReport {
                seq,
                op: out.op.to_string(),
                label: label.to_string(),
                touched_asset_ids: out.touched_assets,
                touched_folder_ids: out.touched_folders,
                history,
            },
        ))
    }

    fn run_undo_report(
        &mut self,
        label: &str,
        f: impl FnOnce(&Transaction<'_>, i64) -> StoreResult<UndoTxOutcome<()>>,
    ) -> StoreResult<MutationReport> {
        self.run_undo_tx(label, f).map(|((), r)| r)
    }

    fn no_undo_report(
        &self,
        op: &str,
        label: &str,
        touched_assets: Vec<String>,
        touched_folders: Vec<String>,
    ) -> StoreResult<MutationReport> {
        Ok(MutationReport {
            seq: 0,
            op: op.to_string(),
            label: label.to_string(),
            touched_asset_ids: touched_assets,
            touched_folder_ids: touched_folders,
            history: self.history_state()?,
        })
    }
    /// Atomically insert or overwrite a batch of assets (with folders/tags/EXIF/AI/OCR/people)
    /// inside one `IMMEDIATE` transaction with full Undo + Redo capture.
    pub fn upsert_assets_batch(
        &mut self,
        items: &[AssetUpsert],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let mut undo_ops: Vec<UndoOp> = Vec::with_capacity(items.len());
            let mut redo_ops: Vec<UndoOp> = Vec::with_capacity(items.len());
            let mut touched_assets = Vec::with_capacity(items.len());

            for item in items {
                if item.asset.id.trim().is_empty() {
                    return Err(StoreError::InvalidArgument("asset.id cannot be empty".into()));
                }
                if let Some(prev) = load_asset_aggregate(tx, &item.asset.id)? {
                    undo_ops.push(UndoOp::UpsertAsset {
                        snapshot: Box::new(prev),
                    });
                } else {
                    undo_ops.push(UndoOp::DeleteAsset {
                        asset_id: item.asset.id.clone(),
                    });
                }
                let next_agg = item.to_aggregate();
                write_asset_aggregate(tx, &next_agg, now)?;
                redo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(next_agg),
                });
                touched_assets.push(item.asset.id.clone());
            }

            // Reverse undo order so cascading dependencies unwind cleanly
            undo_ops.reverse();
            Ok(
                UndoTxOutcome::new((), "asset.upsert_batch", undo_ops, redo_ops, touched_assets, Vec::new())
                    .with_fts()
                    .with_xmp()
                    .with_maybe_ensure_fts(),
            )
        })
    }

    /// Load a complete full-fidelity `AssetAggregate` (v1 + v2 + v3 columns and all owned
    /// child tables) for a single asset.
    pub fn load_asset_aggregate_by_id(&self, asset_id: &str) -> StoreResult<Option<AssetAggregate>> {
        load_asset_aggregate(&self.conn, asset_id)
    }

    /// Atomically insert or overwrite a batch of full-fidelity `AssetAggregate` records
    /// (preserving v2/v3 columns, `asset_payloads`, `asset_members`, `asset_quality`,
    /// `asset_ai_enrichment`, `video_keyframes`, `audio_waveforms`, `asset_domain_meta`,
    /// `asset_text_content`, `asset_links`, `ocr`, `shadow_tags`, `person_ids`).
    pub fn upsert_asset_aggregates_batch(
        &mut self,
        items: &[AssetAggregate],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let mut undo_ops: Vec<UndoOp> = Vec::with_capacity(items.len());
            let mut redo_ops: Vec<UndoOp> = Vec::with_capacity(items.len());
            let mut touched_assets = Vec::with_capacity(items.len());

            for item in items {
                if item.asset.id.trim().is_empty() {
                    return Err(StoreError::InvalidArgument("asset.id cannot be empty".into()));
                }
                if let Some(prev) = load_asset_aggregate(tx, &item.asset.id)? {
                    undo_ops.push(UndoOp::UpsertAsset {
                        snapshot: Box::new(prev),
                    });
                } else {
                    undo_ops.push(UndoOp::DeleteAsset {
                        asset_id: item.asset.id.clone(),
                    });
                }
                write_asset_aggregate(tx, item, now)?;
                redo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(item.clone()),
                });
                touched_assets.push(item.asset.id.clone());
            }

            undo_ops.reverse();
            Ok(
                UndoTxOutcome::new(
                    (),
                    "asset.upsert_aggregates_batch",
                    undo_ops,
                    redo_ops,
                    touched_assets,
                    Vec::new(),
                )
                .with_fts()
                .with_xmp()
                .with_maybe_ensure_fts(),
            )
        })
    }

    /// Atomically apply partial updates to any number of assets in a single SQLite transaction.
    /// Hot-path optimized: minimal 10-column SELECT + tag-ID cache + chunked prefetch for batches.
    pub fn update_assets_batch(
        &mut self,
        patches: &[AssetPatch],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let xmp_write = self.xmp_mode == crate::XmpMode::ReadWrite;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut undo_ops = Vec::with_capacity(patches.len());
        let mut redo_ops = Vec::with_capacity(patches.len());
        let mut touched_assets = Vec::with_capacity(patches.len());
        let mut tag_cache: HashMap<String, i64> = HashMap::new();

        // Bulk prefetch existing asset rows, tags, and folders when updating >16 assets.
        let bulk_mode = patches.len() > 16;
        let bulk_tags = bulk_mode && patches.iter().any(|p| p.tags.is_some());
        let bulk_folders = bulk_mode && patches.iter().any(|p| p.folder_ids.is_some());
        let mut prefetched_assets: HashMap<
            String,
            (String, i64, i64, bool, Option<i64>, bool, String, String, i64, i64),
        > = if bulk_mode {
            HashMap::with_capacity(patches.len())
        } else {
            HashMap::new()
        };
        let mut prefetched_tags: HashMap<String, Vec<String>> = HashMap::new();
        let mut prefetched_folders: HashMap<String, Vec<String>> = HashMap::new();

        if bulk_mode {
            let mut tag_id_to_name: HashMap<i64, String> = HashMap::new();
            if bulk_tags {
                let mut stmt = tx.prepare_cached("SELECT id, name, name_lower FROM tags")?;
                let mut rows = stmt.query([])?;
                while let Some(r) = rows.next()? {
                    let tid: i64 = r.get(0)?;
                    let nm: String = r.get(1)?;
                    let low: String = r.get(2)?;
                    tag_id_to_name.insert(tid, nm);
                    tag_cache.insert(low, tid);
                }
            }
            let ids_slice: Vec<&str> = patches.iter().map(|p| p.asset_id.as_str()).collect();
            for chunk in ids_slice.chunks(500) {
                let placeholders: String = std::iter::repeat_n("?", chunk.len())
                    .collect::<Vec<_>>()
                    .join(",");
                let params_vec = rusqlite::params_from_iter(chunk.iter().copied());
                {
                    let sql = format!(
                        "SELECT id, name, star, triage, is_deleted, deleted_at_ms, \
                         is_missing, url, annotation, ai_privacy, mtime_ms \
                         FROM assets WHERE id IN ({placeholders})"
                    );
                    let mut stmt = tx.prepare(&sql)?;
                    let mut rows = stmt.query(params_vec.clone())?;
                    while let Some(r) = rows.next()? {
                        let aid: String = r.get(0)?;
                        prefetched_assets.insert(
                            aid,
                            (
                                r.get::<_, String>(1)?,
                                r.get::<_, i64>(2)?,
                                r.get::<_, i64>(3)?,
                                r.get::<_, i64>(4)? != 0,
                                r.get::<_, Option<i64>>(5)?,
                                r.get::<_, i64>(6)? != 0,
                                r.get::<_, String>(7)?,
                                r.get::<_, String>(8)?,
                                r.get::<_, i64>(9)?,
                                r.get::<_, i64>(10)?,
                            ),
                        );
                    }
                }
                if bulk_tags {
                    let sql = format!(
                        "SELECT asset_id, tag_id FROM asset_tags WHERE is_shadow = 0 AND asset_id IN ({placeholders})"
                    );
                    let mut stmt = tx.prepare(&sql)?;
                    let mut rows = stmt.query(params_vec.clone())?;
                    while let Some(r) = rows.next()? {
                        let aid: String = r.get(0)?;
                        let tid: i64 = r.get(1)?;
                        if let Some(nm) = tag_id_to_name.get(&tid) {
                            prefetched_tags.entry(aid).or_default().push(nm.clone());
                        }
                    }
                }
                if bulk_folders {
                    let sql = format!(
                        "SELECT asset_id, folder_id FROM asset_folders WHERE asset_id IN ({placeholders})"
                    );
                    let mut stmt = tx.prepare(&sql)?;
                    let mut rows = stmt.query(params_vec)?;
                    while let Some(r) = rows.next()? {
                        let aid: String = r.get(0)?;
                        let fid: String = r.get(1)?;
                        prefetched_folders.entry(aid).or_default().push(fid);
                    }
                }
            }
        }

        const MUT_SEL_SQL: &str = "SELECT name, star, triage, is_deleted, deleted_at_ms, \
             is_missing, url, annotation, ai_privacy, mtime_ms FROM assets WHERE id = ?1";

        for p in patches {
            let (
                prev_name,
                prev_star,
                prev_triage,
                prev_is_deleted,
                prev_deleted_at_ms,
                prev_is_missing,
                prev_url,
                prev_annotation,
                prev_ai_privacy,
                prev_mtime_ms,
            ): (
                String,
                i64,
                i64,
                bool,
                Option<i64>,
                bool,
                String,
                String,
                i64,
                i64,
            ) = if bulk_mode {
                prefetched_assets.remove(&p.asset_id).ok_or_else(|| {
                    StoreError::NotFound(format!("asset not found: {}", p.asset_id))
                })?
            } else {
                let mut stmt = tx.prepare_cached(MUT_SEL_SQL)?;
                let Some(row) = stmt
                    .query_row(params![p.asset_id], |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            r.get::<_, i64>(1)?,
                            r.get::<_, i64>(2)?,
                            r.get::<_, i64>(3)? != 0,
                            r.get::<_, Option<i64>>(4)?,
                            r.get::<_, i64>(5)? != 0,
                            r.get::<_, String>(6)?,
                            r.get::<_, String>(7)?,
                            r.get::<_, i64>(8)?,
                            r.get::<_, i64>(9)?,
                        ))
                    })
                    .optional()?
                else {
                    return Err(StoreError::NotFound(format!(
                        "asset not found: {}",
                        p.asset_id
                    )));
                };
                row
            };

            let prev_folders: Option<Vec<String>> = if p.folder_ids.is_some() {
                if bulk_folders {
                    Some(prefetched_folders.remove(&p.asset_id).unwrap_or_default())
                } else {
                    let mut stmt = tx.prepare_cached(
                        "SELECT folder_id FROM asset_folders WHERE asset_id = ?1",
                    )?;
                    let rows = stmt
                        .query_map(params![p.asset_id], |r| r.get::<_, String>(0))?
                        .collect::<Result<Vec<_>, _>>()?;
                    Some(rows)
                }
            } else {
                None
            };

            let prev_tags: Option<Vec<String>> = if p.tags.is_some() {
                if bulk_tags {
                    Some(prefetched_tags.remove(&p.asset_id).unwrap_or_default())
                } else {
                    let mut stmt = tx.prepare_cached(
                        "SELECT t.name FROM asset_tags at JOIN tags t ON t.id = at.tag_id \
                         WHERE at.asset_id = ?1 AND at.is_shadow = 0",
                    )?;
                    let rows = stmt
                        .query_map(params![p.asset_id], |r| r.get::<_, String>(0))?
                        .collect::<Result<Vec<_>, _>>()?;
                    Some(rows)
                }
            } else {
                None
            };

            let prev_shadow_tags: Option<Vec<String>> = if p.shadow_tags.is_some() {
                let mut stmt = tx.prepare_cached(
                    "SELECT t.name FROM asset_tags at JOIN tags t ON t.id = at.tag_id \
                     WHERE at.asset_id = ?1 AND at.is_shadow = 1",
                )?;
                let rows = stmt
                    .query_map(params![p.asset_id], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                Some(rows)
            } else {
                None
            };

            let next_name = p.name.as_deref().unwrap_or(&prev_name);
            let next_star = p.star.map(|v| v.clamp(0, 5)).unwrap_or(prev_star);
            let next_triage = p.triage.map(|v| v.clamp(0, 2)).unwrap_or(prev_triage);
            let next_del = p.is_deleted.unwrap_or(prev_is_deleted);
            let next_del_ts = p.deleted_at_ms.unwrap_or(prev_deleted_at_ms);
            let next_miss = p.is_missing.unwrap_or(prev_is_missing);
            let next_url = p.url.as_deref().unwrap_or(&prev_url);
            let next_ann = p.annotation.as_deref().unwrap_or(&prev_annotation);
            let next_priv = p.ai_privacy.unwrap_or(prev_ai_privacy);

            {
                let mut upd = tx.prepare_cached(
                    "UPDATE assets SET
                        name = ?1, star = ?2, triage = ?3, is_deleted = ?4,
                        deleted_at_ms = ?5, is_missing = ?6, url = ?7,
                        annotation = ?8, ai_privacy = ?9, mtime_ms = ?10
                     WHERE id = ?11",
                )?;
                upd.execute(params![
                    next_name,
                    next_star,
                    next_triage,
                    if next_del { 1i64 } else { 0i64 },
                    next_del_ts,
                    if next_miss { 1i64 } else { 0i64 },
                    next_url,
                    next_ann,
                    next_priv,
                    now,
                    p.asset_id,
                ])?;
            }

            if let Some(ref fids) = p.folder_ids {
                if let Some(ref prev_f) = prev_folders {
                    // Zero-HashSet diff-based folder update for common small folder lists.
                    let mut del_f_stmt = None;
                    for old_f in prev_f {
                        if !fids.iter().any(|nf| nf.trim() == old_f.as_str()) {
                            let st = match del_f_stmt {
                                Some(ref mut s) => s,
                                None => del_f_stmt.insert(tx.prepare_cached(
                                    "DELETE FROM asset_folders WHERE asset_id = ?1 AND folder_id = ?2",
                                )?),
                            };
                            st.execute(params![p.asset_id, old_f])?;
                        }
                    }
                    let mut ins_f_stmt = None;
                    for raw_f in fids {
                        let new_f = raw_f.trim();
                        if !new_f.is_empty() && !prev_f.iter().any(|of| of.as_str() == new_f) {
                            let st = match ins_f_stmt {
                                Some(ref mut s) => s,
                                None => ins_f_stmt.insert(tx.prepare_cached(
                                    "INSERT OR IGNORE INTO asset_folders (asset_id, folder_id, added_at_ms) \
                                     VALUES (?1, ?2, ?3)",
                                )?),
                            };
                            st.execute(params![p.asset_id, new_f, now])?;
                        }
                    }
                } else {
                    replace_asset_folders(&tx, &p.asset_id, fids, now)?;
                }
            }
            if let Some(ref tlist) = p.tags {
                if let Some(ref prev_t) = prev_tags {
                    // Zero-HashSet fast diff tag update for typical tag counts (<= 16):
                    // avoids per-item HashSet + String::to_lowercase heap allocations on 500-item batches.
                    let eq_ci = |a: &str, b: &str| -> bool {
                        if a.is_ascii() && b.is_ascii() {
                            a.eq_ignore_ascii_case(b)
                        } else {
                            a.to_lowercase() == b.to_lowercase()
                        }
                    };
                    if prev_t.len() <= 16 && tlist.len() <= 16 {
                        let mut del_t_stmt = None;
                        for old_t in prev_t {
                            if !tlist.iter().any(|nt| eq_ci(nt.trim(), old_t)) {
                                let low = old_t.to_lowercase();
                                let tid_opt = if let Some(&tid) = tag_cache.get(&low) {
                                    Some(tid)
                                } else {
                                    let fetched = tx
                                        .prepare_cached("SELECT id FROM tags WHERE name_lower = ?1")?
                                        .query_row(params![low], |r| r.get::<_, i64>(0))
                                        .optional()?;
                                    if let Some(tid) = fetched {
                                        tag_cache.insert(low, tid);
                                    }
                                    fetched
                                };
                                if let Some(tid) = tid_opt {
                                    let st = match del_t_stmt {
                                        Some(ref mut s) => s,
                                        None => del_t_stmt.insert(tx.prepare_cached(
                                            "DELETE FROM asset_tags WHERE asset_id = ?1 AND tag_id = ?2 AND is_shadow = 0",
                                        )?),
                                    };
                                    st.execute(params![p.asset_id, tid])?;
                                }
                            }
                        }
                        let mut ins_t_stmt = None;
                        for (idx_t, raw) in tlist.iter().enumerate() {
                            let trimmed = raw.trim();
                            if trimmed.is_empty()
                                || prev_t.iter().any(|ot| eq_ci(ot, trimmed))
                                || tlist[..idx_t].iter().any(|pt| eq_ci(pt.trim(), trimmed))
                            {
                                continue;
                            }
                            let tid = ensure_tag_id_cached(&tx, trimmed, now, &mut tag_cache)?;
                            let st = match ins_t_stmt {
                                Some(ref mut s) => s,
                                None => ins_t_stmt.insert(tx.prepare_cached(
                                    "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow) \
                                     VALUES (?1, ?2, 0)",
                                )?),
                            };
                            st.execute(params![p.asset_id, tid])?;
                        }
                    } else {
                        replace_asset_tags_cached(&tx, &p.asset_id, tlist, false, now, &mut tag_cache)?;
                    }
                } else {
                    replace_asset_tags_cached(&tx, &p.asset_id, tlist, false, now, &mut tag_cache)?;
                }
            }
            if let Some(ref slist) = p.shadow_tags {
                replace_asset_tags_cached(&tx, &p.asset_id, slist, true, now, &mut tag_cache)?;
            }

            let undo_fields = UndoOp::UpdateAssetFields {
                asset_id: p.asset_id.clone(),
                name: p.name.as_ref().map(|_| prev_name.clone()),
                rel_path: None,
                star: p.star.map(|_| prev_star),
                triage: p.triage.map(|_| prev_triage),
                is_deleted: p.is_deleted.map(|_| prev_is_deleted),
                deleted_at_ms: p.deleted_at_ms.map(|_| prev_deleted_at_ms),
                is_missing: p.is_missing.map(|_| prev_is_missing),
                url: p.url.as_ref().map(|_| prev_url.clone()),
                annotation: p.annotation.as_ref().map(|_| prev_annotation.clone()),
                ai_privacy: p.ai_privacy.map(|_| prev_ai_privacy),
                mtime_ms: Some(prev_mtime_ms),
                folder_ids: prev_folders,
                tags: prev_tags,
                shadow_tags: prev_shadow_tags,
            };
            let redo_fields = UndoOp::UpdateAssetFields {
                asset_id: p.asset_id.clone(),
                name: p.name.clone(),
                rel_path: None,
                star: p.star.map(|v| v.clamp(0, 5)),
                triage: p.triage.map(|v| v.clamp(0, 2)),
                is_deleted: p.is_deleted,
                deleted_at_ms: p.deleted_at_ms,
                is_missing: p.is_missing,
                url: p.url.clone(),
                annotation: p.annotation.clone(),
                ai_privacy: p.ai_privacy,
                mtime_ms: Some(now),
                folder_ids: p.folder_ids.clone(),
                tags: p.tags.clone(),
                shadow_tags: p.shadow_tags.clone(),
            };

            undo_ops.push(undo_fields);
            redo_ops.push(redo_fields);
            touched_assets.push(p.asset_id.clone());
        }

        let fts_touched: Vec<String> = patches
            .iter()
            .filter(|p| {
                p.name.is_some()
                    || p.annotation.is_some()
                    || p.url.is_some()
                    || p.tags.is_some()
            })
            .map(|p| p.asset_id.clone())
            .collect();
        if !fts_touched.is_empty() {
            Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &fts_touched)?;
        }
        let op = "asset.update_batch";
        let (seq, history) = commit_undo_log_entry(&tx, op, label, &undo_ops, &redo_ops, now)?;
        commit_store_tx!(self, tx, now);
        if xmp_write {
            let xmp_ids: Vec<String> = patches
                .iter()
                .filter(|p| p.star.is_some() || p.tags.is_some() || p.annotation.is_some())
                .map(|p| p.asset_id.clone())
                .collect();
            self.sync_xmp_sidecars_for_assets(&xmp_ids);
        }
        Ok(MutationReport {
            seq,
            op: op.to_string(),
            label: label.to_string(),
            touched_asset_ids: touched_assets,
            touched_folder_ids: Vec::new(),
            history,
        })
    }

    /// Atomically move/rename a managed or in-place asset's backing file on disk and update
    /// `rel_path` / `name` with symmetric `FsMove` Undo/Redo operations.
    pub fn move_asset_file(
        &mut self,
        asset_id: &str,
        new_rel_path: &str,
        new_name: Option<&str>,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let store_mode = self.mode;
        let root_dir = self.root_dir.clone();
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;

        let Some(prev) = load_asset_aggregate(&tx, asset_id)? else {
            return Err(StoreError::NotFound(format!("asset not found: {asset_id}")));
        };
        let base_dir = resolve_asset_base_dir_in_tx(&tx, store_mode, &root_dir, &prev.asset.root_id)?;
        let clean_new_rel = sanitize_relative_asset_path(new_rel_path)?;
        let old_abs = base_dir.join(prev.asset.rel_path.trim_start_matches('/'));
        let new_abs = base_dir.join(&clean_new_rel);
        if !path_is_inside(&old_abs, &base_dir) || !path_is_inside(&new_abs, &base_dir) {
            return Err(StoreError::InvalidArgument(format!(
                "move path escapes asset root: {} -> {}",
                old_abs.display(),
                new_abs.display()
            )));
        }
        if !old_abs.exists() {
            return Err(StoreError::NotFound(format!(
                "source asset file missing: {}",
                old_abs.display()
            )));
        }

        let moved_fs = if old_abs != new_abs {
            move_path_no_overwrite_exdev(&old_abs, &new_abs)?;
            true
        } else {
            false
        };

        let db_and_log = (|| -> StoreResult<(i64, HistoryState, Vec<String>)> {
            let final_name = new_name.unwrap_or(&prev.asset.name).to_string();
            let (fs_dev, fs_ino, file_mtime_ns) = stat_dev_ino_mtime_ns(&new_abs);
            if store_mode == StoreMode::InPlace {
                tx.execute(
                    "UPDATE assets SET rel_path = ?1, name = ?2, fs_dev = COALESCE(?3, fs_dev),
                        fs_ino = COALESCE(?4, fs_ino), file_mtime_ns = CASE WHEN ?5 > 0 THEN ?5 ELSE file_mtime_ns END,
                        mtime_ms = ?6 WHERE id = ?7",
                    params![clean_new_rel, final_name, fs_dev, fs_ino, file_mtime_ns, now, asset_id],
                )?;
            } else {
                tx.execute(
                    "UPDATE assets SET rel_path = ?1, name = ?2, mtime_ms = ?3 WHERE id = ?4",
                    params![clean_new_rel, final_name, now, asset_id],
                )?;
            }

            let mut touched_folders = Vec::new();
            if store_mode == StoreMode::InPlace {
                if let Ok(tf) = sync_single_asset_fs_folder(&tx, asset_id, &clean_new_rel, now) {
                    touched_folders = tf;
                }
            }

            let old_abs_str = old_abs.to_string_lossy().into_owned();
            let new_abs_str = new_abs.to_string_lossy().into_owned();
            let mut undo_ops = vec![UndoOp::UpdateAssetFields {
                asset_id: asset_id.to_string(),
                name: Some(prev.asset.name.clone()),
                rel_path: Some(prev.asset.rel_path.clone()),
                star: None,
                triage: None,
                is_deleted: None,
                deleted_at_ms: None,
                is_missing: None,
                url: None,
                annotation: None,
                ai_privacy: None,
                mtime_ms: Some(prev.asset.mtime_ms),
                folder_ids: if store_mode == StoreMode::InPlace {
                    Some(prev.folder_ids.clone())
                } else {
                    None
                },
                tags: None,
                shadow_tags: None,
            }];
            let next_folders_opt = if store_mode == StoreMode::InPlace {
                let mut stmt = tx.prepare_cached("SELECT folder_id FROM asset_folders WHERE asset_id = ?1")?;
                let fids = stmt
                    .query_map(params![asset_id], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                Some(fids)
            } else {
                None
            };
            let mut redo_ops = vec![UndoOp::UpdateAssetFields {
                asset_id: asset_id.to_string(),
                name: Some(final_name),
                rel_path: Some(clean_new_rel),
                star: None,
                triage: None,
                is_deleted: None,
                deleted_at_ms: None,
                is_missing: None,
                url: None,
                annotation: None,
                ai_privacy: None,
                mtime_ms: Some(now),
                folder_ids: next_folders_opt,
                tags: None,
                shadow_tags: None,
            }];
            if moved_fs {
                undo_ops.push(UndoOp::FsMove {
                    from_path: new_abs_str.clone(),
                    to_path: old_abs_str.clone(),
                });
                redo_ops.push(UndoOp::FsMove {
                    from_path: old_abs_str,
                    to_path: new_abs_str,
                });
            }

            let touched_assets = vec![asset_id.to_string()];
            Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &touched_assets)?;
            let (seq, history) =
                commit_undo_log_entry(&tx, "asset.move_file", label, &undo_ops, &redo_ops, now)?;
            let _ = Store::record_last_writer_in_tx(
                &tx,
                self.device_id.as_deref(),
                self.device_host.as_deref(),
                now,
            );
            Ok((seq, history, touched_folders))
        })();

        let (seq, history, touched_folders) = match db_and_log {
            Ok(v) => v,
            Err(e) => {
                if moved_fs {
                    let _ = move_path_no_overwrite_exdev(&new_abs, &old_abs);
                }
                return Err(e);
            }
        };

        if let Err(e) = tx.commit() {
            if moved_fs {
                let _ = move_path_no_overwrite_exdev(&new_abs, &old_abs);
            }
            return Err(StoreError::Sql(e));
        }
        self.note_local_write_committed(now);

        Ok(MutationReport {
            seq,
            op: "asset.move_file".to_string(),
            label: label.to_string(),
            touched_asset_ids: vec![asset_id.to_string()],
            touched_folder_ids: touched_folders,
            history,
        })
    }

    /// Atomically create a batch of folders (supporting nested parent -> child trees in one transaction).
    pub fn create_folders_batch(
        &mut self,
        folders: &[FolderCreate],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let mut undo_ops = Vec::with_capacity(folders.len());
            let mut redo_ops = Vec::with_capacity(folders.len());
            let mut touched_folders = Vec::with_capacity(folders.len());

            for f in folders {
                if f.id.trim().is_empty() {
                    return Err(StoreError::InvalidArgument("folder.id cannot be empty".into()));
                }
                if f.source != "virtual" && f.source != "fs" {
                    return Err(StoreError::InvalidArgument(format!(
                        "invalid folder source: {}",
                        f.source
                    )));
                }
                let row = f.to_row(now);
                if let Some(prev) = load_folder_row(tx, &f.id)? {
                    undo_ops.push(UndoOp::UpsertFolder { folder: prev });
                } else {
                    undo_ops.push(UndoOp::DeleteFolder {
                        folder_id: f.id.clone(),
                    });
                }
                write_folder_row(tx, &row)?;
                redo_ops.push(UndoOp::UpsertFolder { folder: row });
                touched_folders.push(f.id.clone());
            }

            // Reverse delete order on Undo so children are deleted before parents
            undo_ops.reverse();
            Ok(UndoTxOutcome::new(
                (),
                "folder.create_batch",
                undo_ops,
                redo_ops,
                Vec::new(),
                touched_folders,
            ))
        })
    }

    /// Atomically delete one or more folders, snapshotting folder rows, surviving child
    /// parent pointers, and `asset_folders` links so Undo/Redo restores the exact hierarchy.
    pub fn delete_folders(
        &mut self,
        folder_ids: &[String],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, _now| {
            let target_set: HashSet<&str> = folder_ids.iter().map(String::as_str).collect();

            // Snapshot existing target folders
            let mut snap_folders: Vec<FolderRow> = Vec::new();
            for fid in folder_ids {
                if let Some(row) = load_folder_row(tx, fid)? {
                    snap_folders.push(row);
                }
            }
            if snap_folders.is_empty() {
                return Err(StoreError::NotFound("no matching folders to delete".into()));
            }

            // Topologically order parents before children so Undo re-inserts parents first!
            let ordered_folders = topo_sort_folders(snap_folders);

            // Snapshot surviving child folders whose parent_id will become NULL
            let mut orphaned_children: Vec<(String, String)> = Vec::new();
            for f in &ordered_folders {
                let mut stmt = tx.prepare_cached("SELECT id FROM folders WHERE parent_id = ?1")?;
                let kids: Vec<String> = stmt
                    .query_map(params![f.id], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                for kid in kids {
                    if !target_set.contains(kid.as_str()) {
                        orphaned_children.push((kid, f.id.clone()));
                    }
                }
            }

            // Snapshot all asset_folders links that will cascade-delete
            let mut lost_links: Vec<(String, String, i64)> = Vec::new();
            let mut touched_assets = HashSet::new();
            for f in &ordered_folders {
                let mut stmt = tx.prepare_cached(
                    "SELECT asset_id, folder_id, added_at_ms FROM asset_folders WHERE folder_id = ?1",
                )?;
                let mut rows = stmt.query(params![f.id])?;
                while let Some(r) = rows.next()? {
                    let aid: String = r.get(0)?;
                    let fid: String = r.get(1)?;
                    let ts: i64 = r.get(2)?;
                    touched_assets.insert(aid.clone());
                    lost_links.push((aid, fid, ts));
                }
            }

            // Perform delete (children first or any order since parent_id is ON DELETE SET NULL)
            let mut redo_ops: Vec<UndoOp> = Vec::new();
            let mut touched_folders: Vec<String> = Vec::new();
            let mut del_stmt = tx.prepare_cached("DELETE FROM folders WHERE id = ?1")?;
            for f in ordered_folders.iter().rev() {
                del_stmt.execute(params![f.id])?;
                redo_ops.push(UndoOp::DeleteFolder {
                    folder_id: f.id.clone(),
                });
                touched_folders.push(f.id.clone());
            }

            let mut undo_ops: Vec<UndoOp> = Vec::new();
            for f in ordered_folders {
                undo_ops.push(UndoOp::UpsertFolder { folder: f });
            }
            for (kid, old_parent) in orphaned_children {
                undo_ops.push(UndoOp::SetFolderParent {
                    folder_id: kid,
                    parent_id: Some(old_parent),
                });
            }
            if !lost_links.is_empty() {
                undo_ops.push(UndoOp::RestoreAssetFolderLinks { links: lost_links });
            }

            let mut asset_list: Vec<String> = touched_assets.into_iter().collect();
            asset_list.sort();
            Ok(UndoTxOutcome::new(
                (),
                "folder.delete",
                undo_ops,
                redo_ops,
                asset_list,
                touched_folders,
            ))
        })
    }

    /// Atomically update a folder's AI/MCP/Cloud privacy flags with Undo + Redo capture.
    pub fn set_folder_privacy(
        &mut self,
        folder_id: &str,
        update: FolderPrivacyUpdate,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let Some(prev) = load_folder_row(tx, folder_id)? else {
                return Err(StoreError::NotFound(format!(
                    "folder not found: {folder_id}"
                )));
            };

            tx.prepare_cached(
                "UPDATE folders
                 SET ai_indexing_allowed = ?1, mcp_visible = ?2, cloud_ai_allowed = ?3, updated_at_ms = ?4
                 WHERE id = ?5",
            )?
            .execute(params![
                if update.ai_indexing_allowed { 1i64 } else { 0i64 },
                if update.mcp_visible { 1i64 } else { 0i64 },
                if update.cloud_ai_allowed { 1i64 } else { 0i64 },
                now,
                folder_id,
            ])?;

            let undo_ops = vec![UndoOp::SetFolderPrivacy {
                folder_id: folder_id.to_string(),
                ai_indexing_allowed: prev.ai_indexing_allowed,
                mcp_visible: prev.mcp_visible,
                cloud_ai_allowed: prev.cloud_ai_allowed,
            }];
            let redo_ops = vec![UndoOp::SetFolderPrivacy {
                folder_id: folder_id.to_string(),
                ai_indexing_allowed: update.ai_indexing_allowed,
                mcp_visible: update.mcp_visible,
                cloud_ai_allowed: update.cloud_ai_allowed,
            }];

            Ok(UndoTxOutcome::new(
                (),
                "folder.set_privacy",
                undo_ops,
                redo_ops,
                Vec::new(),
                vec![folder_id.to_string()],
            ))
        })
    }

    /// Atomically mutate tags or asset-tag assignments with full Undo + Redo capture.
    pub fn mutate_tags(
        &mut self,
        mutation: &TagMutation,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut undo_ops: Vec<UndoOp> = Vec::new();
        let mut redo_ops: Vec<UndoOp> = Vec::new();
        let mut touched_assets: HashSet<String> = HashSet::new();

        match mutation {
            TagMutation::AddToAssets {
                asset_ids,
                tags,
                is_shadow,
            } => {
                let sh = if *is_shadow { 1i64 } else { 0i64 };
                let mut added: Vec<(String, String, bool)> = Vec::new();
                for t in tags {
                    let Some(tid) = ensure_tag_id(&tx, t, now)? else {
                        continue;
                    };
                    for aid in asset_ids {
                        let inserted = tx.execute(
                            "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow)
                             VALUES (?1, ?2, ?3)",
                            params![aid, tid, sh],
                        )?;
                        if inserted > 0 {
                            added.push((aid.clone(), t.trim().to_string(), *is_shadow));
                            touched_assets.insert(aid.clone());
                        }
                    }
                }
                if !added.is_empty() {
                    undo_ops.push(UndoOp::RemoveAssetTagLinks {
                        links: added.clone(),
                    });
                    redo_ops.push(UndoOp::AddAssetTagLinks { links: added });
                }
            }
            TagMutation::RemoveFromAssets {
                asset_ids,
                tags,
                is_shadow,
            } => {
                let sh = if *is_shadow { 1i64 } else { 0i64 };
                let mut removed: Vec<(String, String, bool)> = Vec::new();
                for t in tags {
                    let low = t.trim().to_lowercase();
                    let Some(tag_row) = load_tag_row_by_lower(&tx, &low)? else {
                        continue;
                    };
                    for aid in asset_ids {
                        let del = tx.execute(
                            "DELETE FROM asset_tags WHERE asset_id = ?1 AND tag_id = ?2 AND is_shadow = ?3",
                            params![aid, tag_row.id, sh],
                        )?;
                        if del > 0 {
                            removed.push((aid.clone(), tag_row.name.clone(), *is_shadow));
                            touched_assets.insert(aid.clone());
                        }
                    }
                }
                if !removed.is_empty() {
                    undo_ops.push(UndoOp::AddAssetTagLinks {
                        links: removed.clone(),
                    });
                    redo_ops.push(UndoOp::RemoveAssetTagLinks { links: removed });
                }
            }
            TagMutation::RenameTag { from, to } => {
                let from_low = from.trim().to_lowercase();
                let to_clean = to.trim();
                let to_low = to_clean.to_lowercase();
                if from_low.is_empty() || to_clean.is_empty() {
                    return Err(StoreError::InvalidArgument("tag names cannot be empty".into()));
                }
                let Some(src_tag) = load_tag_row_by_lower(&tx, &from_low)? else {
                    return Err(StoreError::NotFound(format!("tag not found: {from}")));
                };
                // Collect all existing links on src_tag
                let links: Vec<(String, bool)> = {
                    let mut stmt = tx.prepare_cached(
                        "SELECT asset_id, is_shadow FROM asset_tags WHERE tag_id = ?1",
                    )?;
                    let rows = stmt.query_map(params![src_tag.id], |r| {
                        Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)? != 0))
                    })?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                if from_low == to_low {
                    // Case-only rename
                    let mut next_tag = src_tag.clone();
                    next_tag.name = to_clean.to_string();
                    next_tag.updated_at_ms = now;
                    tx.execute(
                        "UPDATE tags SET name = ?1, updated_at_ms = ?2 WHERE id = ?3",
                        params![to_clean, now, src_tag.id],
                    )?;
                    for (aid, _) in &links {
                        touched_assets.insert(aid.clone());
                    }
                    undo_ops.push(UndoOp::UpsertTag { tag: src_tag });
                    redo_ops.push(UndoOp::UpsertTag { tag: next_tag });
                } else {
                    // Merge/rename into target tag
                    let dst_existed = load_tag_row_by_lower(&tx, &to_low)?;
                    let dst_tid = ensure_tag_id(&tx, to_clean, now)?.unwrap();
                    let mut newly_added_dst = Vec::new();
                    let mut removed_src = Vec::new();
                    for (aid, is_sh) in &links {
                        let sh = if *is_sh { 1i64 } else { 0i64 };
                        let ins = tx.execute(
                            "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow) VALUES (?1, ?2, ?3)",
                            params![aid, dst_tid, sh],
                        )?;
                        if ins > 0 {
                            newly_added_dst.push((aid.clone(), to_clean.to_string(), *is_sh));
                        }
                        removed_src.push((aid.clone(), src_tag.name.clone(), *is_sh));
                        touched_assets.insert(aid.clone());
                    }
                    tx.execute("DELETE FROM tags WHERE id = ?1", params![src_tag.id])?;

                    undo_ops.push(UndoOp::UpsertTag {
                        tag: src_tag.clone(),
                    });
                    if !removed_src.is_empty() {
                        undo_ops.push(UndoOp::AddAssetTagLinks {
                            links: removed_src.clone(),
                        });
                    }
                    if !newly_added_dst.is_empty() {
                        undo_ops.push(UndoOp::RemoveAssetTagLinks {
                            links: newly_added_dst.clone(),
                        });
                    }
                    if dst_existed.is_none() {
                        undo_ops.push(UndoOp::DeleteTag {
                            name_lower: to_low.clone(),
                        });
                    }

                    if let Some(dst_now) = load_tag_row_by_lower(&tx, &to_low)? {
                        redo_ops.push(UndoOp::UpsertTag { tag: dst_now });
                    }
                    if !newly_added_dst.is_empty() {
                        redo_ops.push(UndoOp::AddAssetTagLinks {
                            links: newly_added_dst,
                        });
                    }
                    redo_ops.push(UndoOp::DeleteTag {
                        name_lower: src_tag.name_lower,
                    });
                }
            }
            TagMutation::MergeTags { sources, target } => {
                let target_clean = target.trim();
                let target_low = target_clean.to_lowercase();
                if target_clean.is_empty() {
                    return Err(StoreError::InvalidArgument("target tag cannot be empty".into()));
                }
                let dst_existed = load_tag_row_by_lower(&tx, &target_low)?;
                let dst_tid = ensure_tag_id(&tx, target_clean, now)?.unwrap();
                let mut added_to_dst = Vec::new();

                for s in sources {
                    let s_low = s.trim().to_lowercase();
                    if s_low.is_empty() || s_low == target_low {
                        continue;
                    }
                    let Some(src_tag) = load_tag_row_by_lower(&tx, &s_low)? else {
                        continue;
                    };
                    let links: Vec<(String, bool)> = {
                        let mut stmt = tx.prepare_cached(
                            "SELECT asset_id, is_shadow FROM asset_tags WHERE tag_id = ?1",
                        )?;
                        let rows = stmt.query_map(params![src_tag.id], |r| {
                            Ok((r.get::<_, String>(0)?, r.get::<_, i64>(1)? != 0))
                        })?;
                        rows.collect::<Result<Vec<_>, _>>()?
                    };
                    let mut restored_src = Vec::new();
                    for (aid, is_sh) in links {
                        let sh = if is_sh { 1i64 } else { 0i64 };
                        let ins = tx.execute(
                            "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow) VALUES (?1, ?2, ?3)",
                            params![aid, dst_tid, sh],
                        )?;
                        if ins > 0 {
                            added_to_dst.push((aid.clone(), target_clean.to_string(), is_sh));
                        }
                        restored_src.push((aid.clone(), src_tag.name.clone(), is_sh));
                        touched_assets.insert(aid);
                    }
                    tx.execute("DELETE FROM tags WHERE id = ?1", params![src_tag.id])?;
                    undo_ops.push(UndoOp::UpsertTag {
                        tag: src_tag.clone(),
                    });
                    if !restored_src.is_empty() {
                        undo_ops.push(UndoOp::AddAssetTagLinks { links: restored_src });
                    }
                    redo_ops.push(UndoOp::DeleteTag {
                        name_lower: src_tag.name_lower,
                    });
                }
                if !added_to_dst.is_empty() {
                    undo_ops.push(UndoOp::RemoveAssetTagLinks {
                        links: added_to_dst.clone(),
                    });
                    redo_ops.insert(
                        0,
                        UndoOp::AddAssetTagLinks {
                            links: added_to_dst,
                        },
                    );
                }
                if dst_existed.is_none() {
                    undo_ops.push(UndoOp::DeleteTag {
                        name_lower: target_low.clone(),
                    });
                    if let Some(dst_now) = load_tag_row_by_lower(&tx, &target_low)? {
                        redo_ops.insert(0, UndoOp::UpsertTag { tag: dst_now });
                    }
                }
            }
            TagMutation::DeleteTag { name } => {
                let low = name.trim().to_lowercase();
                let Some(src_tag) = load_tag_row_by_lower(&tx, &low)? else {
                    return Err(StoreError::NotFound(format!("tag not found: {name}")));
                };
                let links: Vec<(String, String, bool)> = {
                    let mut stmt = tx.prepare_cached(
                        "SELECT asset_id, is_shadow FROM asset_tags WHERE tag_id = ?1",
                    )?;
                    let rows = stmt.query_map(params![src_tag.id], |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            src_tag.name.clone(),
                            r.get::<_, i64>(1)? != 0,
                        ))
                    })?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                for (aid, _, _) in &links {
                    touched_assets.insert(aid.clone());
                }
                tx.execute("DELETE FROM tags WHERE id = ?1", params![src_tag.id])?;
                undo_ops.push(UndoOp::UpsertTag {
                    tag: src_tag.clone(),
                });
                if !links.is_empty() {
                    undo_ops.push(UndoOp::AddAssetTagLinks { links });
                }
                redo_ops.push(UndoOp::DeleteTag {
                    name_lower: src_tag.name_lower,
                });
            }
            TagMutation::SetStarred { name, starred } => {
                let low = name.trim().to_lowercase();
                let prev = load_tag_row_by_lower(&tx, &low)?;
                let tid = ensure_tag_id(&tx, name, now)?
                    .ok_or_else(|| StoreError::InvalidArgument("tag name cannot be empty".into()))?;
                tx.execute(
                    "UPDATE tags SET is_starred = ?1, updated_at_ms = ?2 WHERE id = ?3",
                    params![if *starred { 1i64 } else { 0i64 }, now, tid],
                )?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertTag { tag: p });
                } else {
                    undo_ops.push(UndoOp::DeleteTag {
                        name_lower: low.clone(),
                    });
                }
                if let Some(after) = load_tag_row_by_lower(&tx, &low)? {
                    redo_ops.push(UndoOp::UpsertTag { tag: after });
                }
            }
        }

        let mut asset_list: Vec<String> = touched_assets.into_iter().collect();
        asset_list.sort();
        Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &asset_list)?;

        let op = "tag.mutate";
        let (seq, history) = commit_undo_log_entry(&tx, op, label, &undo_ops, &redo_ops, now)?;
        commit_store_tx!(self, tx, now);
        self.sync_xmp_sidecars_for_assets(&asset_list);

        Ok(MutationReport {
            seq,
            op: op.to_string(),
            label: label.to_string(),
            touched_asset_ids: asset_list,
            touched_folder_ids: Vec::new(),
            history,
        })
    }

    /// Atomically mutate v7 workflow or 1:1 extended metadata tables with full Undo + Redo capture.
    pub fn mutate_workflow(
        &mut self,
        mutation: &WorkflowMutation,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut undo_ops: Vec<UndoOp> = Vec::new();
        let mut redo_ops: Vec<UndoOp> = Vec::new();
        let mut touched_assets: Vec<String> = Vec::new();
        let mut touched_folders: Vec<String> = Vec::new();

        match mutation {
            WorkflowMutation::UpsertStack(stack) => {
                // Snapshot existing stack with same ID and any other stack whose members will be stolen
                let mut affected_stack_ids: HashSet<String> = HashSet::new();
                affected_stack_ids.insert(stack.id.clone());
                for mid in &stack.member_ids {
                    if let Some(existing_sid) = tx
                        .query_row(
                            "SELECT stack_id FROM stack_members WHERE asset_id = ?1",
                            params![mid],
                            |r| r.get::<_, String>(0),
                        )
                        .optional()?
                    {
                        affected_stack_ids.insert(existing_sid);
                    }
                }
                let existed_self = load_stack_row(&tx, &stack.id)?.is_some();
                if !existed_self {
                    undo_ops.push(UndoOp::DeleteStack {
                        stack_id: stack.id.clone(),
                    });
                }
                for sid in affected_stack_ids {
                    if let Some(prev_s) = load_stack_row(&tx, &sid)? {
                        undo_ops.push(UndoOp::UpsertStack { stack: prev_s });
                    }
                }
                write_stack_row(&tx, stack)?;
                redo_ops.push(UndoOp::UpsertStack {
                    stack: stack.clone(),
                });
                touched_assets.extend(stack.member_ids.iter().cloned());
            }
            WorkflowMutation::DissolveStack { stack_id } => {
                let Some(prev) = load_stack_row(&tx, stack_id)? else {
                    return Err(StoreError::NotFound(format!("stack not found: {stack_id}")));
                };
                touched_assets.extend(prev.member_ids.iter().cloned());
                tx.execute("DELETE FROM stacks WHERE id = ?1", params![stack_id])?;
                undo_ops.push(UndoOp::UpsertStack { stack: prev });
                redo_ops.push(UndoOp::DeleteStack {
                    stack_id: stack_id.clone(),
                });
            }
            WorkflowMutation::SetTagSynonym { alias, canonical } => {
                let low = alias.trim().to_lowercase();
                let canon = canonical.trim().to_string();
                if low.is_empty() || canon.is_empty() {
                    return Err(StoreError::InvalidArgument(
                        "synonym alias and canonical must be non-empty".into(),
                    ));
                }
                let prev: Option<String> = tx
                    .query_row(
                        "SELECT canonical FROM tag_synonyms WHERE alias_lower = ?1",
                        params![low],
                        |r| r.get(0),
                    )
                    .optional()?;
                tx.execute(
                    "INSERT INTO tag_synonyms (alias_lower, canonical) VALUES (?1, ?2)
                     ON CONFLICT(alias_lower) DO UPDATE SET canonical = excluded.canonical",
                    params![low, canon],
                )?;
                undo_ops.push(UndoOp::SetTagSynonym {
                    alias_lower: low.clone(),
                    canonical: prev,
                });
                redo_ops.push(UndoOp::SetTagSynonym {
                    alias_lower: low,
                    canonical: Some(canon),
                });
            }
            WorkflowMutation::RemoveTagSynonym { alias } => {
                let low = alias.trim().to_lowercase();
                let prev: Option<String> = tx
                    .query_row(
                        "SELECT canonical FROM tag_synonyms WHERE alias_lower = ?1",
                        params![low],
                        |r| r.get(0),
                    )
                    .optional()?;
                tx.execute("DELETE FROM tag_synonyms WHERE alias_lower = ?1", params![low])?;
                undo_ops.push(UndoOp::SetTagSynonym {
                    alias_lower: low.clone(),
                    canonical: prev,
                });
                redo_ops.push(UndoOp::SetTagSynonym {
                    alias_lower: low,
                    canonical: None,
                });
            }
            WorkflowMutation::SetTagParents { child, parents } => {
                let low = child.trim().to_lowercase();
                if low.is_empty() {
                    return Err(StoreError::InvalidArgument("child tag cannot be empty".into()));
                }
                let prev_parents: Vec<String> = {
                    let mut stmt = tx.prepare_cached(
                        "SELECT parent_canonical FROM tag_parents WHERE child_lower = ?1 ORDER BY parent_canonical",
                    )?;
                    let rows = stmt.query_map(params![low], |r| r.get::<_, String>(0))?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                tx.execute("DELETE FROM tag_parents WHERE child_lower = ?1", params![low])?;
                let mut clean_parents = Vec::new();
                for p in parents {
                    let pt = p.trim();
                    if !pt.is_empty() {
                        tx.execute(
                            "INSERT OR IGNORE INTO tag_parents (child_lower, parent_canonical) VALUES (?1, ?2)",
                            params![low, pt],
                        )?;
                        clean_parents.push(pt.to_string());
                    }
                }
                undo_ops.push(UndoOp::SetTagParents {
                    child_lower: low.clone(),
                    parents: prev_parents,
                });
                redo_ops.push(UndoOp::SetTagParents {
                    child_lower: low,
                    parents: clean_parents,
                });
            }
            WorkflowMutation::UpsertExclusiveFolderGroup(group) => {
                let prev: Option<ExclusiveFolderGroupRow> = tx
                    .query_row(
                        "SELECT id, name, folder_ids_json FROM exclusive_folder_groups WHERE id = ?1",
                        params![group.id],
                        |r| {
                            Ok(ExclusiveFolderGroupRow {
                                id: r.get(0)?,
                                name: r.get(1)?,
                                folder_ids_json: r.get(2)?,
                            })
                        },
                    )
                    .optional()?;
                tx.execute(
                    "INSERT INTO exclusive_folder_groups (id, name, folder_ids_json)
                     VALUES (?1, ?2, ?3)
                     ON CONFLICT(id) DO UPDATE SET name = excluded.name, folder_ids_json = excluded.folder_ids_json",
                    params![group.id, group.name, group.folder_ids_json],
                )?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertExclusiveFolderGroup { group: p });
                } else {
                    undo_ops.push(UndoOp::DeleteExclusiveFolderGroup {
                        group_id: group.id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertExclusiveFolderGroup {
                    group: group.clone(),
                });
            }
            WorkflowMutation::DeleteExclusiveFolderGroup { group_id } => {
                let prev: Option<ExclusiveFolderGroupRow> = tx
                    .query_row(
                        "SELECT id, name, folder_ids_json FROM exclusive_folder_groups WHERE id = ?1",
                        params![group_id],
                        |r| {
                            Ok(ExclusiveFolderGroupRow {
                                id: r.get(0)?,
                                name: r.get(1)?,
                                folder_ids_json: r.get(2)?,
                            })
                        },
                    )
                    .optional()?;
                let Some(p) = prev else {
                    return Err(StoreError::NotFound(format!(
                        "exclusive folder group not found: {group_id}"
                    )));
                };
                tx.execute(
                    "DELETE FROM exclusive_folder_groups WHERE id = ?1",
                    params![group_id],
                )?;
                undo_ops.push(UndoOp::UpsertExclusiveFolderGroup { group: p });
                redo_ops.push(UndoOp::DeleteExclusiveFolderGroup {
                    group_id: group_id.clone(),
                });
            }
            WorkflowMutation::UpsertAutoTriageRule(rule) => {
                let prev: Option<AutoTriageRuleRow> = tx
                    .query_row(
                        "SELECT id, name, enabled, rule_json, sort_order FROM auto_triage_rules WHERE id = ?1",
                        params![rule.id],
                        |r| {
                            Ok(AutoTriageRuleRow {
                                id: r.get(0)?,
                                name: r.get(1)?,
                                enabled: r.get::<_, i64>(2)? != 0,
                                rule_json: r.get(3)?,
                                sort_order: r.get(4)?,
                            })
                        },
                    )
                    .optional()?;
                tx.execute(
                    "INSERT INTO auto_triage_rules (id, name, enabled, rule_json, sort_order)
                     VALUES (?1, ?2, ?3, ?4, ?5)
                     ON CONFLICT(id) DO UPDATE SET
                        name = excluded.name,
                        enabled = excluded.enabled,
                        rule_json = excluded.rule_json,
                        sort_order = excluded.sort_order",
                    params![
                        rule.id,
                        rule.name,
                        if rule.enabled { 1i64 } else { 0i64 },
                        rule.rule_json,
                        rule.sort_order,
                    ],
                )?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertAutoTriageRule { rule: p });
                } else {
                    undo_ops.push(UndoOp::DeleteAutoTriageRule {
                        rule_id: rule.id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertAutoTriageRule { rule: rule.clone() });
            }
            WorkflowMutation::DeleteAutoTriageRule { rule_id } => {
                let prev: Option<AutoTriageRuleRow> = tx
                    .query_row(
                        "SELECT id, name, enabled, rule_json, sort_order FROM auto_triage_rules WHERE id = ?1",
                        params![rule_id],
                        |r| {
                            Ok(AutoTriageRuleRow {
                                id: r.get(0)?,
                                name: r.get(1)?,
                                enabled: r.get::<_, i64>(2)? != 0,
                                rule_json: r.get(3)?,
                                sort_order: r.get(4)?,
                            })
                        },
                    )
                    .optional()?;
                let Some(p) = prev else {
                    return Err(StoreError::NotFound(format!(
                        "auto triage rule not found: {rule_id}"
                    )));
                };
                tx.execute(
                    "DELETE FROM auto_triage_rules WHERE id = ?1",
                    params![rule_id],
                )?;
                undo_ops.push(UndoOp::UpsertAutoTriageRule { rule: p });
                redo_ops.push(UndoOp::DeleteAutoTriageRule {
                    rule_id: rule_id.clone(),
                });
            }
            WorkflowMutation::UpsertMoodboard(board) => {
                let prev = load_moodboard_row(&tx, &board.id)?;
                write_moodboard_row(&tx, board)?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertMoodboard { board: p });
                } else {
                    undo_ops.push(UndoOp::DeleteMoodboard {
                        board_id: board.id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertMoodboard {
                    board: board.clone(),
                });
            }
            WorkflowMutation::DeleteMoodboard { board_id } => {
                let Some(prev) = load_moodboard_row(&tx, board_id)? else {
                    return Err(StoreError::NotFound(format!(
                        "moodboard not found: {board_id}"
                    )));
                };
                tx.execute("DELETE FROM moodboards WHERE id = ?1", params![board_id])?;
                undo_ops.push(UndoOp::UpsertMoodboard { board: prev });
                redo_ops.push(UndoOp::DeleteMoodboard {
                    board_id: board_id.clone(),
                });
            }
            WorkflowMutation::SetFolderBlueprint {
                folder_id,
                blueprint_json,
            } => {
                let Some(prev) = load_folder_row(&tx, folder_id)? else {
                    return Err(StoreError::NotFound(format!(
                        "folder not found: {folder_id}"
                    )));
                };
                tx.execute(
                    "UPDATE folders SET blueprint_json = ?1, updated_at_ms = ?2 WHERE id = ?3",
                    params![blueprint_json, now, folder_id],
                )?;
                undo_ops.push(UndoOp::SetFolderBlueprint {
                    folder_id: folder_id.clone(),
                    blueprint_json: prev.blueprint_json,
                });
                redo_ops.push(UndoOp::SetFolderBlueprint {
                    folder_id: folder_id.clone(),
                    blueprint_json: blueprint_json.clone(),
                });
                touched_folders.push(folder_id.clone());
            }
            WorkflowMutation::UpsertSmartFolder(sf) => {
                let prev: Option<SmartFolderRow> = tx
                    .query_row(
                        "SELECT id, parent_id, name, icon, icon_color, description, conditions_json, sort_order, updated_at_ms
                         FROM smart_folders WHERE id = ?1",
                        params![sf.id],
                        |r| {
                            Ok(SmartFolderRow {
                                id: r.get(0)?,
                                parent_id: r.get(1)?,
                                name: r.get(2)?,
                                icon: r.get(3)?,
                                icon_color: r.get(4)?,
                                description: r.get(5)?,
                                conditions_json: r.get(6)?,
                                sort_order: r.get(7)?,
                                updated_at_ms: r.get(8)?,
                            })
                        },
                    )
                    .optional()?;
                tx.execute(
                    "INSERT INTO smart_folders (id, parent_id, name, icon, icon_color, description, conditions_json, sort_order, updated_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)
                     ON CONFLICT(id) DO UPDATE SET
                        parent_id = excluded.parent_id,
                        name = excluded.name,
                        icon = excluded.icon,
                        icon_color = excluded.icon_color,
                        description = excluded.description,
                        conditions_json = excluded.conditions_json,
                        sort_order = excluded.sort_order,
                        updated_at_ms = excluded.updated_at_ms",
                    params![
                        sf.id,
                        sf.parent_id,
                        sf.name,
                        sf.icon,
                        sf.icon_color,
                        sf.description,
                        sf.conditions_json,
                        sf.sort_order,
                        sf.updated_at_ms,
                    ],
                )?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertSmartFolder {
                        smart_folder: Box::new(p),
                    });
                } else {
                    undo_ops.push(UndoOp::DeleteSmartFolder { id: sf.id.clone() });
                }
                redo_ops.push(UndoOp::UpsertSmartFolder {
                    smart_folder: Box::new(sf.clone()),
                });
            }
            WorkflowMutation::DeleteSmartFolder { id } => {
                let prev: Option<SmartFolderRow> = tx
                    .query_row(
                        "SELECT id, parent_id, name, icon, icon_color, description, conditions_json, sort_order, updated_at_ms
                         FROM smart_folders WHERE id = ?1",
                        params![id],
                        |r| {
                            Ok(SmartFolderRow {
                                id: r.get(0)?,
                                parent_id: r.get(1)?,
                                name: r.get(2)?,
                                icon: r.get(3)?,
                                icon_color: r.get(4)?,
                                description: r.get(5)?,
                                conditions_json: r.get(6)?,
                                sort_order: r.get(7)?,
                                updated_at_ms: r.get(8)?,
                            })
                        },
                    )
                    .optional()?;
                let Some(p) = prev else {
                    return Err(StoreError::NotFound(format!("smart folder not found: {id}")));
                };
                tx.execute("DELETE FROM smart_folders WHERE id = ?1", params![id])?;
                undo_ops.push(UndoOp::UpsertSmartFolder {
                    smart_folder: Box::new(p),
                });
                redo_ops.push(UndoOp::DeleteSmartFolder { id: id.clone() });
            }
            WorkflowMutation::UpsertSavedFilter(flt) => {
                let prev: Option<SavedFilterRow> = tx
                    .query_row(
                        "SELECT id, name, rule_json, sort_order, updated_at_ms FROM saved_filters WHERE id = ?1",
                        params![flt.id],
                        |r| {
                            Ok(SavedFilterRow {
                                id: r.get(0)?,
                                name: r.get(1)?,
                                rule_json: r.get(2)?,
                                sort_order: r.get(3)?,
                                updated_at_ms: r.get(4)?,
                            })
                        },
                    )
                    .optional()?;
                tx.execute(
                    "INSERT INTO saved_filters (id, name, rule_json, sort_order, updated_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5)
                     ON CONFLICT(id) DO UPDATE SET
                        name = excluded.name,
                        rule_json = excluded.rule_json,
                        sort_order = excluded.sort_order,
                        updated_at_ms = excluded.updated_at_ms",
                    params![flt.id, flt.name, flt.rule_json, flt.sort_order, flt.updated_at_ms],
                )?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertSavedFilter { filter: p });
                } else {
                    undo_ops.push(UndoOp::DeleteSavedFilter { id: flt.id.clone() });
                }
                redo_ops.push(UndoOp::UpsertSavedFilter {
                    filter: flt.clone(),
                });
            }
            WorkflowMutation::DeleteSavedFilter { id } => {
                let prev: Option<SavedFilterRow> = tx
                    .query_row(
                        "SELECT id, name, rule_json, sort_order, updated_at_ms FROM saved_filters WHERE id = ?1",
                        params![id],
                        |r| {
                            Ok(SavedFilterRow {
                                id: r.get(0)?,
                                name: r.get(1)?,
                                rule_json: r.get(2)?,
                                sort_order: r.get(3)?,
                                updated_at_ms: r.get(4)?,
                            })
                        },
                    )
                    .optional()?;
                let Some(p) = prev else {
                    return Err(StoreError::NotFound(format!("saved filter not found: {id}")));
                };
                tx.execute("DELETE FROM saved_filters WHERE id = ?1", params![id])?;
                undo_ops.push(UndoOp::UpsertSavedFilter { filter: p });
                redo_ops.push(UndoOp::DeleteSavedFilter { id: id.clone() });
            }
            WorkflowMutation::UpsertTagGroup(group) => {
                let prev_base: Option<(String, String, Option<String>, Option<String>, i64)> = tx
                    .query_row(
                        "SELECT id, name, color, description, sort_order FROM tag_groups WHERE id = ?1",
                        params![group.id],
                        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
                    )
                    .optional()?;
                let prev = if let Some((id, name, color, description, sort_order)) = prev_base {
                    let mut stmt = tx.prepare_cached(
                        "SELECT tag_name_lower FROM tag_group_members WHERE group_id = ?1 ORDER BY sort_order ASC",
                    )?;
                    let members_lower = stmt
                        .query_map(params![id], |r| r.get::<_, String>(0))?
                        .collect::<Result<Vec<_>, _>>()?;
                    Some(TagGroupRow {
                        id,
                        name,
                        color,
                        description,
                        sort_order,
                        members_lower,
                    })
                } else {
                    None
                };
                write_tag_group_row(&tx, group)?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertTagGroup { group: p });
                } else {
                    undo_ops.push(UndoOp::DeleteTagGroup {
                        id: group.id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertTagGroup {
                    group: group.clone(),
                });
            }
            WorkflowMutation::DeleteTagGroup { id } => {
                let prev_base: Option<(String, String, Option<String>, Option<String>, i64)> = tx
                    .query_row(
                        "SELECT id, name, color, description, sort_order FROM tag_groups WHERE id = ?1",
                        params![id],
                        |r| Ok((r.get(0)?, r.get(1)?, r.get(2)?, r.get(3)?, r.get(4)?)),
                    )
                    .optional()?;
                let Some((gid, name, color, description, sort_order)) = prev_base else {
                    return Err(StoreError::NotFound(format!("tag group not found: {id}")));
                };
                let mut stmt = tx.prepare_cached(
                    "SELECT tag_name_lower FROM tag_group_members WHERE group_id = ?1 ORDER BY sort_order ASC",
                )?;
                let members_lower = stmt
                    .query_map(params![gid], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                tx.execute("DELETE FROM tag_groups WHERE id = ?1", params![gid])?;
                undo_ops.push(UndoOp::UpsertTagGroup {
                    group: TagGroupRow {
                        id: gid.clone(),
                        name,
                        color,
                        description,
                        sort_order,
                        members_lower,
                    },
                });
                redo_ops.push(UndoOp::DeleteTagGroup { id: gid });
            }
            WorkflowMutation::UpsertAssetExif(exif) => {
                let prev = tx
                    .query_row(
                        "SELECT asset_id, camera, lens, iso, aperture, focal_length, shutter_sec,
                                taken_at_ms, orientation, color_space, gps_lat, gps_lon, raw_exif_json
                         FROM asset_exif WHERE asset_id = ?1",
                        params![exif.asset_id],
                        |r| {
                            Ok(AssetExifRow {
                                asset_id: r.get(0)?,
                                camera: r.get(1)?,
                                lens: r.get(2)?,
                                iso: r.get(3)?,
                                aperture: r.get(4)?,
                                focal_length: r.get(5)?,
                                shutter_sec: r.get(6)?,
                                taken_at_ms: r.get(7)?,
                                orientation: r.get(8)?,
                                color_space: r.get(9)?,
                                gps_lat: r.get(10)?,
                                gps_lon: r.get(11)?,
                                raw_exif_json: r.get(12)?,
                            })
                        },
                    )
                    .optional()?;
                write_asset_exif(&tx, exif)?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertAssetExif { exif: Box::new(p) });
                } else {
                    undo_ops.push(UndoOp::DeleteAssetExif {
                        asset_id: exif.asset_id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertAssetExif {
                    exif: Box::new(exif.clone()),
                });
                touched_assets.push(exif.asset_id.clone());
            }
            WorkflowMutation::UpsertAssetAiMeta(ai) => {
                let prev = tx
                    .query_row(
                        "SELECT asset_id, generator, prompt, negative_prompt, model_name, model_hash,
                                sampler, scheduler, seed, steps, cfg_scale, loras_json, workflow_json, raw_params_text
                         FROM asset_ai_meta WHERE asset_id = ?1",
                        params![ai.asset_id],
                        |r| {
                            Ok(AssetAiMetaRow {
                                asset_id: r.get(0)?,
                                generator: r.get(1)?,
                                prompt: r.get(2)?,
                                negative_prompt: r.get(3)?,
                                model_name: r.get(4)?,
                                model_hash: r.get(5)?,
                                sampler: r.get(6)?,
                                scheduler: r.get(7)?,
                                seed: r.get(8)?,
                                steps: r.get(9)?,
                                cfg_scale: r.get(10)?,
                                loras_json: r.get(11)?,
                                workflow_json: r.get(12)?,
                                raw_params_text: r.get(13)?,
                            })
                        },
                    )
                    .optional()?;
                write_asset_ai_meta(&tx, ai)?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertAssetAiMeta { ai: Box::new(p) });
                } else {
                    undo_ops.push(UndoOp::DeleteAssetAiMeta {
                        asset_id: ai.asset_id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertAssetAiMeta {
                    ai: Box::new(ai.clone()),
                });
                touched_assets.push(ai.asset_id.clone());
            }
            WorkflowMutation::UpsertAssetOcr(ocr) => {
                let prev = tx
                    .query_row(
                        "SELECT asset_id, text, empty_stamp, lang, updated_at_ms FROM asset_ocr WHERE asset_id = ?1",
                        params![ocr.asset_id],
                        |r| {
                            Ok(AssetOcrRow {
                                asset_id: r.get(0)?,
                                text: r.get(1)?,
                                empty_stamp: r.get(2)?,
                                lang: r.get(3)?,
                                updated_at_ms: r.get(4)?,
                            })
                        },
                    )
                    .optional()?;
                write_asset_ocr(&tx, ocr)?;
                if let Some(p) = prev {
                    undo_ops.push(UndoOp::UpsertAssetOcr { ocr: p });
                } else {
                    undo_ops.push(UndoOp::DeleteAssetOcr {
                        asset_id: ocr.asset_id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertAssetOcr { ocr: ocr.clone() });
                touched_assets.push(ocr.asset_id.clone());
            }
        }

        Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &touched_assets)?;
        let op = "workflow.mutate";
        let (seq, history) = commit_undo_log_entry(&tx, op, label, &undo_ops, &redo_ops, now)?;
        commit_store_tx!(self, tx, now);
        Ok(MutationReport {
            seq,
            op: op.to_string(),
            label: label.to_string(),
            touched_asset_ids: touched_assets,
            touched_folder_ids: touched_folders,
            history,
        })
    }

    /// Atomically update mutable properties of an existing folder (`name`, `order_by`,
    /// `sort_increase`, `description`, `icon`, `icon_color`, `sort_order`) with Undo + Redo.
    pub fn update_folder(
        &mut self,
        folder_id: &str,
        patch: &FolderPatch,
        label: &str,
    ) -> StoreResult<(FolderRow, MutationReport)> {
        self.run_undo_tx(label, |tx, now| {
            let Some(prev) = load_folder_row(tx, folder_id)? else {
                return Err(StoreError::NotFound(format!("folder not found: {folder_id}")));
            };
            let mut next = prev.clone();
            if let Some(ref v) = patch.name {
                next.name = v.clone();
            }
            if let Some(ref v) = patch.description {
                next.description = v.clone();
            }
            if let Some(ref v) = patch.icon {
                next.icon = v.clone();
            }
            if let Some(ref v) = patch.icon_color {
                next.icon_color = v.clone();
            }
            if let Some(ref v) = patch.order_by {
                next.order_by = v.clone();
            }
            if let Some(v) = patch.sort_increase {
                next.sort_increase = v;
            }
            if let Some(v) = patch.sort_order {
                next.sort_order = v;
            }
            next.updated_at_ms = now;
            write_folder_row(tx, &next)?;
            let undo_ops = vec![UndoOp::UpsertFolder { folder: prev.clone() }];
            let redo_ops = vec![UndoOp::UpsertFolder { folder: next }];
            Ok(UndoTxOutcome::new(
                prev,
                "folder.update",
                undo_ops,
                redo_ops,
                Vec::new(),
                vec![folder_id.to_string()],
            ))
        })
    }

    /// Atomically move a folder under `new_parent_id` (or root if `None`) at optional sibling
    /// `index`, updating sibling `sort_order`s with cycle protection and Undo + Redo.
    pub fn move_folder(
        &mut self,
        folder_id: &str,
        new_parent_id: Option<&str>,
        index: Option<i64>,
        label: &str,
    ) -> StoreResult<(usize, MutationReport)> {
        self.run_undo_tx(label, |tx, now| {
            let Some(target) = load_folder_row(tx, folder_id)? else {
                return Err(StoreError::NotFound(format!("folder not found: {folder_id}")));
            };
            let dst_pid = new_parent_id.map(str::trim).filter(|s| !s.is_empty());
            if let Some(pid) = dst_pid {
                if pid == folder_id {
                    return Err(StoreError::InvalidArgument(
                        "不能把文件夹移动到它自己或它的子文件夹里".into(),
                    ));
                }
                if load_folder_row(tx, pid)?.is_none() {
                    return Err(StoreError::NotFound(format!("target folder not found: {pid}")));
                }
                // Cycle check: walk ancestors of `pid`
                let mut cur = Some(pid.to_string());
                let mut seen = HashSet::new();
                while let Some(c) = cur {
                    if !seen.insert(c.clone()) {
                        break;
                    }
                    if c == folder_id {
                        return Err(StoreError::InvalidArgument(
                            "不能把文件夹移动到它自己或它的子文件夹里".into(),
                        ));
                    }
                    cur = load_folder_row(tx, &c)?.and_then(|r| r.parent_id);
                }
            }

            // Load siblings under target parent (excluding folder_id)
            let mut sibs: Vec<FolderRow> = {
                let sql = if dst_pid.is_some() {
                    format!(
                        "SELECT {FOLDER_SELECT_COLS} FROM folders WHERE parent_id = ?1 AND id != ?2 \
                         ORDER BY sort_order ASC, name ASC, id ASC"
                    )
                } else {
                    format!(
                        "SELECT {FOLDER_SELECT_COLS} FROM folders WHERE parent_id IS NULL AND id != ?1 \
                         ORDER BY sort_order ASC, name ASC, id ASC"
                    )
                };
                let mut stmt = tx.prepare_cached(&sql)?;
                if let Some(pid) = dst_pid {
                    stmt.query_map(params![pid, folder_id], map_folder_row)?
                        .collect::<Result<Vec<_>, _>>()?
                } else {
                    stmt.query_map(params![folder_id], map_folder_row)?
                        .collect::<Result<Vec<_>, _>>()?
                }
            };

            let pos = match index {
                Some(i) if i >= 0 => (i as usize).min(sibs.len()),
                _ => sibs.len(),
            };

            let mut moved = target.clone();
            moved.parent_id = dst_pid.map(str::to_string);
            moved.updated_at_ms = now;
            sibs.insert(pos, moved);

            let mut undo_ops = Vec::new();
            let mut redo_ops = Vec::new();
            let mut touched_folders = Vec::new();

            for (i, row) in sibs.into_iter().enumerate() {
                let new_ord = i as i64;
                let orig = if row.id == folder_id {
                    target.clone()
                } else {
                    row.clone()
                };
                if row.id == folder_id || row.sort_order != new_ord {
                    let mut updated = row;
                    updated.sort_order = new_ord;
                    updated.updated_at_ms = now;
                    write_folder_row(tx, &updated)?;
                    undo_ops.push(UndoOp::UpsertFolder { folder: orig });
                    redo_ops.push(UndoOp::UpsertFolder { folder: updated.clone() });
                    touched_folders.push(updated.id);
                }
            }

            Ok(UndoTxOutcome::new(
                pos,
                "folder.move",
                undo_ops,
                redo_ops,
                Vec::new(),
                touched_folders,
            ))
        })
    }

    /// Atomically reorder sibling folders under `parent_id` (or root if `None`) with Undo + Redo.
    pub fn sort_folders(
        &mut self,
        parent_id: Option<&str>,
        order: &[String],
        label: &str,
    ) -> StoreResult<(Vec<String>, Vec<String>, MutationReport)> {
        let ((before, after), report) = self.run_undo_tx(label, |tx, now| {
            let pid_opt = parent_id.map(str::trim).filter(|s| !s.is_empty());
            if let Some(pid) = pid_opt {
                if load_folder_row(tx, pid)?.is_none() {
                    return Err(StoreError::NotFound(format!("parent folder not found: {pid}")));
                }
            }

            let mut sibs: Vec<FolderRow> = {
                let sql = if pid_opt.is_some() {
                    format!(
                        "SELECT {FOLDER_SELECT_COLS} FROM folders WHERE parent_id = ?1 \
                         ORDER BY sort_order ASC, name ASC, id ASC"
                    )
                } else {
                    format!(
                        "SELECT {FOLDER_SELECT_COLS} FROM folders WHERE parent_id IS NULL \
                         ORDER BY sort_order ASC, name ASC, id ASC"
                    )
                };
                let mut stmt = tx.prepare_cached(&sql)?;
                if let Some(pid) = pid_opt {
                    stmt.query_map(params![pid], map_folder_row)?
                        .collect::<Result<Vec<_>, _>>()?
                } else {
                    stmt.query_map([], map_folder_row)?
                        .collect::<Result<Vec<_>, _>>()?
                }
            };

            let before: Vec<String> = sibs.iter().map(|f| f.id.clone()).collect();
            let rank: HashMap<&str, usize> = order.iter().enumerate().map(|(i, s)| (s.as_str(), i)).collect();
            let fallback = rank.len();
            sibs.sort_by_key(|f| rank.get(f.id.as_str()).copied().unwrap_or(fallback));
            let after: Vec<String> = sibs.iter().map(|f| f.id.clone()).collect();

            let mut undo_ops = Vec::new();
            let mut redo_ops = Vec::new();
            let mut touched_folders = Vec::new();
            for (idx, row) in sibs.into_iter().enumerate() {
                let ord = idx as i64;
                if row.sort_order != ord {
                    let mut next = row.clone();
                    next.sort_order = ord;
                    next.updated_at_ms = now;
                    write_folder_row(tx, &next)?;
                    undo_ops.push(UndoOp::UpsertFolder { folder: row });
                    redo_ops.push(UndoOp::UpsertFolder { folder: next.clone() });
                    touched_folders.push(next.id);
                }
            }

            Ok(UndoTxOutcome::new(
                (before, after),
                "folder.sort",
                undo_ops,
                redo_ops,
                Vec::new(),
                touched_folders,
            ))
        })?;
        Ok((before, after, report))
    }

    /// Delete a folder (either `recursive = true` deleting the whole subtree, or
    /// `recursive = false` promoting direct children to the deleted folder's parent),
    /// with full reversible Undo + Redo restoring hierarchy and `asset_folders` links.
    pub fn delete_folder_tree(
        &mut self,
        fid: &str,
        recursive: bool,
        label: &str,
    ) -> StoreResult<(String, usize, MutationReport)> {
        let ((root_name, unfiled_count), report) = self.run_undo_tx(label, |tx, now| {
            let Some(root_row) = load_folder_row(tx, fid)? else {
                return Err(StoreError::NotFound(format!("folder not found: {fid}")));
            };
            let root_name = root_row.name.clone();
            let root_parent = root_row.parent_id.clone();

            // Collect all folders to delete
            let mut snap_folders: Vec<FolderRow> = vec![root_row];
            if recursive {
                let mut stack = vec![fid.to_string()];
                let mut seen = HashSet::new();
                seen.insert(fid.to_string());
                let sql = format!("SELECT {FOLDER_SELECT_COLS} FROM folders WHERE parent_id = ?1");
                while let Some(cur) = stack.pop() {
                    let kids: Vec<FolderRow> = {
                        let mut stmt = tx.prepare_cached(&sql)?;
                        let rows = stmt.query_map(params![cur], map_folder_row)?;
                        rows.collect::<Result<Vec<_>, _>>()?
                    };
                    for k in kids {
                        if seen.insert(k.id.clone()) {
                            stack.push(k.id.clone());
                            snap_folders.push(k);
                        }
                    }
                }
            }
            let ordered = topo_sort_folders(snap_folders);
            let del_set: HashSet<&str> = ordered.iter().map(|f| f.id.as_str()).collect();

            // Direct children that survive when recursive == false get reparented to `root_parent`
            let mut reparented: Vec<(String, Option<String>)> = Vec::new();
            if !recursive {
                let mut stmt = tx.prepare_cached("SELECT id FROM folders WHERE parent_id = ?1")?;
                let kids: Vec<String> = stmt
                    .query_map(params![fid], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                for kid in kids {
                    if !del_set.contains(kid.as_str()) {
                        reparented.push((kid, Some(fid.to_string())));
                    }
                }
            }

            // Snapshot all asset_folders links that will cascade-delete
            let mut lost_links: Vec<(String, String, i64)> = Vec::new();
            let mut touched_assets = HashSet::new();
            for f in &ordered {
                let mut stmt = tx.prepare_cached(
                    "SELECT asset_id, folder_id, added_at_ms FROM asset_folders WHERE folder_id = ?1",
                )?;
                let mut rows = stmt.query(params![f.id])?;
                while let Some(r) = rows.next()? {
                    let aid: String = r.get(0)?;
                    let folder_id: String = r.get(1)?;
                    let ts: i64 = r.get(2)?;
                    touched_assets.insert(aid.clone());
                    lost_links.push((aid, folder_id, ts));
                }
            }

            // Execute reparents + deletes
            let mut redo_ops = Vec::new();
            let mut touched_folders = Vec::new();
            {
                let mut upd = tx.prepare_cached(
                    "UPDATE folders SET parent_id = ?1, updated_at_ms = ?2 WHERE id = ?3",
                )?;
                for (kid, _) in &reparented {
                    upd.execute(params![root_parent, now, kid])?;
                    redo_ops.push(UndoOp::SetFolderParent {
                        folder_id: kid.clone(),
                        parent_id: root_parent.clone(),
                    });
                    touched_folders.push(kid.clone());
                }
            }
            {
                let mut del = tx.prepare_cached("DELETE FROM folders WHERE id = ?1")?;
                for f in ordered.iter().rev() {
                    del.execute(params![f.id])?;
                    redo_ops.push(UndoOp::DeleteFolder {
                        folder_id: f.id.clone(),
                    });
                    touched_folders.push(f.id.clone());
                }
            }

            let mut undo_ops = Vec::new();
            for f in ordered {
                undo_ops.push(UndoOp::UpsertFolder { folder: f });
            }
            for (kid, old_parent) in reparented {
                undo_ops.push(UndoOp::SetFolderParent {
                    folder_id: kid,
                    parent_id: old_parent,
                });
            }
            if !lost_links.is_empty() {
                undo_ops.push(UndoOp::RestoreAssetFolderLinks { links: lost_links });
            }

            let mut asset_list: Vec<String> = touched_assets.into_iter().collect();
            asset_list.sort();
            let unfiled_count = asset_list.len();
            Ok(UndoTxOutcome::new(
                (root_name, unfiled_count),
                "folder.delete",
                undo_ops,
                redo_ops,
                asset_list,
                touched_folders,
            ))
        })?;
        Ok((root_name, unfiled_count, report))
    }

    /// Atomically rename/move a batch of managed or in-place assets `(asset_id, new_rel_path, new_name)`
    /// in a single transaction + single Undo/Redo entry with rollback on partial FS failure.
    pub fn move_assets_batch(
        &mut self,
        moves: &[(String, String, String)],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let store_mode = self.mode;
        let root_dir = self.root_dir.clone();
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let asset_sel_sql = format!("SELECT {ASSET_SELECT_COLS} FROM assets WHERE id = ?1");

        let mut undo_ops = Vec::with_capacity(moves.len() * 2);
        let mut redo_ops = Vec::with_capacity(moves.len() * 2);
        let mut touched_assets = Vec::with_capacity(moves.len());
        let mut touched_folders = Vec::new();
        let mut completed_fs: Vec<(std::path::PathBuf, std::path::PathBuf)> = Vec::new();

        let rollback_completed = |completed: &[(PathBuf, PathBuf)]| {
            for (old_p, new_p) in completed.iter().rev() {
                let _ = move_path_no_overwrite_exdev(new_p, old_p);
            }
        };

        for (aid, new_rel_raw, new_name) in moves {
            let new_rel = match sanitize_relative_asset_path(new_rel_raw) {
                Ok(r) => r,
                Err(e) => {
                    rollback_completed(&completed_fs);
                    return Err(e);
                }
            };
            let prev_asset: AssetRow = {
                let mut stmt = tx.prepare_cached(&asset_sel_sql)?;
                let Some(row) = stmt.query_row(params![aid], map_asset_row).optional()? else {
                    rollback_completed(&completed_fs);
                    return Err(StoreError::NotFound(format!("asset not found: {aid}")));
                };
                row
            };

            let base_dir = match resolve_asset_base_dir_in_tx(&tx, store_mode, &root_dir, &prev_asset.root_id) {
                Ok(b) => b,
                Err(e) => {
                    rollback_completed(&completed_fs);
                    return Err(e);
                }
            };
            let old_abs = base_dir.join(prev_asset.rel_path.trim_start_matches('/'));
            let new_abs = base_dir.join(&new_rel);
            if !path_is_inside(&old_abs, &base_dir) || !path_is_inside(&new_abs, &base_dir) {
                rollback_completed(&completed_fs);
                return Err(StoreError::InvalidArgument(format!(
                    "batch move path escapes asset root: {} -> {}",
                    old_abs.display(),
                    new_abs.display()
                )));
            }
            let mut moved_fs = false;
            if old_abs != new_abs && old_abs.exists() {
                if let Err(e) = move_path_no_overwrite_exdev(&old_abs, &new_abs) {
                    rollback_completed(&completed_fs);
                    return Err(e);
                }
                completed_fs.push((old_abs.clone(), new_abs.clone()));
                moved_fs = true;
            }

            {
                let (fs_dev, fs_ino, file_mtime_ns) = stat_dev_ino_mtime_ns(&new_abs);
                let upd_res = if store_mode == StoreMode::InPlace {
                    let mut upd = tx.prepare_cached(
                        "UPDATE assets SET rel_path = ?1, name = ?2, fs_dev = COALESCE(?3, fs_dev),
                         fs_ino = COALESCE(?4, fs_ino), file_mtime_ns = CASE WHEN ?5 > 0 THEN ?5 ELSE file_mtime_ns END,
                         mtime_ms = ?6 WHERE id = ?7",
                    )?;
                    upd.execute(params![new_rel, new_name, fs_dev, fs_ino, file_mtime_ns, now, aid])
                } else {
                    let mut upd = tx.prepare_cached(
                        "UPDATE assets SET rel_path = ?1, name = ?2, mtime_ms = ?3 WHERE id = ?4",
                    )?;
                    upd.execute(params![new_rel, new_name, now, aid])
                };
                if let Err(e) = upd_res {
                    rollback_completed(&completed_fs);
                    return Err(StoreError::Sql(e));
                }
            }

            if store_mode == StoreMode::InPlace {
                if let Ok(tf) = sync_single_asset_fs_folder(&tx, aid, &new_rel, now) {
                    touched_folders.extend(tf);
                }
            }

            undo_ops.push(UndoOp::UpdateAssetFields {
                asset_id: aid.clone(),
                name: Some(prev_asset.name.clone()),
                rel_path: Some(prev_asset.rel_path.clone()),
                star: None,
                triage: None,
                is_deleted: None,
                deleted_at_ms: None,
                is_missing: None,
                url: None,
                annotation: None,
                ai_privacy: None,
                mtime_ms: Some(prev_asset.mtime_ms),
                folder_ids: None,
                tags: None,
                shadow_tags: None,
            });
            redo_ops.push(UndoOp::UpdateAssetFields {
                asset_id: aid.clone(),
                name: Some(new_name.clone()),
                rel_path: Some(new_rel),
                star: None,
                triage: None,
                is_deleted: None,
                deleted_at_ms: None,
                is_missing: None,
                url: None,
                annotation: None,
                ai_privacy: None,
                mtime_ms: Some(now),
                folder_ids: None,
                tags: None,
                shadow_tags: None,
            });
            if moved_fs {
                let old_s = old_abs.to_string_lossy().into_owned();
                let new_s = new_abs.to_string_lossy().into_owned();
                undo_ops.push(UndoOp::FsMove {
                    from_path: new_s.clone(),
                    to_path: old_s.clone(),
                });
                redo_ops.push(UndoOp::FsMove {
                    from_path: old_s,
                    to_path: new_s,
                });
            }
            touched_assets.push(aid.clone());
        }

        let _ = Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &touched_assets);
        let op = "asset.move_batch";
        let (seq, history) = match commit_undo_log_entry(&tx, op, label, &undo_ops, &redo_ops, now)
        {
            Ok(v) => v,
            Err(e) => {
                rollback_completed(&completed_fs);
                return Err(e);
            }
        };
        let _ = Store::record_last_writer_in_tx(
            &tx,
            self.device_id.as_deref(),
            self.device_host.as_deref(),
            now,
        );
        if let Err(e) = tx.commit() {
            rollback_completed(&completed_fs);
            return Err(StoreError::Sql(e));
        }
        self.note_local_write_committed(now);

        touched_folders.sort();
        touched_folders.dedup();
        Ok(MutationReport {
            seq,
            op: op.to_string(),
            label: label.to_string(),
            touched_asset_ids: touched_assets,
            touched_folder_ids: touched_folders,
            history,
        })
    }

    /// Permanently remove assets from the catalog while moving their backing media files
    /// (primary + all compound `asset_members` companions) into out-of-library `quarantine_dir`,
    /// recording reversible `UpsertAsset` + `FsMove` Undo/Redo ops.
    /// Filesystem rollback runs outside transaction commit so even a failed `tx.commit()` restores disk state.
    pub fn quarantine_delete_assets(
        &mut self,
        asset_ids: &[String],
        quarantine_dir: &Path,
        label: &str,
    ) -> StoreResult<(Vec<String>, MutationReport)> {
        self.ensure_not_conflicted()?;
        fs::create_dir_all(quarantine_dir)?;
        let qdir_buf = quarantine_dir.to_path_buf();
        if !self.quarantine_roots.iter().any(|r| r == &qdir_buf) {
            self.quarantine_roots.push(qdir_buf);
        }

        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let media_root = self.root_dir.join("media");
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;

        let mut undo_ops = Vec::new();
        let mut redo_ops = Vec::new();
        let mut removed_ids = Vec::new();
        let mut completed_fs: Vec<(PathBuf, PathBuf)> = Vec::new();
        let rollback_completed = |completed: &[(PathBuf, PathBuf)]| {
            for (old_p, new_p) in completed.iter().rev() {
                let _ = move_path_no_overwrite_exdev(new_p, old_p);
            }
        };

        let tx_res = (|| -> StoreResult<(i64, HistoryState)> {
            let mut del_stmt = tx.prepare_cached("DELETE FROM assets WHERE id = ?1")?;
            for aid in asset_ids {
                let Some(prev) = load_asset_aggregate(&tx, aid)? else {
                    continue;
                };

                // Collect primary file + all compound member companion files (deduplicated).
                let mut rel_targets: Vec<(Option<String>, String)> = Vec::new();
                let mut seen_rels: HashSet<String> = HashSet::new();
                let prim_rel = prev.asset.rel_path.trim_start_matches('/').to_string();
                if !prim_rel.is_empty() && seen_rels.insert(prim_rel.clone()) {
                    rel_targets.push((None, prim_rel));
                }
                for m in &prev.members {
                    let mrel = m.rel_path.trim_start_matches('/').to_string();
                    if !mrel.is_empty() && seen_rels.insert(mrel.clone()) {
                        rel_targets.push((Some(m.id.clone()), mrel));
                    }
                }

                for (member_id_opt, rel) in rel_targets {
                    let orig_abs = media_root.join(&rel);
                    if !path_is_inside(&orig_abs, &media_root) {
                        return Err(StoreError::InvalidArgument(format!(
                            "quarantine asset path escapes media root: {}",
                            orig_abs.display()
                        )));
                    }
                    if !orig_abs.exists() {
                        continue;
                    }
                    let fname = orig_abs
                        .file_name()
                        .and_then(|s| s.to_str())
                        .unwrap_or(aid.as_str());
                    let dst_name = match member_id_opt {
                        None => format!("{aid}__{fname}"),
                        Some(mid) => {
                            let safe_mid: String = mid
                                .chars()
                                .map(|c| {
                                    if c.is_ascii_alphanumeric() || c == '_' || c == '-' {
                                        c
                                    } else {
                                        '_'
                                    }
                                })
                                .take(48)
                                .collect();
                            format!("{aid}__{safe_mid}__{fname}")
                        }
                    };
                    let dst = quarantine_dir.join(dst_name);
                    move_path_no_overwrite_exdev(&orig_abs, &dst)?;
                    completed_fs.push((orig_abs.clone(), dst.clone()));
                    let orig_s = orig_abs.to_string_lossy().into_owned();
                    let dst_s = dst.to_string_lossy().into_owned();
                    undo_ops.push(UndoOp::FsMove {
                        from_path: dst_s.clone(),
                        to_path: orig_s.clone(),
                    });
                    redo_ops.push(UndoOp::FsMove {
                        from_path: orig_s,
                        to_path: dst_s,
                    });
                }

                del_stmt.execute(params![aid])?;
                undo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(prev),
                });
                redo_ops.push(UndoOp::DeleteAsset {
                    asset_id: aid.clone(),
                });
                removed_ids.push(aid.clone());
            }

            if !removed_ids.is_empty() {
                Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &removed_ids)?;
            }
            let (seq, history) =
                commit_undo_log_entry(&tx, "trash.empty", label, &undo_ops, &redo_ops, now)?;
            let _ = Store::record_last_writer_in_tx(
                &tx,
                self.device_id.as_deref(),
                self.device_host.as_deref(),
                now,
            );
            Ok((seq, history))
        })();

        let (seq, history) = match tx_res {
            Ok(v) => v,
            Err(e) => {
                rollback_completed(&completed_fs);
                return Err(e);
            }
        };

        if let Err(e) = tx.commit() {
            rollback_completed(&completed_fs);
            return Err(StoreError::Sql(e));
        }
        self.note_local_write_committed(now);

        Ok((
            removed_ids.clone(),
            MutationReport {
                seq,
                op: "trash.empty".to_string(),
                label: label.to_string(),
                touched_asset_ids: removed_ids,
                touched_folder_ids: Vec::new(),
                history,
            },
        ))
    }

    /// Ensure relative folder chains exist under `parent_id` (reusing existing matching trimmed
    /// sibling names). Returns `(rel_path -> folder_id, newly_created_rows, summary_json_vec)`.
    /// When `record_undo == true`, commits a standalone Undo entry immediately; when `false`,
    /// the caller MUST include the returned `newly_created_rows` in a subsequent grouped undo entry.
    pub fn ensure_folder_paths(
        &mut self,
        parent_id: Option<&str>,
        rel_paths: &[Vec<String>],
        record_undo: bool,
        label: &str,
    ) -> StoreResult<(
        HashMap<Vec<String>, String>,
        Vec<FolderRow>,
        Vec<serde_json::Value>,
    )> {
        self.run_tx(|tx, now| {
            let root_pid = parent_id.map(str::trim).filter(|s| !s.is_empty());
            if let Some(pid) = root_pid {
                if load_folder_row(tx, pid)?.is_none() {
                    return Err(StoreError::NotFound(format!("parent folder not found: {pid}")));
                }
            }

            // Load existing folders for fast sibling lookup + ID uniqueness
            let existing_folders: Vec<FolderRow> = {
                let sql = format!(
                    "SELECT {FOLDER_SELECT_COLS} FROM folders ORDER BY sort_order ASC, name ASC, id ASC"
                );
                let mut stmt = tx.prepare_cached(&sql)?;
                let rows = stmt.query_map([], map_folder_row)?;
                rows.collect::<Result<Vec<_>, _>>()?
            };
            let mut used_ids: HashSet<String> =
                existing_folders.iter().map(|f| f.id.clone()).collect();
            let mut sibling_by_name: HashMap<(Option<String>, String), String> = HashMap::new();
            let mut max_sort_by_parent: HashMap<Option<String>, i64> = HashMap::new();
            for f in &existing_folders {
                sibling_by_name.insert((f.parent_id.clone(), f.name.trim().to_string()), f.id.clone());
                let e = max_sort_by_parent.entry(f.parent_id.clone()).or_insert(-1);
                if f.sort_order > *e {
                    *e = f.sort_order;
                }
            }

            let mut uniq: HashSet<Vec<String>> = HashSet::new();
            for rel in rel_paths {
                for depth in 1..=rel.len() {
                    let pref: Vec<String> = rel[..depth]
                        .iter()
                        .map(|s| s.trim().to_string())
                        .collect();
                    if pref.iter().all(|s| !s.is_empty()) {
                        uniq.insert(pref);
                    }
                }
            }
            let mut sorted: Vec<Vec<String>> = uniq.into_iter().collect();
            sorted.sort_by(|a, b| a.len().cmp(&b.len()).then_with(|| a.cmp(b)));

            let mut made: HashMap<Vec<String>, String> = HashMap::new();
            let mut created_rows: Vec<FolderRow> = Vec::new();
            let mut summary_vec: Vec<serde_json::Value> = Vec::new();
            let mut undo_ops: Vec<UndoOp> = Vec::new();
            let mut redo_ops: Vec<UndoOp> = Vec::new();

            for rel in sorted {
                let nm = rel.last().unwrap().clone();
                let pid_opt: Option<String> = if rel.len() == 1 {
                    root_pid.map(str::to_string)
                } else {
                    made.get(&rel[..rel.len() - 1]).cloned()
                };
                if let Some(eid) = sibling_by_name.get(&(pid_opt.clone(), nm.clone())).cloned() {
                    made.insert(rel, eid.clone());
                    summary_vec.push(json!({"id": eid, "name": nm, "reused": true}));
                } else {
                    let nid = gen_unique_folder_id(&used_ids);
                    used_ids.insert(nid.clone());
                    let next_ord = {
                        let e = max_sort_by_parent.entry(pid_opt.clone()).or_insert(-1);
                        *e += 1;
                        *e
                    };
                    let row = FolderRow {
                        id: nid.clone(),
                        parent_id: pid_opt.clone(),
                        name: nm.clone(),
                        description: String::new(),
                        icon: String::new(),
                        icon_color: String::new(),
                        source: "virtual".to_string(),
                        fs_rel_dir: None,
                        sort_order: next_ord,
                        order_by: "GLOBAL".to_string(),
                        sort_increase: true,
                        password_hash: String::new(),
                        password_tips: String::new(),
                        ai_indexing_allowed: true,
                        mcp_visible: true,
                        cloud_ai_allowed: false,
                        blueprint_json: None,
                        created_at_ms: now,
                        updated_at_ms: now,
                        extra_json: None,
                    };
                    write_folder_row(tx, &row)?;
                    sibling_by_name.insert((pid_opt, nm.clone()), nid.clone());
                    undo_ops.push(UndoOp::DeleteFolder {
                        folder_id: nid.clone(),
                    });
                    redo_ops.push(UndoOp::UpsertFolder {
                        folder: row.clone(),
                    });
                    created_rows.push(row);
                    made.insert(rel, nid.clone());
                    summary_vec.push(json!({"id": nid, "name": nm, "reused": false}));
                }
            }

            if record_undo && !created_rows.is_empty() {
                undo_ops.reverse();
                commit_undo_log_entry(tx, "folder.ensure_paths", label, &undo_ops, &redo_ops, now)?;
            }
            Ok((made, created_rows, summary_vec))
        })
    }

    /// Upsert a batch of assets inside one SQLite transaction WITHOUT committing an `undo_log`
    /// entry yet — returns `(undo_ops, redo_ops, touched_ids)` so streaming chunked importers can
    /// persist each chunk immediately and emit a single unified Undo/Redo entry upon completion.
    pub fn upsert_assets_batch_without_undo(
        &mut self,
        items: &[AssetUpsert],
    ) -> StoreResult<(Vec<UndoOp>, Vec<UndoOp>, Vec<String>)> {
        let fts_enabled = self.fts_enabled;
        self.run_tx(|tx, now| {
            let mut undo_ops = Vec::with_capacity(items.len());
            let mut redo_ops = Vec::with_capacity(items.len());
            let mut touched = Vec::with_capacity(items.len());

            for item in items {
                if item.asset.id.trim().is_empty() {
                    return Err(StoreError::InvalidArgument("asset.id cannot be empty".into()));
                }
                if let Some(prev) = load_asset_aggregate(tx, &item.asset.id)? {
                    undo_ops.push(UndoOp::UpsertAsset {
                        snapshot: Box::new(prev),
                    });
                } else {
                    undo_ops.push(UndoOp::DeleteAsset {
                        asset_id: item.asset.id.clone(),
                    });
                }
                let next_agg = item.to_aggregate();
                write_asset_aggregate(tx, &next_agg, now)?;
                redo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(next_agg),
                });
                touched.push(item.asset.id.clone());
            }
            Self::sync_fts_for_asset_ids_in_tx(tx, fts_enabled, &touched)?;
            Ok((undo_ops, redo_ops, touched))
        })
    }

    /// Commit a pre-assembled Undo/Redo log entry (e.g., unifying folder creation + chunked imports).
    pub fn commit_custom_undo_entry(
        &mut self,
        op: &str,
        label: &str,
        undo_ops: &[UndoOp],
        redo_ops: &[UndoOp],
        touched_assets: Vec<String>,
        touched_folders: Vec<String>,
    ) -> StoreResult<MutationReport> {
        let (seq, history) = self.run_tx(|tx, now| {
            commit_undo_log_entry(tx, op, label, undo_ops, redo_ops, now)
        })?;
        Ok(MutationReport {
            seq,
            op: op.to_string(),
            label: label.to_string(),
            touched_asset_ids: touched_assets,
            touched_folder_ids: touched_folders,
            history,
        })
    }

    /// Create folders and upsert assets in ONE atomic transaction with ONE Undo/Redo log entry.
    pub fn create_folders_and_upsert_assets(
        &mut self,
        folders: &[FolderCreate],
        items: &[AssetUpsert],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let mut folder_undo = Vec::with_capacity(folders.len());
            let mut redo_ops = Vec::with_capacity(folders.len() + items.len());
            let mut touched_folders = Vec::with_capacity(folders.len());
            let mut touched_assets = Vec::with_capacity(items.len());

            for f in folders {
                let row = f.to_row(now);
                if let Some(prev) = load_folder_row(tx, &f.id)? {
                    folder_undo.push(UndoOp::UpsertFolder { folder: prev });
                } else {
                    folder_undo.push(UndoOp::DeleteFolder {
                        folder_id: f.id.clone(),
                    });
                }
                write_folder_row(tx, &row)?;
                redo_ops.push(UndoOp::UpsertFolder { folder: row });
                touched_folders.push(f.id.clone());
            }

            let mut asset_undo = Vec::with_capacity(items.len());
            for item in items {
                if let Some(prev) = load_asset_aggregate(tx, &item.asset.id)? {
                    asset_undo.push(UndoOp::UpsertAsset {
                        snapshot: Box::new(prev),
                    });
                } else {
                    asset_undo.push(UndoOp::DeleteAsset {
                        asset_id: item.asset.id.clone(),
                    });
                }
                let next_agg = item.to_aggregate();
                write_asset_aggregate(tx, &next_agg, now)?;
                redo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(next_agg),
                });
                touched_assets.push(item.asset.id.clone());
            }

            // Undo assets first (so asset_folders clean), then folders in reverse order (children before parents)
            asset_undo.reverse();
            folder_undo.reverse();
            let mut undo_ops = asset_undo;
            undo_ops.extend(folder_undo);

            Ok(
                UndoTxOutcome::new((), "import.tree", undo_ops, redo_ops, touched_assets, touched_folders)
                    .with_fts()
                    .with_xmp()
                    .with_maybe_ensure_fts(),
            )
        })
    }

    /// Convenience wrapper over `set_folder_privacy` taking individual privacy booleans.
    pub fn set_folder_privacy_flags(
        &mut self,
        folder_id: &str,
        ai_indexing_allowed: bool,
        mcp_visible: bool,
        cloud_ai_allowed: bool,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.set_folder_privacy(
            folder_id,
            FolderPrivacyUpdate {
                ai_indexing_allowed,
                mcp_visible,
                cloud_ai_allowed,
            },
            label,
        )
    }

    /// Relink a missing (or moved) asset to a new relative or absolute path inside the library root.
    /// Validates path boundary, verifies the target exists, refreshes `(fs_dev, fs_ino, size_bytes,
    /// file_mtime_ns, content_prefix_sha1)`, clears `is_missing = 0`, syncs `source = 'fs'` folder
    /// membership in In-Place mode, and records reversible Undo/Redo operations.
    pub fn relink_missing_asset(
        &mut self,
        asset_id: &str,
        new_rel_or_abs_path: &str,
        label: &str,
    ) -> StoreResult<MutationReport> {
        let trimmed = new_rel_or_abs_path.trim();
        if trimmed.is_empty() {
            return Err(StoreError::InvalidArgument(
                "relink target path cannot be empty".into(),
            ));
        }

        let store_mode = self.mode;
        let root_dir = self.root_dir.clone();
        self.run_undo_report(label, |tx, now| {
            let Some(prev) = load_asset_aggregate(tx, asset_id)? else {
                return Err(StoreError::NotFound(format!("asset not found: {asset_id}")));
            };

            let base_dir =
                resolve_asset_base_dir_in_tx(tx, store_mode, &root_dir, &prev.asset.root_id)?;
            let base_canon = normalize_path_best_effort(&base_dir);
            let candidate = Path::new(trimmed);

            let (new_rel, target_abs) = if candidate.is_absolute() {
                let cand_canon = normalize_path_best_effort(candidate);
                let stripped = cand_canon.strip_prefix(&base_canon).map_err(|_| {
                    StoreError::InvalidArgument(format!(
                        "relink target {} is outside library root {}",
                        cand_canon.display(),
                        base_canon.display()
                    ))
                })?;
                let rel = sanitize_relative_asset_path(&stripped.to_string_lossy())?;
                (rel, cand_canon)
            } else {
                let rel = sanitize_relative_asset_path(trimmed)?;
                let abs = normalize_path_best_effort(&base_canon.join(&rel));
                if !abs.starts_with(&base_canon) {
                    return Err(StoreError::InvalidArgument(format!(
                        "relink target escapes library root: {trimmed}"
                    )));
                }
                (rel, abs)
            };

            let is_pkg = target_abs.is_dir() && is_asset_package_dir(&target_abs);
            if !target_abs.is_file() && !is_pkg {
                return Err(StoreError::NotFound(format!(
                    "relink target file does not exist: {}",
                    target_abs.display()
                )));
            }

            let md = fs::metadata(&target_abs)?;
            let size_bytes = md.len().min(i64::MAX as u64) as i64;
            let (fs_dev, fs_ino, file_mtime_ns) = stat_dev_ino_mtime_ns(&target_abs);
            let prefix_sha1 = if is_pkg {
                None
            } else {
                prefix_sha1_8kb(&target_abs).ok().map(|b| b.to_vec())
            };
            let new_ext = target_abs
                .extension()
                .and_then(|s| s.to_str())
                .map(trove_types::norm_ext)
                .filter(|s| !s.is_empty())
                .unwrap_or_else(|| prev.asset.ext.clone());

            tx.prepare_cached(
                "UPDATE assets SET
                    rel_path = ?1, ext = ?2, fs_dev = COALESCE(?3, fs_dev),
                    fs_ino = COALESCE(?4, fs_ino), size_bytes = ?5, file_mtime_ns = ?6,
                    content_prefix_sha1 = COALESCE(?7, content_prefix_sha1),
                    is_missing = 0, mtime_ms = ?8
                 WHERE id = ?9",
            )?
            .execute(params![
                new_rel,
                new_ext,
                fs_dev,
                fs_ino,
                size_bytes,
                file_mtime_ns,
                prefix_sha1,
                now,
                asset_id,
            ])?;

            let mut touched_folders = Vec::new();
            let (undo_folders, redo_folders) = if store_mode == StoreMode::InPlace {
                touched_folders = sync_single_asset_fs_folder(tx, asset_id, &new_rel, now)?;
                let mut stmt =
                    tx.prepare_cached("SELECT folder_id FROM asset_folders WHERE asset_id = ?1")?;
                let next_fids = stmt
                    .query_map(params![asset_id], |r| r.get::<_, String>(0))?
                    .collect::<Result<Vec<_>, _>>()?;
                (Some(prev.folder_ids.clone()), Some(next_fids))
            } else {
                (None, None)
            };

            let undo_ops = vec![UndoOp::UpdateAssetFields {
                asset_id: asset_id.to_string(),
                name: None,
                rel_path: Some(prev.asset.rel_path.clone()),
                star: None,
                triage: None,
                is_deleted: None,
                deleted_at_ms: None,
                is_missing: Some(prev.asset.is_missing),
                url: None,
                annotation: None,
                ai_privacy: None,
                mtime_ms: Some(prev.asset.mtime_ms),
                folder_ids: undo_folders,
                tags: None,
                shadow_tags: None,
            }];
            let redo_ops = vec![UndoOp::UpdateAssetFields {
                asset_id: asset_id.to_string(),
                name: None,
                rel_path: Some(new_rel),
                star: None,
                triage: None,
                is_deleted: None,
                deleted_at_ms: None,
                is_missing: Some(false),
                url: None,
                annotation: None,
                ai_privacy: None,
                mtime_ms: Some(now),
                folder_ids: redo_folders,
                tags: None,
                shadow_tags: None,
            }];

            Ok(UndoTxOutcome::new(
                (),
                "missing.relink",
                undo_ops,
                redo_ops,
                vec![asset_id.to_string()],
                touched_folders,
            ))
        })
    }

    /// Delete asset rows from the SQLite catalog WITHOUT touching backing files on disk.
    /// Intended for post-system-trash (`FileManager.trashItem`) catalog sync in In-Place mode.
    pub fn remove_assets_from_catalog(
        &mut self,
        asset_ids: &[String],
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, _now| {
            let mut undo_ops = Vec::with_capacity(asset_ids.len());
            let mut redo_ops = Vec::with_capacity(asset_ids.len());
            let mut removed = Vec::with_capacity(asset_ids.len());
            let mut del_stmt = tx.prepare_cached("DELETE FROM assets WHERE id = ?1")?;

            for aid in asset_ids {
                let Some(prev) = load_asset_aggregate(tx, aid)? else {
                    continue;
                };
                del_stmt.execute(params![aid])?;
                undo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(prev),
                });
                redo_ops.push(UndoOp::DeleteAsset {
                    asset_id: aid.clone(),
                });
                removed.push(aid.clone());
            }

            let record_undo = !removed.is_empty();
            Ok(UndoTxOutcome::new(
                (),
                "asset.remove_catalog",
                undo_ops,
                redo_ops,
                removed,
                Vec::new(),
            )
            .with_fts()
            .with_record_undo(record_undo))
        })
    }

    /// Execute a structured v7 workflow JSON mutation directly against SQLite.
    ///
    /// Supported `op` values:
    /// - `triage.set` (undoable): `{"assetIds"|"itemIds"|"ids": [...], "triage"|"flag"|"value": 0|1|2}`
    ///   or `{"triageMap": {"A1": 1, "A2": 2}}`
    /// - `stack.upsert` / `stack.create` (undoable): `{"id"?, "name"?, "leadItemId"|"leadAssetId"?, "memberIds": [...]}`
    /// - `stack.dissolve` / `stack.delete` (undoable): `{"stackId"|"id": "..."}`
    /// - `tag_synonym.set` / `tag_synonym.remove` (undoable)
    /// - `tag_parent.set` / `tag_parent.add` / `tag_parent.remove` (undoable)
    /// - `shadow_tags.add` / `shadow_tags.remove` / `shadow_tags.set` (undoable)
    /// - `exclusive_group.upsert` / `exclusive_group.delete` (undoable)
    /// - `folder_blueprint.set` (undoable)
    /// - `auto_triage_rule.upsert` / `auto_triage_rule.delete` (undoable)
    /// - `moodboard.upsert` / `moodboard.delete` (undoable)
    /// - `people.upsert` / `people.delete` / `people.set_assets` / `people.replace_all`
    /// - `ocr.merge` / `ocr.merge_empty` / `ocr.clear`
    /// - `doc.import_v7` (bulk import of a `V7LibraryMetadataDoc` JSON document)
    /// - `library.set_sync_safe_mode` / `library.set_xmp_mode` / `library.ensure_fts_index`
    /// Execute a structured v7/v0.9.5 workflow JSON mutation directly against SQLite,
    /// returning both `MutationReport` and optional op-specific extra result JSON
    /// (e.g. `{"upserted": Int}`, `{"written": Int}`, `{"created": Int, "skipped": Int}`).
    pub fn workflow_mutate_with_result_json(
        &mut self,
        op: &str,
        payload_json: &str,
    ) -> StoreResult<(MutationReport, Option<Value>)> {
        self.ensure_not_conflicted()?;
        let op_norm = op.trim().to_ascii_lowercase();
        let payload: Value = if payload_json.trim().is_empty() {
            json!({})
        } else {
            serde_json::from_str(payload_json)?
        };
        let obj = payload.as_object().ok_or_else(|| {
            StoreError::InvalidArgument("workflow payload must be a JSON object".into())
        })?;
        let custom_label = obj
            .get("label")
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty());

        let mut extra_result: Option<Value> = None;
        let res: StoreResult<MutationReport> = match op_norm.as_str() {
            // --- Triage (writes undo_log!) ---
            "triage.set" | "set_triage" => {
                let mut patches: Vec<AssetPatch> = Vec::new();
                if let Some(tmap) = obj
                    .get("triageMap")
                    .or_else(|| obj.get("triageFlags"))
                    .and_then(|v| v.as_object())
                {
                    for (aid, v) in tmap {
                        let tr = v.as_i64().unwrap_or(0).clamp(0, 2);
                        if asset_exists(&self.conn, aid)? {
                            patches.push(AssetPatch {
                                asset_id: aid.clone(),
                                triage: Some(tr),
                                ..Default::default()
                            });
                        }
                    }
                } else {
                    let triage_val = obj
                        .get("triage")
                        .or_else(|| obj.get("flag"))
                        .or_else(|| obj.get("value"))
                        .and_then(|v| {
                            v.as_i64().or_else(|| {
                                v.as_str().map(|s| match s.trim().to_ascii_lowercase().as_str() {
                                    "pick" | "1" => 1,
                                    "reject" | "2" => 2,
                                    _ => 0,
                                })
                            })
                        })
                        .ok_or_else(|| {
                            StoreError::InvalidArgument("triage.set requires integer triage/flag".into())
                        })?
                        .clamp(0, 2);
                    let ids = extract_id_list(obj, &["assetIds", "itemIds", "ids", "assetId", "itemId", "id"]);
                    for aid in ids {
                        let exists: bool = self
                            .conn
                            .query_row(
                                "SELECT 1 FROM assets WHERE id = ?1",
                                params![aid],
                                |_| Ok(true),
                            )
                            .optional()?
                            .unwrap_or(false);
                        if exists {
                            patches.push(AssetPatch {
                                asset_id: aid,
                                triage: Some(triage_val),
                                ..Default::default()
                            });
                        }
                    }
                }
                if patches.is_empty() {
                    return Ok((MutationReport {
                        seq: 0,
                        op: "triage.set".into(),
                        label: custom_label.unwrap_or("设置审片标记").into(),
                        touched_asset_ids: Vec::new(),
                        touched_folder_ids: Vec::new(),
                        history: self.history_state()?,
                    }, None));
                }
                let lbl = custom_label.unwrap_or("设置审片标记");
                let mut rep = self.update_assets_batch(&patches, lbl)?;
                rep.op = "triage.set".into();
                Ok(rep)
            }

            // --- Stacks (writes undo_log, cleans up depleted stacks cleanly!) ---
            "stack.upsert" | "stack.create" | "upsert_stack" => {
                let raw_members = extract_id_list(obj, &["memberIds", "assetIds", "itemIds", "ids"]);
                let mut unique_members: Vec<String> = Vec::with_capacity(raw_members.len());
                let mut seen = HashSet::new();
                for mid in raw_members {
                    if !mid.is_empty() && seen.insert(mid.clone()) {
                        unique_members.push(mid);
                    }
                }
                if unique_members.len() < 2 {
                    return Err(StoreError::InvalidArgument(
                        "stack.upsert requires at least 2 unique memberIds".into(),
                    ));
                }
                let now = now_ms();
                let stack_id = obj
                    .get("id")
                    .or_else(|| obj.get("stackId"))
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| {
                        use rand::Rng;
                        let n: u32 = rand::thread_rng().gen();
                        format!("stk_{n:08x}")
                    });
                let name = obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("叠放 ({})", unique_members.len()));
                let lead_req = obj
                    .get("leadItemId")
                    .or_else(|| obj.get("leadAssetId"))
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty());
                let lead_asset_id = lead_req
                    .filter(|l| unique_members.iter().any(|m| m == l))
                    .map(str::to_string)
                    .unwrap_or_else(|| unique_members[0].clone());
                let created_at_ms = obj
                    .get("createdAtMs")
                    .and_then(|v| v.as_i64())
                    .unwrap_or(now);

                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let member_set: HashSet<&str> = unique_members.iter().map(String::as_str).collect();
                let mut affected_sids: HashSet<String> = HashSet::new();
                affected_sids.insert(stack_id.clone());
                for mid in &unique_members {
                    if let Some(sid) = tx
                        .query_row(
                            "SELECT stack_id FROM stack_members WHERE asset_id = ?1",
                            params![mid],
                            |r| r.get::<_, String>(0),
                        )
                        .optional()?
                    {
                        affected_sids.insert(sid);
                    }
                }

                let mut undo_ops: Vec<UndoOp> = Vec::new();
                let mut redo_ops: Vec<UndoOp> = Vec::new();
                let mut touched_assets: HashSet<String> =
                    unique_members.iter().cloned().collect();

                let existed_self = load_stack_row(&tx, &stack_id)?.is_some();
                if !existed_self {
                    undo_ops.push(UndoOp::DeleteStack {
                        stack_id: stack_id.clone(),
                    });
                }

                let mut other_updates: Vec<(String, Option<StackRow>)> = Vec::new();
                for sid in affected_sids {
                    if let Some(prev_s) = load_stack_row(&tx, &sid)? {
                        for m in &prev_s.member_ids {
                            touched_assets.insert(m.clone());
                        }
                        if sid != stack_id {
                            let rem: Vec<String> = prev_s
                                .member_ids
                                .iter()
                                .filter(|m| !member_set.contains(m.as_str()))
                                .cloned()
                                .collect();
                            if rem.len() < 2 {
                                other_updates.push((sid.clone(), None));
                            } else {
                                let mut upd = prev_s.clone();
                                if !rem.contains(&upd.lead_asset_id) {
                                    upd.lead_asset_id = rem[0].clone();
                                }
                                upd.member_ids = rem;
                                other_updates.push((sid.clone(), Some(upd)));
                            }
                        }
                        undo_ops.push(UndoOp::UpsertStack { stack: prev_s });
                    }
                }

                // Apply cleanup to other stacks whose members were stolen
                for (other_sid, next_opt) in other_updates {
                    match next_opt {
                        None => {
                            tx.execute("DELETE FROM stacks WHERE id = ?1", params![other_sid])?;
                            redo_ops.push(UndoOp::DeleteStack {
                                stack_id: other_sid,
                            });
                        }
                        Some(upd_s) => {
                            write_stack_row(&tx, &upd_s)?;
                            redo_ops.push(UndoOp::UpsertStack { stack: upd_s });
                        }
                    }
                }

                let stack_row = StackRow {
                    id: stack_id,
                    name,
                    lead_asset_id,
                    created_at_ms,
                    member_ids: unique_members,
                };
                write_stack_row(&tx, &stack_row)?;
                redo_ops.push(UndoOp::UpsertStack { stack: stack_row });

                let lbl = custom_label.unwrap_or("创建/更新叠放");
                let (seq, history) =
                    commit_undo_log_entry(&tx, "stack.upsert", lbl, &undo_ops, &redo_ops, now)?;
                tx.commit()?;
                let mut tlist: Vec<String> = touched_assets.into_iter().collect();
                tlist.sort();
                Ok(MutationReport {
                    seq,
                    op: "stack.upsert".into(),
                    label: lbl.into(),
                    touched_asset_ids: tlist,
                    touched_folder_ids: Vec::new(),
                    history,
                })
            }
            "stack.dissolve" | "stack.delete" | "dissolve_stack" => {
                let sid = require_str(obj, &["stackId", "id"])?;
                let lbl = custom_label.unwrap_or("解散叠放");
                self.mutate_workflow(&WorkflowMutation::DissolveStack { stack_id: sid }, lbl)
            }

            // --- Tag Synonyms ---
            "tag_synonym.set" | "set_tag_synonym" => {
                let alias = require_str(obj, &["alias", "aliasLower"])?;
                let canonical = require_str(obj, &["canonical", "target"])?;
                let lbl = custom_label.unwrap_or("设置标签同义词");
                self.mutate_workflow(
                    &WorkflowMutation::SetTagSynonym { alias, canonical },
                    lbl,
                )
            }
            "tag_synonym.remove" | "tag_synonym.delete" | "remove_tag_synonym" => {
                let alias = require_str(obj, &["alias", "aliasLower"])?;
                let lbl = custom_label.unwrap_or("移除标签同义词");
                self.mutate_workflow(&WorkflowMutation::RemoveTagSynonym { alias }, lbl)
            }

            // --- Tag Parents ---
            "tag_parent.set" | "set_tag_parents" => {
                let child = require_str(obj, &["child", "childLower"])?;
                let parents = extract_id_list(obj, &["parents", "parentCanonicals"]);
                let lbl = custom_label.unwrap_or("设置父标签");
                self.mutate_workflow(&WorkflowMutation::SetTagParents { child, parents }, lbl)
            }
            "tag_parent.add" | "add_tag_parent" => {
                let child = require_str(obj, &["child", "childLower"])?;
                let parent = require_str(obj, &["parent", "parentCanonical"])?;
                let child_low = child.trim().to_lowercase();
                let mut cur: Vec<String> = {
                    let mut stmt = self.conn.prepare_cached(
                        "SELECT parent_canonical FROM tag_parents WHERE child_lower = ?1 ORDER BY parent_canonical",
                    )?;
                    let rows = stmt.query_map(params![child_low], |r| r.get::<_, String>(0))?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                if !cur.iter().any(|p| p.eq_ignore_ascii_case(parent.trim())) {
                    cur.push(parent.trim().to_string());
                }
                let lbl = custom_label.unwrap_or("添加父标签");
                self.mutate_workflow(
                    &WorkflowMutation::SetTagParents {
                        child,
                        parents: cur,
                    },
                    lbl,
                )
            }
            "tag_parent.remove" | "remove_tag_parent" => {
                let child = require_str(obj, &["child", "childLower"])?;
                let parent = require_str(obj, &["parent", "parentCanonical"])?;
                let child_low = child.trim().to_lowercase();
                let cur: Vec<String> = {
                    let mut stmt = self.conn.prepare_cached(
                        "SELECT parent_canonical FROM tag_parents WHERE child_lower = ?1 ORDER BY parent_canonical",
                    )?;
                    let rows = stmt.query_map(params![child_low], |r| r.get::<_, String>(0))?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                let next: Vec<String> = cur
                    .into_iter()
                    .filter(|p| !p.eq_ignore_ascii_case(parent.trim()))
                    .collect();
                let lbl = custom_label.unwrap_or("移除父标签");
                self.mutate_workflow(
                    &WorkflowMutation::SetTagParents {
                        child,
                        parents: next,
                    },
                    lbl,
                )
            }

            // --- Shadow Tags ---
            "shadow_tags.add" | "add_shadow_tags" => {
                let asset_ids =
                    extract_id_list(obj, &["assetIds", "itemIds", "ids", "assetId", "itemId", "id"]);
                let tags = extract_id_list(obj, &["tags", "tag"]);
                let lbl = custom_label.unwrap_or("添加影子标签");
                self.mutate_tags(
                    &TagMutation::AddToAssets {
                        asset_ids,
                        tags,
                        is_shadow: true,
                    },
                    lbl,
                )
            }
            "shadow_tags.remove" | "remove_shadow_tags" => {
                let asset_ids =
                    extract_id_list(obj, &["assetIds", "itemIds", "ids", "assetId", "itemId", "id"]);
                let tags = extract_id_list(obj, &["tags", "tag"]);
                let lbl = custom_label.unwrap_or("移除影子标签");
                self.mutate_tags(
                    &TagMutation::RemoveFromAssets {
                        asset_ids,
                        tags,
                        is_shadow: true,
                    },
                    lbl,
                )
            }
            "shadow_tags.set" | "set_shadow_tags" => {
                let asset_id = require_str(obj, &["assetId", "itemId", "id"])?;
                let tags = extract_id_list(obj, &["tags"]);
                let lbl = custom_label.unwrap_or("设置影子标签");
                self.update_assets_batch(
                    &[AssetPatch {
                        asset_id,
                        shadow_tags: Some(tags),
                        ..Default::default()
                    }],
                    lbl,
                )
            }

            // --- Exclusive Folder Groups ---
            "exclusive_group.upsert" | "upsert_exclusive_folder_group" => {
                let id = require_str(obj, &["id", "groupId"])?;
                let name = obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let folder_ids_json = if let Some(s) = obj.get("folderIdsJson").and_then(|v| v.as_str()) {
                    s.to_string()
                } else {
                    let fids = extract_id_list(obj, &["folderIds"]);
                    serde_json::to_string(&fids)?
                };
                let lbl = custom_label.unwrap_or("更新互斥文件夹组");
                self.mutate_workflow(
                    &WorkflowMutation::UpsertExclusiveFolderGroup(ExclusiveFolderGroupRow {
                        id,
                        name,
                        folder_ids_json,
                    }),
                    lbl,
                )
            }
            "exclusive_group.delete" | "delete_exclusive_folder_group" => {
                let group_id = require_str(obj, &["groupId", "id"])?;
                let lbl = custom_label.unwrap_or("删除互斥文件夹组");
                self.mutate_workflow(
                    &WorkflowMutation::DeleteExclusiveFolderGroup { group_id },
                    lbl,
                )
            }

            // --- Folder Blueprints ---
            "folder_blueprint.set" | "set_folder_blueprint" => {
                let folder_id = require_str(obj, &["folderId", "id"])?;
                let blueprint_json = if let Some(v) = obj.get("blueprintJson") {
                    if v.is_null() {
                        None
                    } else {
                        v.as_str()
                            .filter(|s| !s.trim().is_empty())
                            .map(str::to_string)
                    }
                } else if let Some(v) = obj.get("blueprint") {
                    if v.is_null() {
                        None
                    } else {
                        Some(serde_json::to_string(v)?)
                    }
                } else {
                    None
                };
                let lbl = custom_label.unwrap_or("设置文件夹蓝图");
                self.mutate_workflow(
                    &WorkflowMutation::SetFolderBlueprint {
                        folder_id,
                        blueprint_json,
                    },
                    lbl,
                )
            }

            // --- Auto-Triage Rules ---
            "auto_triage_rule.upsert" | "upsert_auto_triage_rule" => {
                let rule_obj = obj.get("rule").and_then(|v| v.as_object()).unwrap_or(obj);
                let id = require_str(rule_obj, &["id", "ruleId"])?;
                let name = rule_obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let enabled = rule_obj
                    .get("enabled")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let sort_order = rule_obj
                    .get("sortOrder")
                    .or_else(|| obj.get("sortOrder"))
                    .and_then(|v| v.as_i64())
                    .unwrap_or(0);
                let rule_json = if let Some(s) = obj.get("ruleJson").and_then(|v| v.as_str()) {
                    s.to_string()
                } else {
                    serde_json::to_string(rule_obj)?
                };
                let lbl = custom_label.unwrap_or("更新自动审片规则");
                self.mutate_workflow(
                    &WorkflowMutation::UpsertAutoTriageRule(AutoTriageRuleRow {
                        id,
                        name,
                        enabled,
                        rule_json,
                        sort_order,
                    }),
                    lbl,
                )
            }
            "auto_triage_rule.delete" | "delete_auto_triage_rule" => {
                let rule_id = require_str(obj, &["ruleId", "id"])?;
                let lbl = custom_label.unwrap_or("删除自动审片规则");
                self.mutate_workflow(&WorkflowMutation::DeleteAutoTriageRule { rule_id }, lbl)
            }

            // --- Moodboards ---
            "moodboard.upsert" | "upsert_moodboard" => {
                let b_obj = obj.get("board").and_then(|v| v.as_object()).unwrap_or(obj);
                let id = require_str(b_obj, &["id", "boardId"])?;
                let name = b_obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("情绪板")
                    .to_string();
                let canvas_state_json = if let Some(s) = b_obj
                    .get("canvasStateJson")
                    .and_then(|v| v.as_str())
                {
                    Some(s.to_string())
                } else if let Some(v) = b_obj.get("canvasState") {
                    if v.is_null() {
                        None
                    } else {
                        Some(serde_json::to_string(v)?)
                    }
                } else {
                    None
                };
                let updated_at_ms = b_obj
                    .get("updatedAtMs")
                    .and_then(|v| v.as_i64())
                    .or_else(|| {
                        b_obj
                            .get("updatedAt")
                            .and_then(|v| v.as_f64())
                            .map(|sec| (sec * 1000.0).round() as i64)
                    })
                    .unwrap_or_else(now_ms);
                let raw_nodes = b_obj
                    .get("items")
                    .or_else(|| b_obj.get("nodes"))
                    .and_then(|v| v.as_array())
                    .cloned()
                    .unwrap_or_default();
                let mut nodes = Vec::with_capacity(raw_nodes.len());
                for (idx, nv) in raw_nodes.into_iter().enumerate() {
                    let Some(no) = nv.as_object() else { continue };
                    let nid = no
                        .get("id")
                        .and_then(|v| v.as_str())
                        .filter(|s| !s.is_empty())
                        .map(str::to_string)
                        .unwrap_or_else(|| format!("n_{idx}"));
                    let aid = no
                        .get("itemId")
                        .or_else(|| no.get("assetId"))
                        .and_then(|v| v.as_str())
                        .unwrap_or("")
                        .to_string();
                    nodes.push(MoodboardNodeRow {
                        id: nid,
                        board_id: id.clone(),
                        asset_id: aid,
                        x: no.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0),
                        y: no.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0),
                        w: no.get("w").and_then(|v| v.as_f64()).unwrap_or(200.0),
                        h: no.get("h").and_then(|v| v.as_f64()).unwrap_or(200.0),
                        z_index: no
                            .get("zIndex")
                            .and_then(|v| v.as_i64())
                            .unwrap_or(idx as i64),
                        note: no
                            .get("note")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string(),
                        rotation: no.get("rotation").and_then(|v| v.as_f64()).unwrap_or(0.0),
                        locked: no.get("locked").and_then(|v| v.as_bool()).unwrap_or(false),
                        kind: no
                            .get("kind")
                            .and_then(|v| v.as_str())
                            .filter(|s| !s.is_empty())
                            .unwrap_or("asset")
                            .to_string(),
                        meta_json: no
                            .get("metaJson")
                            .and_then(|v| v.as_str())
                            .map(str::to_string)
                            .or_else(|| {
                                no.get("meta")
                                    .filter(|v| !v.is_null())
                                    .and_then(|v| serde_json::to_string(v).ok())
                            }),
                    });
                }
                let lbl = custom_label.unwrap_or("更新情绪板");
                self.mutate_workflow(
                    &WorkflowMutation::UpsertMoodboard(MoodboardRow {
                        id,
                        name,
                        canvas_state_json,
                        updated_at_ms,
                        nodes,
                    }),
                    lbl,
                )
            }
            "moodboard.delete" | "delete_moodboard" => {
                let board_id = require_str(obj, &["boardId", "id"])?;
                let lbl = custom_label.unwrap_or("删除情绪板");
                self.mutate_workflow(&WorkflowMutation::DeleteMoodboard { board_id }, lbl)
            }

            // --- People (non-undo background/cluster sync) ---
            "people.upsert" | "person.upsert" => {
                let id = require_str(obj, &["id", "personId"])?;
                let name = obj
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let seq_num = obj.get("seq").and_then(|v| v.as_i64()).unwrap_or(0);
                let favorite = obj.get("favorite").and_then(|v| v.as_bool()).unwrap_or(false);
                let hidden = obj.get("hidden").and_then(|v| v.as_bool()).unwrap_or(false);
                self.conn.execute(
                    "INSERT INTO people (id, name, seq, favorite, hidden)
                     VALUES (?1, ?2, ?3, ?4, ?5)
                     ON CONFLICT(id) DO UPDATE SET
                        name = excluded.name,
                        seq = excluded.seq,
                        favorite = excluded.favorite,
                        hidden = excluded.hidden",
                    params![
                        id,
                        name,
                        seq_num,
                        if favorite { 1i64 } else { 0i64 },
                        if hidden { 1i64 } else { 0i64 },
                    ],
                )?;
                Ok(MutationReport {
                    seq: 0,
                    op: "people.upsert".into(),
                    label: custom_label.unwrap_or("更新人物").into(),
                    touched_asset_ids: Vec::new(),
                    touched_folder_ids: Vec::new(),
                    history: self.history_state()?,
                })
            }
            "people.delete" | "person.delete" => {
                let pid = require_str(obj, &["personId", "id"])?;
                let touched: Vec<String> = {
                    let mut stmt = self
                        .conn
                        .prepare_cached("SELECT asset_id FROM asset_people WHERE person_id = ?1")?;
                    let rows = stmt.query_map(params![pid], |r| r.get::<_, String>(0))?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                self.conn
                    .execute("DELETE FROM people WHERE id = ?1", params![pid])?;
                Ok(MutationReport {
                    seq: 0,
                    op: "people.delete".into(),
                    label: custom_label.unwrap_or("删除人物").into(),
                    touched_asset_ids: touched,
                    touched_folder_ids: Vec::new(),
                    history: self.history_state()?,
                })
            }
            "people.set_assets" => {
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let mut touched: HashSet<String> = HashSet::new();
                if let Some(pid) = obj
                    .get("personId")
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                {
                    let asset_ids = extract_id_list(obj, &["assetIds", "itemIds"]);
                    {
                        let mut stmt = tx.prepare_cached(
                            "SELECT asset_id FROM asset_people WHERE person_id = ?1",
                        )?;
                        let mut rows = stmt.query(params![pid])?;
                        while let Some(r) = rows.next()? {
                            touched.insert(r.get::<_, String>(0)?);
                        }
                    }
                    tx.execute("DELETE FROM asset_people WHERE person_id = ?1", params![pid])?;
                    let mut ins = tx.prepare_cached(
                        "INSERT OR IGNORE INTO asset_people (asset_id, person_id)
                         SELECT id, ?2 FROM assets WHERE id = ?1",
                    )?;
                    for aid in asset_ids {
                        ins.execute(params![aid, pid])?;
                        touched.insert(aid);
                    }
                } else if let Some(aid) = obj
                    .get("assetId")
                    .or_else(|| obj.get("itemId"))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                {
                    let pids = extract_id_list(obj, &["personIds"]);
                    tx.execute("DELETE FROM asset_people WHERE asset_id = ?1", params![aid])?;
                    let mut ins = tx.prepare_cached(
                        "INSERT OR IGNORE INTO asset_people (asset_id, person_id)
                         SELECT ?1, id FROM people WHERE id = ?2",
                    )?;
                    for pid in pids {
                        ins.execute(params![aid, pid])?;
                    }
                    touched.insert(aid.to_string());
                }
                let history = query_history_state(&tx)?;
                tx.commit()?;
                let mut tlist: Vec<String> = touched.into_iter().collect();
                tlist.sort();
                Ok(MutationReport {
                    seq: 0,
                    op: "people.set_assets".into(),
                    label: custom_label.unwrap_or("更新人物关联").into(),
                    touched_asset_ids: tlist,
                    touched_folder_ids: Vec::new(),
                    history,
                })
            }
            "people.replace_all" => {
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let mut touched: HashSet<String> = HashSet::new();
                {
                    let mut stmt = tx.prepare_cached("SELECT DISTINCT asset_id FROM asset_people")?;
                    let mut rows = stmt.query([])?;
                    while let Some(r) = rows.next()? {
                        touched.insert(r.get::<_, String>(0)?);
                    }
                }
                tx.execute("DELETE FROM asset_people", [])?;
                tx.execute("DELETE FROM people", [])?;
                if let Some(arr) = obj.get("people").and_then(|v| v.as_array()) {
                    let mut ins = tx.prepare_cached(
                        "INSERT INTO people (id, name, seq, favorite, hidden) VALUES (?1, ?2, ?3, ?4, ?5)",
                    )?;
                    for (idx, pv) in arr.iter().enumerate() {
                        let Some(po) = pv.as_object() else { continue };
                        let Some(id) = po.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) else {
                            continue;
                        };
                        let name = po.get("name").and_then(|v| v.as_str()).unwrap_or("");
                        let seq_n = po.get("seq").and_then(|v| v.as_i64()).unwrap_or(idx as i64);
                        let fav = po.get("favorite").and_then(|v| v.as_bool()).unwrap_or(false);
                        let hid = po.get("hidden").and_then(|v| v.as_bool()).unwrap_or(false);
                        ins.execute(params![
                            id,
                            name,
                            seq_n,
                            if fav { 1i64 } else { 0i64 },
                            if hid { 1i64 } else { 0i64 },
                        ])?;
                    }
                }
                if let Some(ap) = obj.get("assetPeople").and_then(|v| v.as_object()) {
                    let mut ins = tx.prepare_cached(
                        "INSERT OR IGNORE INTO asset_people (asset_id, person_id)
                         SELECT a.id, p.id FROM assets a, people p WHERE a.id = ?1 AND p.id = ?2",
                    )?;
                    for (aid, v) in ap {
                        if let Some(arr) = v.as_array() {
                            for pv in arr {
                                if let Some(pid) = pv.as_str() {
                                    ins.execute(params![aid, pid])?;
                                    touched.insert(aid.clone());
                                }
                            }
                        }
                    }
                }
                let history = query_history_state(&tx)?;
                tx.commit()?;
                let mut tlist: Vec<String> = touched.into_iter().collect();
                tlist.sort();
                Ok(MutationReport {
                    seq: 0,
                    op: "people.replace_all".into(),
                    label: custom_label.unwrap_or("同步人物聚类").into(),
                    touched_asset_ids: tlist,
                    touched_folder_ids: Vec::new(),
                    history,
                })
            }

            // --- OCR (background cache persistence; does not pollute user Undo stack) ---
            "ocr.merge" | "ocr.upsert" => {
                let now = now_ms();
                let lang = obj.get("lang").and_then(|v| v.as_str()).map(str::to_string);
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let mut touched = Vec::new();
                if let Some(entries) = obj.get("entries").and_then(|v| v.as_object()) {
                    for (aid, tv) in entries {
                        let txt = tv.as_str().unwrap_or("").trim().to_string();
                        if !asset_exists(&tx, aid)? {
                            continue;
                        }
                        if txt.is_empty() {
                            tx.prepare_cached("DELETE FROM asset_ocr WHERE asset_id = ?1")?
                                .execute(params![aid])?;
                        } else {
                            write_asset_ocr(
                                &tx,
                                &AssetOcrRow {
                                    asset_id: aid.clone(),
                                    text: txt,
                                    empty_stamp: None,
                                    lang: lang.clone(),
                                    updated_at_ms: now,
                                },
                            )?;
                        }
                        touched.push(aid.clone());
                    }
                } else if let Some(aid) = obj
                    .get("assetId")
                    .or_else(|| obj.get("itemId"))
                    .and_then(|v| v.as_str())
                    .filter(|s| !s.is_empty())
                {
                    let txt = obj.get("text").and_then(|v| v.as_str()).unwrap_or("").to_string();
                    let empty_stamp = obj
                        .get("emptyStamp")
                        .and_then(|v| v.as_str())
                        .map(str::to_string);
                    if asset_exists(&tx, aid)? {
                        write_asset_ocr(
                            &tx,
                            &AssetOcrRow {
                                asset_id: aid.to_string(),
                                text: txt,
                                empty_stamp,
                                lang,
                                updated_at_ms: now,
                            },
                        )?;
                        touched.push(aid.to_string());
                    }
                }
                if self.fts_enabled && !touched.is_empty() {
                    Self::sync_fts_for_asset_ids_in_tx(&tx, true, &touched)?;
                }
                let history = query_history_state(&tx)?;
                tx.commit()?;
                Ok(MutationReport {
                    seq: 0,
                    op: "ocr.merge".into(),
                    label: custom_label.unwrap_or("保存 OCR 文本").into(),
                    touched_asset_ids: touched,
                    touched_folder_ids: Vec::new(),
                    history,
                })
            }
            "ocr.merge_empty" => {
                let now = now_ms();
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let mut touched = Vec::new();
                if let Some(entries) = obj.get("entries").and_then(|v| v.as_object()) {
                    for (aid, sv) in entries {
                        let stamp = sv.as_str().unwrap_or("").trim();
                        if stamp.is_empty() || !asset_exists(&tx, aid)? {
                            continue;
                        }
                        // Only record negative cache if no non-empty OCR text already exists
                        let has_text: bool = tx
                            .prepare_cached(
                                "SELECT 1 FROM asset_ocr WHERE asset_id = ?1 AND text != ''",
                            )?
                            .query_row(params![aid], |_| Ok(true))
                            .optional()?
                            .unwrap_or(false);
                        if !has_text {
                            write_asset_ocr(
                                &tx,
                                &AssetOcrRow {
                                    asset_id: aid.clone(),
                                    text: String::new(),
                                    empty_stamp: Some(stamp.to_string()),
                                    lang: None,
                                    updated_at_ms: now,
                                },
                            )?;
                            touched.push(aid.clone());
                        }
                    }
                }
                let history = query_history_state(&tx)?;
                tx.commit()?;
                Ok(MutationReport {
                    seq: 0,
                    op: "ocr.merge_empty".into(),
                    label: custom_label.unwrap_or("保存 OCR 空扫描缓存").into(),
                    touched_asset_ids: touched,
                    touched_folder_ids: Vec::new(),
                    history,
                })
            }
            "ocr.clear" => {
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let touched: Vec<String> = {
                    let mut stmt = tx.prepare_cached("SELECT asset_id FROM asset_ocr")?;
                    let rows = stmt.query_map([], |r| r.get::<_, String>(0))?;
                    rows.collect::<Result<Vec<_>, _>>()?
                };
                tx.execute("DELETE FROM asset_ocr", [])?;
                if self.fts_enabled && !touched.is_empty() {
                    Self::sync_fts_for_asset_ids_in_tx(&tx, true, &touched)?;
                }
                let history = query_history_state(&tx)?;
                tx.commit()?;
                Ok(MutationReport {
                    seq: 0,
                    op: "ocr.clear".into(),
                    label: custom_label.unwrap_or("清空 OCR 缓存").into(),
                    touched_asset_ids: touched,
                    touched_folder_ids: Vec::new(),
                    history,
                })
            }

            // --- Bulk V7 doc import ---
            "doc.import_v7" => {
                let now = now_ms();
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                let mut touched_assets: HashSet<String> = HashSet::new();
                let mut touched_folders: HashSet<String> = HashSet::new();
                let mut tag_cache: HashMap<String, i64> = HashMap::new();

                if let Some(tflags) = obj.get("triageFlags").and_then(|v| v.as_object()) {
                    let mut upd = tx.prepare_cached("UPDATE assets SET triage = ?1 WHERE id = ?2")?;
                    for (aid, tv) in tflags {
                        let tr = tv.as_i64().unwrap_or(0).clamp(0, 2);
                        if upd.execute(params![tr, aid])? > 0 {
                            touched_assets.insert(aid.clone());
                        }
                    }
                }
                if let Some(stacks) = obj.get("stacks").and_then(|v| v.as_array()) {
                    for sv in stacks {
                        let Some(so) = sv.as_object() else { continue };
                        let Some(sid) = so.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) else {
                            continue;
                        };
                        let members = extract_id_list(so, &["memberIds"]);
                        let alive_members: Vec<String> = members
                            .into_iter()
                            .filter(|mid| {
                                tx.query_row("SELECT 1 FROM assets WHERE id = ?1", params![mid], |_| Ok(true))
                                    .optional()
                                    .ok()
                                    .flatten()
                                    .unwrap_or(false)
                            })
                            .collect();
                        if alive_members.len() < 2 {
                            continue;
                        }
                        let lead = so
                            .get("leadItemId")
                            .or_else(|| so.get("leadAssetId"))
                            .and_then(|v| v.as_str())
                            .filter(|l| alive_members.iter().any(|m| m == l))
                            .map(str::to_string)
                            .unwrap_or_else(|| alive_members[0].clone());
                        let name = so.get("name").and_then(|v| v.as_str()).unwrap_or("叠放").to_string();
                        for m in &alive_members {
                            touched_assets.insert(m.clone());
                        }
                        write_stack_row(
                            &tx,
                            &StackRow {
                                id: sid.to_string(),
                                name,
                                lead_asset_id: lead,
                                created_at_ms: now,
                                member_ids: alive_members,
                            },
                        )?;
                    }
                }
                if let Some(syns) = obj.get("tagSynonyms").and_then(|v| v.as_object()) {
                    let mut ins = tx.prepare_cached(
                        "INSERT INTO tag_synonyms (alias_lower, canonical) VALUES (?1, ?2)
                         ON CONFLICT(alias_lower) DO UPDATE SET canonical = excluded.canonical",
                    )?;
                    for (a, c) in syns {
                        let al = a.trim().to_lowercase();
                        let cn = c.as_str().unwrap_or("").trim();
                        if !al.is_empty() && !cn.is_empty() {
                            ins.execute(params![al, cn])?;
                        }
                    }
                }
                if let Some(parents) = obj.get("tagParents").and_then(|v| v.as_object()) {
                    let mut ins = tx.prepare_cached(
                        "INSERT OR IGNORE INTO tag_parents (child_lower, parent_canonical) VALUES (?1, ?2)",
                    )?;
                    for (c, pv) in parents {
                        let cl = c.trim().to_lowercase();
                        if cl.is_empty() {
                            continue;
                        }
                        if let Some(arr) = pv.as_array() {
                            for p in arr {
                                if let Some(ps) = p.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                                    ins.execute(params![cl, ps])?;
                                }
                            }
                        }
                    }
                }
                if let Some(sh) = obj.get("shadowTags").and_then(|v| v.as_object()) {
                    for (aid, tv) in sh {
                        let exists: bool = tx
                            .query_row("SELECT 1 FROM assets WHERE id = ?1", params![aid], |_| Ok(true))
                            .optional()?
                            .unwrap_or(false);
                        if !exists {
                            continue;
                        }
                        if let Some(arr) = tv.as_array() {
                            let tags: Vec<String> = arr
                                .iter()
                                .filter_map(|x| x.as_str().map(str::to_string))
                                .collect();
                            replace_asset_tags_cached(&tx, aid, &tags, true, now, &mut tag_cache)?;
                            touched_assets.insert(aid.clone());
                        }
                    }
                }
                if let Some(grps) = obj.get("exclusiveFolderGroups").and_then(|v| v.as_array()) {
                    let mut ins = tx.prepare_cached(
                        "INSERT INTO exclusive_folder_groups (id, name, folder_ids_json)
                         VALUES (?1, ?2, ?3)
                         ON CONFLICT(id) DO UPDATE SET name = excluded.name, folder_ids_json = excluded.folder_ids_json",
                    )?;
                    for gv in grps {
                        let Some(go) = gv.as_object() else { continue };
                        let Some(gid) = go.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) else {
                            continue;
                        };
                        let name = go.get("name").and_then(|v| v.as_str()).unwrap_or("");
                        let fids = extract_id_list(go, &["folderIds"]);
                        ins.execute(params![gid, name, serde_json::to_string(&fids)?])?;
                    }
                }
                if let Some(bps) = obj.get("folderBlueprints").and_then(|v| v.as_object()) {
                    let mut upd = tx.prepare_cached(
                        "UPDATE folders SET blueprint_json = ?1, updated_at_ms = ?2 WHERE id = ?3",
                    )?;
                    for (fid, bpv) in bps {
                        if upd.execute(params![serde_json::to_string(bpv)?, now, fid])? > 0 {
                            touched_folders.insert(fid.clone());
                        }
                    }
                }
                if let Some(rules) = obj.get("autoTriageRules").and_then(|v| v.as_array()) {
                    let mut ins = tx.prepare_cached(
                        "INSERT INTO auto_triage_rules (id, name, enabled, rule_json, sort_order)
                         VALUES (?1, ?2, ?3, ?4, ?5)
                         ON CONFLICT(id) DO UPDATE SET
                            name = excluded.name, enabled = excluded.enabled,
                            rule_json = excluded.rule_json, sort_order = excluded.sort_order",
                    )?;
                    for (idx, rv) in rules.iter().enumerate() {
                        let Some(ro) = rv.as_object() else { continue };
                        let Some(rid) = ro.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) else {
                            continue;
                        };
                        let name = ro.get("name").and_then(|v| v.as_str()).unwrap_or("");
                        let enabled = ro.get("enabled").and_then(|v| v.as_bool()).unwrap_or(true);
                        let sort_ord = ro.get("sortOrder").and_then(|v| v.as_i64()).unwrap_or(idx as i64);
                        ins.execute(params![
                            rid,
                            name,
                            if enabled { 1i64 } else { 0i64 },
                            serde_json::to_string(rv)?,
                            sort_ord,
                        ])?;
                    }
                }
                if let Some(mbs) = obj.get("moodboards").and_then(|v| v.as_array()) {
                    for mv in mbs {
                        let Some(mo) = mv.as_object() else { continue };
                        let Some(bid) = mo.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()) else {
                            continue;
                        };
                        let name = mo.get("name").and_then(|v| v.as_str()).unwrap_or("情绪板").to_string();
                        let updated_ms = mo
                            .get("updatedAtMs")
                            .and_then(|v| v.as_i64())
                            .or_else(|| mo.get("updatedAt").and_then(|v| v.as_f64()).map(|s| (s * 1000.0).round() as i64))
                            .unwrap_or(now);
                        let mut nodes = Vec::new();
                        if let Some(arr) = mo.get("items").or_else(|| mo.get("nodes")).and_then(|v| v.as_array()) {
                            for (idx, nv) in arr.iter().enumerate() {
                                let Some(no) = nv.as_object() else { continue };
                                let nid = no.get("id").and_then(|v| v.as_str()).filter(|s| !s.is_empty()).map(str::to_string).unwrap_or_else(|| format!("n_{idx}"));
                                let aid = no.get("itemId").or_else(|| no.get("assetId")).and_then(|v| v.as_str()).unwrap_or("").to_string();
                                nodes.push(MoodboardNodeRow {
                                    id: nid,
                                    board_id: bid.to_string(),
                                    asset_id: aid,
                                    x: no.get("x").and_then(|v| v.as_f64()).unwrap_or(0.0),
                                    y: no.get("y").and_then(|v| v.as_f64()).unwrap_or(0.0),
                                    w: no.get("w").and_then(|v| v.as_f64()).unwrap_or(200.0),
                                    h: no.get("h").and_then(|v| v.as_f64()).unwrap_or(200.0),
                                    z_index: no.get("zIndex").and_then(|v| v.as_i64()).unwrap_or(idx as i64),
                                    note: no.get("note").and_then(|v| v.as_str()).unwrap_or("").to_string(),
                                    rotation: no.get("rotation").and_then(|v| v.as_f64()).unwrap_or(0.0),
                                    locked: no.get("locked").and_then(|v| v.as_bool()).unwrap_or(false),
                                    kind: no.get("kind").and_then(|v| v.as_str()).unwrap_or("asset").to_string(),
                                    meta_json: no.get("meta").filter(|v| !v.is_null()).and_then(|v| serde_json::to_string(v).ok()),
                                });
                            }
                        }
                        write_moodboard_row(
                            &tx,
                            &MoodboardRow {
                                id: bid.to_string(),
                                name,
                                canvas_state_json: None,
                                updated_at_ms: updated_ms,
                                nodes,
                            },
                        )?;
                    }
                }
                let mut t_assets: Vec<String> = touched_assets.into_iter().collect();
                t_assets.sort();
                if self.fts_enabled && !t_assets.is_empty() {
                    Self::sync_fts_for_asset_ids_in_tx(&tx, true, &t_assets)?;
                }
                let history = query_history_state(&tx)?;
                tx.commit()?;
                let mut t_folders: Vec<String> = touched_folders.into_iter().collect();
                t_folders.sort();
                Ok(MutationReport {
                    seq: 0,
                    op: "doc.import_v7".into(),
                    label: custom_label.unwrap_or("导入工作流数据").into(),
                    touched_asset_ids: t_assets,
                    touched_folder_ids: t_folders,
                    history,
                })
            }

            // --- M4 Library sync-safe / XMP / FTS5 settings ---
            "library.set_sync_safe_mode" | "set_sync_safe_mode" => {
                let enabled = obj
                    .get("enabled")
                    .or_else(|| obj.get("syncSafeMode"))
                    .or_else(|| obj.get("sync_safe_mode"))
                    .and_then(|v| v.as_bool())
                    .ok_or_else(|| {
                        StoreError::InvalidArgument(
                            "library.set_sync_safe_mode requires boolean `enabled`".into(),
                        )
                    })?;
                self.set_sync_safe_mode(enabled)?;
                self.no_undo_report(
                    "library.set_sync_safe_mode",
                    custom_label.unwrap_or(if enabled { "开启云同步安全模式" } else { "关闭云同步安全模式" }),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "library.set_xmp_mode" | "set_xmp_mode" => {
                let raw = require_str(obj, &["mode", "xmpMode", "xmp_mode"])?;
                let mode = crate::XmpMode::parse(&raw).ok_or_else(|| {
                    StoreError::InvalidArgument(format!("invalid xmp_mode: {raw}"))
                })?;
                self.set_xmp_mode(mode)?;
                self.no_undo_report(
                    "library.set_xmp_mode",
                    custom_label.unwrap_or("切换 XMP Sidecar 模式"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "library.ensure_fts_index" | "ensure_fts_index" => {
                let _ = self.ensure_fts_index()?;
                self.no_undo_report(
                    "library.ensure_fts_index",
                    custom_label.unwrap_or("构建全文检索索引"),
                    Vec::new(),
                    Vec::new(),
                )
            }

            // --- Schema v2 Workflow Extensions (shelf, video bookmarks, dup ignore, rotation, focal, quality, VLM, keyframes, waveforms, KV) ---
            "shelf.set" | "shelf.save" => {
                let key = obj.get("key").and_then(|v| v.as_str()).unwrap_or("default");
                let val = obj
                    .get("items")
                    .or_else(|| obj.get("value"))
                    .cloned()
                    .unwrap_or_else(|| json!([]));
                kv_set_json(&self.conn, "shelf", key, &serde_json::to_string(&val)?, now_ms())?;
                self.no_undo_report("shelf.set", custom_label.unwrap_or("保存暂存架"), Vec::new(), Vec::new())
            }
            "video_bookmarks.set" | "video_bookmarks.upsert" => {
                let aid = require_str(obj, &["assetId", "itemId", "id"])?;
                let bookmarks = obj
                    .get("bookmarks")
                    .or_else(|| obj.get("value"))
                    .cloned()
                    .unwrap_or_else(|| json!([]));
                kv_set_json(
                    &self.conn,
                    "video_bookmarks",
                    &aid,
                    &serde_json::to_string(&bookmarks)?,
                    now_ms(),
                )?;
                self.no_undo_report(
                    "video_bookmarks.set",
                    custom_label.unwrap_or("保存视频书签"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "watch_stats.record" | "watch_stats.update" => {
                let now = now_ms();
                let aid = require_str(obj, &["itemId", "assetId", "id"])?;
                let delta_sec = obj
                    .get("deltaSeconds")
                    .or_else(|| obj.get("delta_seconds"))
                    .and_then(|v| v.as_f64())
                    .unwrap_or(0.0);
                let viewed_at_ms = obj
                    .get("viewedAtMs")
                    .or_else(|| obj.get("viewed_at_ms"))
                    .and_then(|v| v.as_i64())
                    .filter(|&v| v > 0);
                let increment_play = obj
                    .get("incrementPlay")
                    .or_else(|| obj.get("increment_play"))
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);

                let mut stat = self.load_watch_stat_for_asset(&aid)?.unwrap_or_default();
                if increment_play {
                    stat.pc = stat.pc.saturating_add(1);
                }
                if delta_sec.is_finite() && delta_sec > 0.0 {
                    let add_ws = delta_sec.clamp(0.0, 86_400.0 * 365.0).round() as u32;
                    stat.ws = stat.ws.saturating_add(add_ws);
                }
                if let Some(ts) = viewed_at_ms {
                    stat.lv = stat.lv.max(ts);
                } else if (increment_play || (delta_sec.is_finite() && delta_sec > 0.0)) && stat.lv == 0 {
                    stat.lv = now;
                }

                if stat.pc > 0 || stat.ws > 0 || stat.lv > 0 {
                    kv_set_json(&self.conn, "watch_stats", &aid, &serde_json::to_string(&stat)?, now)?;
                    self.note_local_write_committed(now);
                }
                self.no_undo_report(
                    "watch_stats.record",
                    custom_label.unwrap_or("记录观看足迹"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "watch_stats.reset" | "watch_stats.delete" => {
                let now = now_ms();
                let aid = require_str(obj, &["itemId", "assetId", "id"])?;
                kv_delete_key(&self.conn, "watch_stats", &aid)?;
                self.note_local_write_committed(now);
                self.no_undo_report(
                    "watch_stats.reset",
                    custom_label.unwrap_or("重置观看足迹"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "vault_folders.set" => {
                let now = now_ms();
                let raw_arr = obj
                    .get("folderIds")
                    .or_else(|| obj.get("folder_ids"))
                    .or_else(|| obj.get("ids"))
                    .or_else(|| obj.get("value"))
                    .and_then(|v| v.as_array())
                    .ok_or_else(|| {
                        StoreError::InvalidArgument("vault_folders.set requires folderIds array".into())
                    })?;
                let mut fids: Vec<String> = raw_arr
                    .iter()
                    .filter_map(|v| v.as_str())
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty())
                    .collect();
                fids.sort();
                fids.dedup();
                kv_set_json(&self.conn, "vault_folders", "default", &serde_json::to_string(&fids)?, now)?;
                self.note_local_write_committed(now);
                self.no_undo_report(
                    "vault_folders.set",
                    custom_label.unwrap_or("更新隐私保险箱文件夹"),
                    Vec::new(),
                    fids,
                )
            }
            "dup_ignore.add" | "dup.ignore_pair" => {
                let now = now_ms();
                let a = require_str(obj, &["assetA", "a", "itemA"])?;
                let b = require_str(obj, &["assetB", "b", "itemB"])?;
                let (lo, hi) = if a <= b { (a, b) } else { (b, a) };
                self.conn.prepare_cached(
                    "INSERT OR REPLACE INTO dup_ignore_pairs (asset_a, asset_b, created_at_ms) VALUES (?1, ?2, ?3)",
                )?.execute(params![lo, hi, now])?;
                self.no_undo_report(
                    "dup_ignore.add",
                    custom_label.unwrap_or("标记为非重复"),
                    vec![lo, hi],
                    Vec::new(),
                )
            }
            "dup_ignore.remove" | "dup.unignore_pair" => {
                let a = require_str(obj, &["assetA", "a", "itemA"])?;
                let b = require_str(obj, &["assetB", "b", "itemB"])?;
                let (lo, hi) = if a <= b { (a, b) } else { (b, a) };
                self.conn
                    .prepare_cached("DELETE FROM dup_ignore_pairs WHERE asset_a = ?1 AND asset_b = ?2")?
                    .execute(params![lo, hi])?;
                self.no_undo_report(
                    "dup_ignore.remove",
                    custom_label.unwrap_or("取消非重复标记"),
                    vec![lo, hi],
                    Vec::new(),
                )
            }
            "asset.set_rotation" | "rotation.set" => {
                let now = now_ms();
                let aid = require_str(obj, &["assetId", "itemId", "id"])?;
                let raw_deg = obj
                    .get("rotationDeg")
                    .or_else(|| obj.get("rotation"))
                    .or_else(|| obj.get("degrees"))
                    .and_then(|v| v.as_i64())
                    .unwrap_or(0);
                let norm_deg = ((raw_deg % 360) + 360) % 360;
                let snapped = ((norm_deg + 45) / 90 * 90) % 360;
                self.conn
                    .prepare_cached("UPDATE assets SET rotation_deg = ?1, mtime_ms = ?2 WHERE id = ?3")?
                    .execute(params![snapped, now, aid])?;
                self.no_undo_report(
                    "asset.set_rotation",
                    custom_label.unwrap_or("保存旋转角度"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "asset.set_focal" | "focal.set" => {
                let aid = require_str(obj, &["assetId", "itemId", "id"])?;
                let fx = obj.get("focalX").or_else(|| obj.get("x")).and_then(|v| v.as_f64()).map(|v| v.clamp(0.0, 1.0));
                let fy = obj.get("focalY").or_else(|| obj.get("y")).and_then(|v| v.as_f64()).map(|v| v.clamp(0.0, 1.0));
                self.conn
                    .prepare_cached("UPDATE assets SET focal_x = ?1, focal_y = ?2 WHERE id = ?3")?
                    .execute(params![fx, fy, aid])?;
                self.no_undo_report(
                    "asset.set_focal",
                    custom_label.unwrap_or("更新视觉焦点"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "asset_quality.upsert" | "quality.upsert" => {
                let now = now_ms();
                let aid = require_str(obj, &["assetId", "asset_id", "itemId", "id"])?;
                let aesthetic = obj
                    .get("aestheticScore")
                    .or_else(|| obj.get("aesthetic_score"))
                    .and_then(|v| v.as_f64());
                let is_util = obj
                    .get("isUtility")
                    .or_else(|| obj.get("is_utility"))
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let blur = obj
                    .get("blurScore")
                    .or_else(|| obj.get("blur_score"))
                    .and_then(|v| v.as_f64());
                let eyes_closed = obj
                    .get("eyesClosed")
                    .or_else(|| obj.get("eyes_closed"))
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let sharp = obj
                    .get("sharpScore")
                    .or_else(|| obj.get("sharp_score"))
                    .and_then(|v| v.as_f64());
                self.conn.prepare_cached(
                    "INSERT INTO asset_quality (asset_id, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                     ON CONFLICT(asset_id) DO UPDATE SET
                        aesthetic_score = excluded.aesthetic_score,
                        is_utility = excluded.is_utility,
                        blur_score = excluded.blur_score,
                        eyes_closed = excluded.eyes_closed,
                        sharp_score = excluded.sharp_score,
                        updated_at_ms = excluded.updated_at_ms",
                )?.execute(params![aid, aesthetic, if is_util { 1i64 } else { 0 }, blur, if eyes_closed { 1i64 } else { 0 }, sharp, now])?;
                self.note_local_write_committed(now);
                self.no_undo_report(
                    "asset_quality.upsert",
                    custom_label.unwrap_or("写入美学质量评分"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "asset_quality.batch_upsert" | "quality.batch_upsert" => {
                let items = obj
                    .get("items")
                    .and_then(|v| v.as_array())
                    .ok_or_else(|| {
                        StoreError::InvalidArgument(
                            "asset_quality.batch_upsert requires `items` array".into(),
                        )
                    })?;
                let (upserted, report) =
                    self.batch_upsert_asset_quality_from_json(items, custom_label)?;
                extra_result = Some(json!({ "upserted": upserted }));
                Ok(report)
            }
            "asset_ai_enrichment.upsert" | "ai_enrichment.upsert" => {
                let single = Value::Object(obj.clone());
                let (_, mut report) =
                    self.batch_upsert_asset_ai_enrichment_from_json(&[single], custom_label)?;
                report.op = "asset_ai_enrichment.upsert".into();
                Ok(report)
            }
            "asset_ai_enrichment.batch_upsert" | "ai_enrichment.batch_upsert" => {
                let items = obj
                    .get("items")
                    .and_then(|v| v.as_array())
                    .ok_or_else(|| {
                        StoreError::InvalidArgument(
                            "asset_ai_enrichment.batch_upsert requires `items` array".into(),
                        )
                    })?;
                let (upserted, report) =
                    self.batch_upsert_asset_ai_enrichment_from_json(items, custom_label)?;
                extra_result = Some(json!({ "upserted": upserted }));
                Ok(report)
            }
            "video_keyframes.replace" => {
                let aid = require_str(obj, &["assetId", "itemId", "id"])?;
                let frames = obj
                    .get("keyframes")
                    .or_else(|| obj.get("frames"))
                    .and_then(|v| v.as_array())
                    .cloned()
                    .unwrap_or_default();
                let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
                tx.prepare_cached("DELETE FROM video_keyframes WHERE asset_id = ?1")?
                    .execute(params![aid])?;
                if !frames.is_empty() {
                    let mut ins = tx.prepare_cached(
                        "INSERT INTO video_keyframes (asset_id, frame_idx, ts_sec, thumb_rel_path, extra_json)
                         VALUES (?1, ?2, ?3, ?4, ?5)",
                    )?;
                    for (i, fv) in frames.iter().enumerate() {
                        let Some(fo) = fv.as_object() else { continue };
                        let fidx = fo.get("frameIdx").and_then(|v| v.as_i64()).unwrap_or(i as i64);
                        let ts = fo.get("tsSec").and_then(|v| v.as_f64()).unwrap_or(0.0);
                        let thumb = fo.get("thumbRelPath").and_then(|v| v.as_str());
                        let extra = fo.get("extra").and_then(|v| serde_json::to_string(v).ok());
                        ins.execute(params![aid, fidx, ts, thumb, extra])?;
                    }
                }
                tx.commit()?;
                self.no_undo_report(
                    "video_keyframes.replace",
                    custom_label.unwrap_or("保存视频关键帧"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "audio_waveform.upsert" => {
                let now = now_ms();
                let aid = require_str(obj, &["assetId", "itemId", "id"])?;
                let peaks: Vec<u8> = obj
                    .get("peaks")
                    .and_then(|v| v.as_array())
                    .map(|a| a.iter().filter_map(|x| x.as_u64().map(|n| n.min(255) as u8)).collect())
                    .unwrap_or_default();
                let sr = obj.get("sampleRate").and_then(|v| v.as_i64());
                let br = obj.get("bitrateKbps").and_then(|v| v.as_i64());
                let bpm = obj.get("bpm").and_then(|v| v.as_f64());
                self.conn.prepare_cached(
                    "INSERT INTO audio_waveforms (asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6)
                     ON CONFLICT(asset_id) DO UPDATE SET
                        peaks = excluded.peaks,
                        sample_rate = excluded.sample_rate,
                        bitrate_kbps = excluded.bitrate_kbps,
                        bpm = excluded.bpm,
                        updated_at_ms = excluded.updated_at_ms",
                )?.execute(params![aid, peaks, sr, br, bpm, now])?;
                self.no_undo_report(
                    "audio_waveform.upsert",
                    custom_label.unwrap_or("保存音频波形"),
                    vec![aid],
                    Vec::new(),
                )
            }
            "workflow_kv.set" | "kv.set" => {
                let section = require_str(obj, &["section"])?;
                let key = require_str(obj, &["key"])?;
                let val_json = serde_json::to_string(obj.get("value").unwrap_or(&Value::Null))?;
                kv_set_json(&self.conn, &section, &key, &val_json, now_ms())?;
                self.no_undo_report(
                    "workflow_kv.set",
                    custom_label.unwrap_or("保存工作流键值"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "workflow_kv.delete" | "kv.delete" => {
                let section = require_str(obj, &["section"])?;
                let key = require_str(obj, &["key"])?;
                kv_delete_key(&self.conn, &section, &key)?;
                self.no_undo_report(
                    "workflow_kv.delete",
                    custom_label.unwrap_or("删除工作流键值"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "in_place_root.add" => {
                let path = require_str(obj, &["path", "rootDir", "absPath"])?;
                let label = obj.get("name").or_else(|| obj.get("label")).and_then(|v| v.as_str());
                let xmp = obj.get("xmpMode").or_else(|| obj.get("xmp_mode")).and_then(|v| v.as_str());
                let globs: Option<Vec<String>> = obj
                    .get("ignoreGlobs")
                    .and_then(|v| v.as_array())
                    .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_string)).collect());
                let _ = self.add_in_place_root(Path::new(&path), label, globs.as_deref(), xmp)?;
                self.no_undo_report(
                    "in_place_root.add",
                    custom_label.unwrap_or("添加原位根目录"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "in_place_root.remove" => {
                let rid = require_str(obj, &["rootId", "id"])?;
                let _ = self.remove_in_place_root(&rid)?;
                self.no_undo_report(
                    "in_place_root.remove",
                    custom_label.unwrap_or("移除原位根目录"),
                    Vec::new(),
                    Vec::new(),
                )
            }
            "domain_meta.upsert" => {
                let aid = require_str(obj, &["assetId", "itemId", "id"])?;
                let now = now_ms();
                let mut row = self.load_asset_domain_meta(&aid)?.unwrap_or_else(|| AssetDomainMetaRow {
                    asset_id: aid.clone(),
                    updated_at_ms: now,
                    ..Default::default()
                });
                if let Some(v) = obj.get("fontFamily").and_then(|v| v.as_str()) { row.font_family = Some(v.to_string()); }
                if let Some(v) = obj.get("fontSubfamily").and_then(|v| v.as_str()) { row.font_subfamily = Some(v.to_string()); }
                if let Some(v) = obj.get("fontStyleCls").and_then(|v| v.as_str()) { row.font_style_cls = Some(v.to_string()); }
                if let Some(v) = obj.get("fontLicense").and_then(|v| v.as_str()) { row.font_license = Some(v.to_string()); }
                if let Some(v) = obj.get("fontCjkMask").and_then(|v| v.as_i64()) { row.font_cjk_mask = v; }
                if let Some(v) = obj.get("fontAxesJson").and_then(|v| v.as_str()) { row.font_axes_json = Some(v.to_string()); }
                if let Some(v) = obj.get("audioBpm").and_then(|v| v.as_f64()) { row.audio_bpm = Some(v); }
                if let Some(v) = obj.get("audioKey").and_then(|v| v.as_str()) { row.audio_key = Some(v.to_string()); }
                if let Some(v) = obj.get("audioLufs").and_then(|v| v.as_f64()) { row.audio_lufs = Some(v); }
                if let Some(v) = obj.get("audioUcsCat").and_then(|v| v.as_str()) { row.audio_ucs_cat = Some(v.to_string()); }
                if let Some(v) = obj.get("meshTriangles").and_then(|v| v.as_i64()) { row.mesh_triangles = Some(v); }
                if let Some(v) = obj.get("meshMaterials").and_then(|v| v.as_i64()) { row.mesh_materials = Some(v); }
                if let Some(v) = obj.get("pbrSlotsMask").and_then(|v| v.as_i64()) { row.pbr_slots_mask = v; }
                if let Some(v) = obj.get("aigcArch").and_then(|v| v.as_str()) { row.aigc_arch = Some(v.to_string()); }
                if let Some(v) = obj.get("pageCount").and_then(|v| v.as_i64()) { row.page_count = Some(v); }
                if let Some(v) = obj.get("codeLang").and_then(|v| v.as_str()) { row.code_lang = Some(v.to_string()); }
                if let Some(v) = obj.get("aggregationKey").and_then(|v| v.as_str()) { row.aggregation_key = Some(v.to_string()); }
                if let Some(v) = obj.get("embeddedPreviewJson").and_then(|v| v.as_str()) { row.embedded_preview_json = Some(v.to_string()); }
                if let Some(v) = obj.get("metaJson").and_then(|v| v.as_str()) { row.meta_json = Some(v.to_string()); }
                if let Some(patch_obj) = obj
                    .get("metaJsonPatch")
                    .or_else(|| obj.get("meta_json_patch"))
                    .and_then(|v| v.as_object())
                {
                    let mut base_map = row
                        .meta_json
                        .as_deref()
                        .and_then(|s| serde_json::from_str::<Value>(s).ok())
                        .and_then(|v| match v {
                            Value::Object(m) => Some(m),
                            _ => None,
                        })
                        .unwrap_or_default();
                    for (pk, pv) in patch_obj {
                        base_map.insert(pk.clone(), pv.clone());
                    }
                    row.meta_json = Some(Value::Object(base_map).to_string());
                }
                row.updated_at_ms = now;
                self.upsert_asset_domain_meta(&row, custom_label.unwrap_or("更新域元数据"))
            }
            "asset_text.replace" | "text_chunks.replace" => {
                let aid = require_str(obj, &["assetId", "asset_id", "itemId", "id"])?;
                let source_kind = require_str(obj, &["sourceKind", "source_kind"])?;
                validate_text_source_kind(&source_kind)?;
                let default_lang = obj
                    .get("lang")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string);
                let now = now_ms();
                let mut chunks = Vec::new();
                if let Some(arr) = obj.get("chunks").and_then(|v| v.as_array()) {
                    for (idx, item) in arr.iter().enumerate() {
                        let text = item
                            .get("text")
                            .and_then(|v| v.as_str())
                            .unwrap_or("")
                            .to_string();
                        let chunk_lang = item
                            .get("lang")
                            .and_then(|v| v.as_str())
                            .map(str::trim)
                            .filter(|s| !s.is_empty())
                            .map(str::to_string)
                            .or_else(|| default_lang.clone());
                        chunks.push(AssetTextChunkRow {
                            asset_id: aid.clone(),
                            source_kind: source_kind.clone(),
                            chunk_index: item
                                .get("chunkIndex")
                                .or_else(|| item.get("chunk_index"))
                                .and_then(|v| v.as_i64())
                                .unwrap_or(idx as i64),
                            ts_start_sec: item
                                .get("tsStartSec")
                                .or_else(|| item.get("ts_start_sec"))
                                .and_then(|v| v.as_f64()),
                            ts_end_sec: item
                                .get("tsEndSec")
                                .or_else(|| item.get("ts_end_sec"))
                                .and_then(|v| v.as_f64()),
                            lang: chunk_lang,
                            text,
                            updated_at_ms: now,
                        });
                    }
                }
                let written = chunks.len();
                self.replace_asset_text_chunks(&aid, &source_kind, &chunks)?;
                extra_result = Some(json!({ "written": written }));
                Ok(MutationReport {
                    seq: 0,
                    op: if op_norm == "asset_text.replace" {
                        "asset_text.replace".into()
                    } else {
                        "text_chunks.replace".into()
                    },
                    label: custom_label.unwrap_or("保存文本分块").into(),
                    touched_asset_ids: vec![aid],
                    touched_folder_ids: Vec::new(),
                    history: self.history_state()?,
                })
            }
            "aigc_links.reconcile" | "aigc.reconcile_links" => {
                let asset_ids_opt: Option<Vec<String>> = obj
                    .get("assetIds")
                    .or_else(|| obj.get("asset_ids"))
                    .and_then(|v| v.as_array())
                    .map(|arr| {
                        arr.iter()
                            .filter_map(|x| x.as_str().map(str::trim))
                            .filter(|s| !s.is_empty())
                            .map(str::to_string)
                            .collect()
                    });
                let dry_run = obj
                    .get("dryRun")
                    .or_else(|| obj.get("dry_run"))
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let (rep, report) = self.reconcile_aigc_links(
                    asset_ids_opt.as_deref(),
                    dry_run,
                    custom_label,
                )?;
                extra_result = Some(json!({
                    "created": rep.created,
                    "skipped": rep.skipped,
                }));
                Ok(report)
            }
            "font.set_activated" | "font.activate" | "font.deactivate" => {
                let now = now_ms();
                let clear_all = obj
                    .get("clearAll")
                    .or_else(|| obj.get("clear_all"))
                    .and_then(|v| v.as_bool())
                    .unwrap_or(false);
                let scope = obj
                    .get("scope")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .unwrap_or("session")
                    .to_string();

                let mut updates: Vec<(String, bool)> = Vec::new();
                let mut seen: HashSet<String> = HashSet::new();

                if !clear_all {
                    if let Some(amap) = obj
                        .get("activatedMap")
                        .or_else(|| obj.get("map"))
                        .and_then(|v| v.as_object())
                    {
                        for (aid, v) in amap {
                            let clean = aid.trim();
                            if clean.is_empty() {
                                continue;
                            }
                            let act = v.as_bool().unwrap_or_else(|| {
                                v.as_str()
                                    .map(|s| {
                                        matches!(
                                            s.trim().to_ascii_lowercase().as_str(),
                                            "1" | "true" | "activate" | "activated" | "on"
                                        )
                                    })
                                    .unwrap_or(false)
                            });
                            if seen.insert(clean.to_string()) {
                                updates.push((clean.to_string(), act));
                            }
                        }
                    } else {
                        let activated = match op_norm.as_str() {
                            "font.activate" => true,
                            "font.deactivate" => false,
                            _ => obj
                                .get("activated")
                                .or_else(|| obj.get("active"))
                                .or_else(|| obj.get("enabled"))
                                .or_else(|| obj.get("state"))
                                .and_then(|v| {
                                    v.as_bool().or_else(|| {
                                        v.as_str().and_then(|s| {
                                            match s.trim().to_ascii_lowercase().as_str() {
                                                "1" | "true" | "activate" | "activated" | "on" => {
                                                    Some(true)
                                                }
                                                "0" | "false" | "deactivate" | "deactivated"
                                                | "off" => Some(false),
                                                _ => None,
                                            }
                                        })
                                    })
                                })
                                .ok_or_else(|| {
                                    StoreError::InvalidArgument(
                                        "font.set_activated requires boolean activated/active (or clearAll: true)".into(),
                                    )
                                })?,
                        };

                        let mut ids = extract_id_list(
                            obj,
                            &["assetIds", "itemIds", "ids", "assetId", "itemId", "id"],
                        );
                        if ids.is_empty() {
                            if let Some(fam) = obj
                                .get("family")
                                .or_else(|| obj.get("fontFamily"))
                                .and_then(|v| v.as_str())
                                .map(str::trim)
                                .filter(|s| !s.is_empty())
                            {
                                let mut stmt = self.conn.prepare_cached(
                                    "SELECT dm.asset_id FROM asset_domain_meta dm \
                                     JOIN assets a ON a.id = dm.asset_id \
                                     WHERE a.is_deleted = 0 AND lower(dm.font_family) = lower(?1)",
                                )?;
                                let mut rows = stmt.query(params![fam])?;
                                while let Some(r) = rows.next()? {
                                    let aid: String = r.get(0)?;
                                    if !aid.is_empty() {
                                        ids.push(aid);
                                    }
                                }
                            }
                        }
                        if ids.is_empty() {
                            return Err(StoreError::InvalidArgument(
                                "font.set_activated requires assetId/assetIds or fontFamily".into(),
                            ));
                        }
                        for aid in ids {
                            let clean = aid.trim();
                            if !clean.is_empty() && seen.insert(clean.to_string()) {
                                updates.push((clean.to_string(), activated));
                            }
                        }
                    }
                }

                let mut touched: Vec<String> = Vec::new();
                let tx = self
                    .conn
                    .transaction_with_behavior(TransactionBehavior::Immediate)?;
                if clear_all {
                    {
                        let mut stmt = tx.prepare(
                            "SELECT key FROM workflow_kv WHERE section = 'font_activated'",
                        )?;
                        let mut rows = stmt.query([])?;
                        while let Some(r) = rows.next()? {
                            if let Ok(k) = r.get::<_, String>(0) {
                                if !k.is_empty() {
                                    touched.push(k);
                                }
                            }
                        }
                    }
                    tx.execute(
                        "DELETE FROM workflow_kv WHERE section = 'font_activated'",
                        [],
                    )?;
                } else {
                    for (aid, act) in &updates {
                        if *act {
                            let val_json = json!({
                                "activated": true,
                                "scope": scope,
                                "updatedAtMs": now,
                            })
                            .to_string();
                            kv_set_json(&tx, "font_activated", aid, &val_json, now)?;
                        } else {
                            kv_delete_key(&tx, "font_activated", aid)?;
                        }
                        touched.push(aid.clone());
                    }
                }
                tx.commit()?;
                self.no_undo_report(
                    "font.set_activated",
                    custom_label.unwrap_or(if clear_all {
                        "清空字体激活状态"
                    } else {
                        "更新字体激活状态"
                    }),
                    touched,
                    Vec::new(),
                )
            }

            // --- Apple Photos (PhotoKit) zero-copy virtual source sync ---
            "apple_photos.configure" => self.apple_photos_configure(obj),
            "apple_photos.sync_albums" => self.apple_photos_sync_albums(obj),
            "apple_photos.sync_batch" => self.apple_photos_sync_batch(obj),
            "apple_photos.reconcile_removals" => self.apple_photos_reconcile_removals(obj),
            "apple_photos.set_cloud_status" => self.apple_photos_set_cloud_status(obj),

            other => Err(StoreError::InvalidArgument(format!(
                "unsupported workflow mutation op: {other}"
            ))),
        };
        if res.is_ok() {
            self.record_last_writer_best_effort(now_ms());
        }
        res.map(|rep| (rep, extra_result))
    }

    /// Execute a structured v7/v0.9.5 workflow JSON mutation directly against SQLite.
    /// Backward-compatible wrapper over `workflow_mutate_with_result_json`.
    pub fn workflow_mutate_json(
        &mut self,
        op: &str,
        payload_json: &str,
    ) -> StoreResult<MutationReport> {
        self.workflow_mutate_with_result_json(op, payload_json)
            .map(|(rep, _)| rep)
    }

    /// Batch upsert Vision quality scores (`asset_quality`) in a single transaction without `undo_log`.
    /// Omitted keys preserve existing DB column values; unknown `assetId`s are skipped cleanly.
    pub fn batch_upsert_asset_quality_from_json(
        &mut self,
        items: &[Value],
        custom_label: Option<&str>,
    ) -> StoreResult<(usize, MutationReport)> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut upserted = 0usize;
        let mut touched: Vec<String> = Vec::new();
        let mut seen_touched: HashSet<String> = HashSet::new();
        {
            let mut exists_stmt = tx.prepare_cached("SELECT 1 FROM assets WHERE id = ?1")?;
            let mut prev_stmt = tx.prepare_cached(
                "SELECT aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score \
                 FROM asset_quality WHERE asset_id = ?1",
            )?;
            let mut upsert_stmt = tx.prepare_cached(
                "INSERT INTO asset_quality (asset_id, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7)
                 ON CONFLICT(asset_id) DO UPDATE SET
                    aesthetic_score = excluded.aesthetic_score,
                    is_utility = excluded.is_utility,
                    blur_score = excluded.blur_score,
                    eyes_closed = excluded.eyes_closed,
                    sharp_score = excluded.sharp_score,
                    updated_at_ms = excluded.updated_at_ms",
            )?;

            for item in items {
                let Some(io) = item.as_object() else {
                    continue;
                };
                let Some(aid) = ["assetId", "asset_id", "itemId", "id"]
                    .iter()
                    .find_map(|k| io.get(*k).and_then(|v| v.as_str()))
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    continue;
                };
                let exists: bool = exists_stmt
                    .query_row(params![aid], |_| Ok(true))
                    .optional()?
                    .unwrap_or(false);
                if !exists {
                    continue;
                }
                let (mut aesthetic, mut is_util, mut blur, mut eyes_closed, mut sharp): (
                    Option<f64>,
                    bool,
                    Option<f64>,
                    bool,
                    Option<f64>,
                ) = prev_stmt
                    .query_row(params![aid], |r| {
                        Ok((
                            r.get::<_, Option<f64>>(0)?,
                            r.get::<_, i64>(1)? != 0,
                            r.get::<_, Option<f64>>(2)?,
                            r.get::<_, i64>(3)? != 0,
                            r.get::<_, Option<f64>>(4)?,
                        ))
                    })
                    .optional()?
                    .unwrap_or((None, false, None, false, None));

                if let Some(v) = io.get("aestheticScore").or_else(|| io.get("aesthetic_score")) {
                    aesthetic = v.as_f64().filter(|x| x.is_finite());
                }
                if let Some(v) = io.get("isUtility").or_else(|| io.get("is_utility")) {
                    if let Some(b) = v.as_bool() {
                        is_util = b;
                    }
                }
                if let Some(v) = io.get("blurScore").or_else(|| io.get("blur_score")) {
                    blur = v.as_f64().filter(|x| x.is_finite());
                }
                if let Some(v) = io.get("eyesClosed").or_else(|| io.get("eyes_closed")) {
                    if let Some(b) = v.as_bool() {
                        eyes_closed = b;
                    }
                }
                if let Some(v) = io.get("sharpScore").or_else(|| io.get("sharp_score")) {
                    sharp = v.as_f64().filter(|x| x.is_finite());
                }

                upsert_stmt.execute(params![
                    aid,
                    aesthetic,
                    if is_util { 1i64 } else { 0 },
                    blur,
                    if eyes_closed { 1i64 } else { 0 },
                    sharp,
                    now
                ])?;
                upserted += 1;
                if seen_touched.insert(aid.to_string()) {
                    touched.push(aid.to_string());
                }
            }
        }
        tx.commit()?;
        if upserted > 0 {
            self.note_local_write_committed(now);
        }
        let report = self.no_undo_report(
            "asset_quality.batch_upsert",
            custom_label.unwrap_or("批量写入美学质量评分"),
            touched,
            Vec::new(),
        )?;
        Ok((upserted, report))
    }

    /// Batch upsert VLM enrichment metadata (`asset_ai_enrichment`) in a single transaction
    /// without `undo_log`, synchronizing `shadowTags` into `asset_tags(is_shadow=1)` and
    /// incrementally updating FTS5 (`fts_assets`) when enabled.
    pub fn batch_upsert_asset_ai_enrichment_from_json(
        &mut self,
        items: &[Value],
        custom_label: Option<&str>,
    ) -> StoreResult<(usize, MutationReport)> {
        self.ensure_not_conflicted()?;
        let now = now_ms();
        let fts_enabled = self.fts_enabled;
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        let mut upserted = 0usize;
        let mut touched: Vec<String> = Vec::new();
        let mut seen_touched: HashSet<String> = HashSet::new();
        let mut tag_cache: HashMap<String, i64> = HashMap::new();
        {
            let mut exists_stmt = tx.prepare_cached("SELECT 1 FROM assets WHERE id = ?1")?;
            let mut prev_stmt = tx.prepare_cached(
                "SELECT caption, style, lighting, mood, shadow_tags_json, model_id \
                 FROM asset_ai_enrichment WHERE asset_id = ?1",
            )?;
            let mut upsert_stmt = tx.prepare_cached(
                "INSERT INTO asset_ai_enrichment (asset_id, caption, style, lighting, mood, shadow_tags_json, model_id, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)
                 ON CONFLICT(asset_id) DO UPDATE SET
                    caption = excluded.caption,
                    style = excluded.style,
                    lighting = excluded.lighting,
                    mood = excluded.mood,
                    shadow_tags_json = excluded.shadow_tags_json,
                    model_id = excluded.model_id,
                    updated_at_ms = excluded.updated_at_ms",
            )?;

            for item in items {
                let Some(io) = item.as_object() else {
                    continue;
                };
                let Some(aid) = ["assetId", "asset_id", "itemId", "id"]
                    .iter()
                    .find_map(|k| io.get(*k).and_then(|v| v.as_str()))
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                else {
                    continue;
                };
                let exists: bool = exists_stmt
                    .query_row(params![aid], |_| Ok(true))
                    .optional()?
                    .unwrap_or(false);
                if !exists {
                    continue;
                }
                let (mut caption, mut style, mut lighting, mut mood, mut shadow_tags_json, mut model_id): (
                    String,
                    String,
                    String,
                    String,
                    Option<String>,
                    Option<String>,
                ) = prev_stmt
                    .query_row(params![aid], |r| {
                        Ok((
                            r.get::<_, String>(0)?,
                            r.get::<_, String>(1)?,
                            r.get::<_, String>(2)?,
                            r.get::<_, String>(3)?,
                            r.get::<_, Option<String>>(4)?,
                            r.get::<_, Option<String>>(5)?,
                        ))
                    })
                    .optional()?
                    .unwrap_or_default();

                if let Some(v) = io.get("caption") {
                    caption = v.as_str().unwrap_or("").to_string();
                }
                if let Some(v) = io.get("style") {
                    style = v.as_str().unwrap_or("").to_string();
                }
                if let Some(v) = io.get("lighting") {
                    lighting = v.as_str().unwrap_or("").to_string();
                }
                if let Some(v) = io.get("mood") {
                    mood = v.as_str().unwrap_or("").to_string();
                }
                if let Some(v) = io.get("modelId").or_else(|| io.get("model_id")) {
                    model_id = v.as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_string);
                }
                let mut shadow_tags_to_sync: Option<Vec<String>> = None;
                if let Some(v) = io.get("shadowTags").or_else(|| io.get("shadow_tags")) {
                    let parsed_tags: Vec<String> = v
                        .as_array()
                        .map(|arr| {
                            let mut out_t = Vec::new();
                            let mut seen_t = HashSet::new();
                            for tv in arr {
                                if let Some(s) = tv.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                                    if seen_t.insert(s.to_lowercase()) {
                                        out_t.push(s.to_string());
                                    }
                                }
                            }
                            out_t
                        })
                        .unwrap_or_default();
                    shadow_tags_json = serde_json::to_string(&parsed_tags).ok();
                    shadow_tags_to_sync = Some(parsed_tags);
                }

                upsert_stmt.execute(params![
                    aid,
                    caption,
                    style,
                    lighting,
                    mood,
                    shadow_tags_json,
                    model_id,
                    now
                ])?;
                if let Some(ref stags) = shadow_tags_to_sync {
                    replace_asset_tags_cached(&tx, aid, stags, true, now, &mut tag_cache)?;
                }
                upserted += 1;
                if seen_touched.insert(aid.to_string()) {
                    touched.push(aid.to_string());
                }
            }
        }
        if !touched.is_empty() {
            Self::sync_fts_for_asset_ids_in_tx(&tx, fts_enabled, &touched)?;
        }
        tx.commit()?;
        if upserted > 0 {
            self.note_local_write_committed(now);
        }
        let report = self.no_undo_report(
            "asset_ai_enrichment.batch_upsert",
            custom_label.unwrap_or("批量写入多模态理解元数据"),
            touched,
            Vec::new(),
        )?;
        Ok((upserted, report))
    }

    /// Automatically reconcile AIGC lineage links (`model_sample`, `workflow_output`, `prompt_output`)
    /// by matching `asset_ai_meta` against `.safetensors`/model weights, ComfyUI workflows, and
    /// `.prompt`/`prompt_template` assets. Never creates self-links; supports `assetIds` scope and `dryRun`.
    pub fn reconcile_aigc_links(
        &mut self,
        asset_ids: Option<&[String]>,
        dry_run: bool,
        custom_label: Option<&str>,
    ) -> StoreResult<(AigcLinksReconcileReport, MutationReport)> {
        self.ensure_not_conflicted()?;
        let scope_filter: Option<HashSet<&str>> = asset_ids
            .filter(|s| !s.is_empty())
            .map(|s| s.iter().map(String::as_str).collect());

        // 1. Collect candidate model assets (.safetensors/.ckpt/.pt/.pth/.gguf/.bin or AiModelWeight)
        let mut model_by_stem: HashMap<String, Vec<String>> = HashMap::new();
        let mut model_by_hash: HashMap<String, Vec<String>> = HashMap::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT a.id, a.name, a.rel_path, a.ext, a.content_sha256, dm.meta_json
                 FROM assets a
                 LEFT JOIN asset_domain_meta dm ON dm.asset_id = a.id
                 WHERE a.is_deleted = 0
                   AND (lower(a.ext) IN ('safetensors','ckpt','pt','pth','gguf','bin')
                        OR a.subtype = ?1)",
            )?;
            let mut rows = stmt.query(params![AssetSubtype::AigcModel as i64])?;
            while let Some(r) = rows.next()? {
                let aid: String = r.get(0)?;
                let name: String = r.get(1)?;
                let rel_path: String = r.get(2)?;
                let sha_blob: Option<Vec<u8>> = r.get(4)?;
                let meta_json: Option<String> = r.get(5)?;

                let mut stems = HashSet::new();
                if let Some(st) = normalize_model_stem(&name) {
                    stems.insert(st);
                }
                if let Some(st) = normalize_model_stem_from_rel_path(&rel_path, &aid) {
                    stems.insert(st);
                }
                for st in stems {
                    model_by_stem.entry(st).or_default().push(aid.clone());
                }
                if let Some(blob) = sha_blob {
                    if blob.len() >= 5 {
                        let hex_full = bytes_to_hex_lower(&blob);
                        let prefix10 = &hex_full[..10.min(hex_full.len())];
                        model_by_hash
                            .entry(prefix10.to_string())
                            .or_default()
                            .push(aid.clone());
                        if hex_full.len() >= 8 {
                            model_by_hash
                                .entry(hex_full[..8].to_string())
                                .or_default()
                                .push(aid.clone());
                        }
                    }
                }
                if let Some(mj) = meta_json.as_deref() {
                    if let Ok(Value::Object(map)) = serde_json::from_str::<Value>(mj) {
                        for hk in ["autov2", "autoV2", "sha256", "modelHash", "hash"] {
                            if let Some(h) = map.get(hk).and_then(Value::as_str) {
                                let hl = h.trim().to_ascii_lowercase();
                                if hl.len() >= 8 {
                                    model_by_hash
                                        .entry(hl[..10.min(hl.len())].to_string())
                                        .or_default()
                                        .push(aid.clone());
                                    model_by_hash
                                        .entry(hl[..8].to_string())
                                        .or_default()
                                        .push(aid.clone());
                                }
                            }
                        }
                    }
                }
            }
        }
        for v in model_by_stem.values_mut() {
            v.sort();
            v.dedup();
        }
        for v in model_by_hash.values_mut() {
            v.sort();
            v.dedup();
        }

        // 2. Collect candidate workflow assets (comfy_workflow payloads or ComfyWorkflow subtype)
        struct WorkflowCand {
            id: String,
            canonical_json: Option<String>,
            class_types: Vec<String>,
            name_low: String,
        }
        let mut workflow_cands: Vec<WorkflowCand> = Vec::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT a.id, a.name, p.body_json, p.body_text,
                        (SELECT group_concat(tc.text, '\n') FROM asset_text_content tc WHERE tc.asset_id = a.id)
                 FROM assets a
                 LEFT JOIN asset_payloads p ON p.asset_id = a.id
                 WHERE a.is_deleted = 0
                   AND (p.payload_kind = 'comfy_workflow' OR a.subtype = ?1)",
            )?;
            let mut rows = stmt.query(params![AssetSubtype::WorkflowGraph as i64])?;
            while let Some(r) = rows.next()? {
                let aid: String = r.get(0)?;
                let name: String = r.get(1)?;
                let body_json: Option<String> = r.get(2)?;
                let body_text: Option<String> = r.get(3)?;
                let text_body: Option<String> = r.get(4)?;
                let raw_wf = body_json
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| body_text.filter(|s| !s.trim().is_empty()))
                    .or_else(|| text_body.filter(|s| !s.trim().is_empty()));
                let (canon, class_types) = raw_wf
                    .as_deref()
                    .map(parse_workflow_signature)
                    .unwrap_or((None, Vec::new()));
                workflow_cands.push(WorkflowCand {
                    id: aid,
                    canonical_json: canon,
                    class_types,
                    name_low: name.trim().to_lowercase(),
                });
            }
        }

        // 3. Collect candidate prompt assets (.prompt files or prompt_template payloads)
        struct PromptCand {
            id: String,
            norm_body: String,
            template_literals: Vec<String>,
        }
        let mut prompt_cands: Vec<PromptCand> = Vec::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT a.id, a.ext, a.annotation, p.body_text,
                        (SELECT group_concat(tc.text, ' ') FROM asset_text_content tc WHERE tc.asset_id = a.id)
                 FROM assets a
                 LEFT JOIN asset_payloads p ON p.asset_id = a.id
                 WHERE a.is_deleted = 0
                   AND (lower(a.ext) = 'prompt'
                        OR p.payload_kind = 'prompt_template'
                        OR a.subtype = ?1)",
            )?;
            let mut rows = stmt.query(params![AssetSubtype::PromptTemplate as i64])?;
            while let Some(r) = rows.next()? {
                let aid: String = r.get(0)?;
                let annotation: String = r.get(2)?;
                let body_text: Option<String> = r.get(3)?;
                let text_content: Option<String> = r.get(4)?;
                let raw = body_text
                    .filter(|s| !s.trim().is_empty())
                    .or_else(|| text_content.filter(|s| !s.trim().is_empty()))
                    .unwrap_or(annotation);
                let norm = normalize_prompt_text(&raw);
                if norm.chars().count() < 8 {
                    continue;
                }
                let template_literals = extract_prompt_template_literals(&raw);
                prompt_cands.push(PromptCand {
                    id: aid,
                    norm_body: norm,
                    template_literals,
                });
            }
        }

        // 4. Scan generated assets with `asset_ai_meta` and compute deterministic planned links
        let mut planned: BTreeMap<(String, String, &'static str), String> = BTreeMap::new();
        {
            let mut stmt = self.conn.prepare(
                "SELECT ai.asset_id, ai.prompt, ai.model_name, ai.model_hash, ai.loras_json, ai.workflow_json
                 FROM asset_ai_meta ai
                 JOIN assets a ON a.id = ai.asset_id
                 WHERE a.is_deleted = 0",
            )?;
            let mut rows = stmt.query([])?;
            while let Some(r) = rows.next()? {
                let gen_id: String = r.get(0)?;
                let prompt: String = r.get(1)?;
                let model_name: Option<String> = r.get(2)?;
                let model_hash: Option<String> = r.get(3)?;
                let loras_json: Option<String> = r.get(4)?;
                let workflow_json: Option<String> = r.get(5)?;

                // 4a. model_sample via model_name
                if let Some(mn) = model_name.as_deref() {
                    if let Some(st) = normalize_model_stem(mn) {
                        if let Some(mids) = model_by_stem.get(&st) {
                            for mid in mids {
                                if mid != &gen_id {
                                    planned
                                        .entry((mid.clone(), gen_id.clone(), "model_sample"))
                                        .or_insert_with(|| {
                                            json!({"auto": true, "matchedBy": "model_name", "token": st}).to_string()
                                        });
                                }
                            }
                        }
                    }
                }
                // 4b. model_sample via model_hash (AutoV2 10-hex or 8-hex prefix)
                if let Some(mh) = model_hash.as_deref() {
                    let hl = mh.trim().to_ascii_lowercase();
                    if hl.len() >= 8 {
                        let key10 = &hl[..10.min(hl.len())];
                        let hit_ids = model_by_hash
                            .get(key10)
                            .or_else(|| model_by_hash.get(&hl[..8]));
                        if let Some(mids) = hit_ids {
                            for mid in mids {
                                if mid != &gen_id {
                                    planned
                                        .entry((mid.clone(), gen_id.clone(), "model_sample"))
                                        .or_insert_with(|| {
                                            json!({"auto": true, "matchedBy": "model_hash", "token": key10}).to_string()
                                        });
                                }
                            }
                        }
                    }
                }
                // 4c. model_sample via LoRA entries
                if let Some(lj) = loras_json.as_deref() {
                    if let Ok(Value::Array(arr)) = serde_json::from_str::<Value>(lj) {
                        for lv in arr {
                            let Some(lstr) = lv.as_str() else { continue };
                            let base = lstr.split(':').next().unwrap_or(lstr);
                            if let Some(st) = normalize_model_stem(base) {
                                if let Some(mids) = model_by_stem.get(&st) {
                                    for mid in mids {
                                        if mid != &gen_id {
                                            planned
                                                .entry((mid.clone(), gen_id.clone(), "model_sample"))
                                                .or_insert_with(|| {
                                                    json!({"auto": true, "matchedBy": "lora", "token": st}).to_string()
                                                });
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                // 4d. workflow_output via workflow_json
                if !workflow_cands.is_empty() {
                    if let Some(wf_raw) = workflow_json.as_deref().filter(|s| !s.trim().is_empty()) {
                        let (gen_canon, gen_classes) = parse_workflow_signature(wf_raw);
                        for wc in &workflow_cands {
                            if wc.id == gen_id {
                                continue;
                            }
                            let exact_match = gen_canon.is_some()
                                && wc.canonical_json.is_some()
                                && gen_canon == wc.canonical_json;
                            let graph_match = !exact_match
                                && gen_classes.len() >= 3
                                && gen_classes == wc.class_types;
                            let name_ref_match = !exact_match
                                && !graph_match
                                && wc.name_low.len() >= 4
                                && wf_raw.to_lowercase().contains(&wc.name_low);
                            if exact_match || graph_match || name_ref_match {
                                let matched_by = if exact_match {
                                    "workflow_exact"
                                } else if graph_match {
                                    "workflow_graph"
                                } else {
                                    "workflow_name"
                                };
                                planned
                                    .entry((wc.id.clone(), gen_id.clone(), "workflow_output"))
                                    .or_insert_with(|| {
                                        json!({"auto": true, "matchedBy": matched_by}).to_string()
                                    });
                            }
                        }
                    }
                }
                // 4e. prompt_output via prompt text / template matching
                if !prompt_cands.is_empty() {
                    let norm_gen = normalize_prompt_text(&prompt);
                    if norm_gen.chars().count() >= 8 {
                        for pc in &prompt_cands {
                            if pc.id == gen_id {
                                continue;
                            }
                            let matched_by = if norm_gen == pc.norm_body {
                                Some("prompt_exact")
                            } else if !pc.template_literals.is_empty()
                                && prompt_matches_template(&norm_gen, &pc.template_literals)
                            {
                                Some("prompt_template")
                            } else if (pc.norm_body.chars().count() >= 16
                                && norm_gen.contains(&pc.norm_body))
                                || (norm_gen.chars().count() >= 16
                                    && pc.norm_body.contains(&norm_gen))
                            {
                                Some("prompt_substring")
                            } else {
                                None
                            };
                            if let Some(mb) = matched_by {
                                planned
                                    .entry((pc.id.clone(), gen_id.clone(), "prompt_output"))
                                    .or_insert_with(|| {
                                        json!({"auto": true, "matchedBy": mb}).to_string()
                                    });
                            }
                        }
                    }
                }
            }
        }

        // Apply optional `assetIds` scope filter
        if let Some(ref scope) = scope_filter {
            planned.retain(|(src, dst, _), _| {
                scope.contains(src.as_str()) || scope.contains(dst.as_str())
            });
        }

        // 5. Diff against existing `asset_links` and insert if !dry_run
        let now = now_ms();
        let mut created = 0usize;
        let mut skipped = 0usize;
        let mut touched_set: BTreeSet<String> = BTreeSet::new();

        if dry_run {
            let mut exists_stmt = self.conn.prepare_cached(
                "SELECT 1 FROM asset_links WHERE src_asset_id = ?1 AND dst_asset_id = ?2 AND link_kind = ?3",
            )?;
            for (src, dst, kind) in planned.keys() {
                let exists: bool = exists_stmt
                    .query_row(params![src, dst, kind], |_| Ok(true))
                    .optional()?
                    .unwrap_or(false);
                if exists {
                    skipped += 1;
                } else {
                    created += 1;
                }
            }
        } else {
            let tx = self
                .conn
                .transaction_with_behavior(TransactionBehavior::Immediate)?;
            {
                let mut exists_stmt = tx.prepare_cached(
                    "SELECT 1 FROM asset_links WHERE src_asset_id = ?1 AND dst_asset_id = ?2 AND link_kind = ?3",
                )?;
                let mut ins_stmt = tx.prepare_cached(
                    "INSERT OR IGNORE INTO asset_links (src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5)",
                )?;
                for ((src, dst, kind), meta_json) in &planned {
                    let exists: bool = exists_stmt
                        .query_row(params![src, dst, kind], |_| Ok(true))
                        .optional()?
                        .unwrap_or(false);
                    if exists {
                        skipped += 1;
                    } else {
                        let changed = ins_stmt.execute(params![src, dst, kind, meta_json, now])?;
                        if changed > 0 {
                            created += 1;
                            touched_set.insert(src.clone());
                            touched_set.insert(dst.clone());
                        } else {
                            skipped += 1;
                        }
                    }
                }
            }
            tx.commit()?;
            if created > 0 {
                self.note_local_write_committed(now);
            }
        }

        let report = self.no_undo_report(
            "aigc_links.reconcile",
            custom_label.unwrap_or("自动关联 AIGC 资产血缘"),
            touched_set.into_iter().collect(),
            Vec::new(),
        )?;
        Ok((AigcLinksReconcileReport { created, skipped }, report))
    }

    /// Persist bounded `(source_cdn_url, asset_id)` ledger into `workflow_kv`
    /// (`section = 'collected_source_urls'`, `key = 'default'`) without creating an undo entry.
    pub fn save_collected_source_urls(&mut self, pairs: &[(String, String)]) -> StoreResult<()> {
        self.ensure_not_conflicted()?;
        let val_json = serde_json::to_string(pairs)
            .map_err(|e| StoreError::InvalidArgument(e.to_string()))?;
        let now = now_ms();
        let tx = self.conn.transaction_with_behavior(TransactionBehavior::Immediate)?;
        kv_set_json(&tx, "collected_source_urls", "default", &val_json, now)?;
        commit_store_tx!(self, tx, now);
        Ok(())
    }

    // =========================================================================
    // Schema v3 ACID CRUD: Virtual Assets, Compound Bundles, Traits, Links, Domain Meta
    // =========================================================================

    /// Create a first-class Virtual / Inline asset stored in `assets` (`root_id='virtual'`)
    /// + `asset_payloads` (<= 2 MiB ceiling), with full ACID Undo + Redo.
    pub fn create_virtual_asset(
        &mut self,
        req: VirtualAssetCreate,
        label: &str,
    ) -> StoreResult<(String, MutationReport)> {
        self.ensure_not_conflicted()?;
        validate_payload_kind(&req.payload_kind)?;
        let total_bytes = req.body_text.len() + req.body_json.as_ref().map_or(0, String::len);
        if total_bytes > MAX_VIRTUAL_PAYLOAD_BYTES {
            return Err(StoreError::InvalidArgument(format!(
                "virtual asset payload exceeds 2 MiB ceiling ({total_bytes} bytes)"
            )));
        }
        let now = now_ms();
        let id = req
            .id
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(generate_virtual_asset_id);
        let name = if req.name.trim().is_empty() {
            default_virtual_name(&req.payload_kind).to_string()
        } else {
            req.name.trim().to_string()
        };
        let ext = req
            .ext
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| default_virtual_ext(&req.payload_kind, req.code_lang.as_deref()).to_string());
        let mime = req
            .mime
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| default_virtual_mime(&req.payload_kind).to_string());
        let cls = classify_virtual_payload_kind(&req.payload_kind);
        let traits = cls.default_traits | req.extra_traits;
        let preview_text = req
            .preview_text
            .filter(|s| !s.is_empty())
            .unwrap_or_else(|| build_preview_text(&req.body_text, req.body_json.as_deref()));
        let rel_path = format!("virtual/{id}");
        let asset_row = AssetRow {
            id: id.clone(),
            root_id: "virtual".into(),
            rel_path,
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name,
            ext,
            mime: Some(mime.clone()),
            width: req.width,
            height: req.height,
            size_bytes: total_bytes as i64,
            duration_sec: None,
            btime_ms: now,
            mtime_ms: now,
            file_mtime_ns: 0,
            star: req.star.unwrap_or(0).clamp(0, 5),
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: req.url.unwrap_or_default(),
            annotation: req.annotation.unwrap_or_default(),
            dominant_rgb: req.dominant_rgb,
            palettes_json: req.palettes_json,
            thumb_rel_path: req.thumb_rel_path,
            thumb_max_dim: 0,
            ai_privacy: req.ai_privacy.unwrap_or(0),
            extra_json: None,
        };
        let domain = req
            .domain
            .filter(|&d| d != trove_types::AssetDomain::Unknown as u8)
            .unwrap_or(cls.domain as u8);
        let v3_ext = AssetV3ExtRow {
            domain,
            representation: cls.representation as u8,
            subtype: cls.subtype as u8,
            card_grammar: cls.card_grammar as u8,
            traits,
            compound_kind: CompoundKind::None as u8,
            compound_count: 0,
            bundle_policy: BundlePolicy::Auto as u8,
        };
        let payload_row = AssetPayloadRow {
            asset_id: id.clone(),
            payload_kind: req.payload_kind.clone(),
            schema_version: req.schema_version.unwrap_or(1),
            mime,
            body_text: req.body_text,
            body_json: req.body_json,
            preview_text,
            content_sha256: None,
            updated_at_ms: now,
        };
        let domain_meta = req.code_lang.as_ref().map(|lang| AssetDomainMetaRow {
            asset_id: id.clone(),
            code_lang: Some(lang.clone()),
            updated_at_ms: now,
            ..Default::default()
        });
        let agg = AssetAggregate {
            asset: asset_row,
            folder_ids: req.folder_ids,
            tags: req.tags,
            shadow_tags: Vec::new(),
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: Vec::new(),
            v2_ext: None,
            v3_ext: None,
            payload: None,
            members: Vec::new(),
            quality: None,
            ai_enrichment: None,
            video_keyframes: Vec::new(),
            audio_waveform: None,
            domain_meta: None,
            text_chunks: Vec::new(),
            links: Vec::new(),
        };

        self.run_undo_tx(label, |tx, now| {
            write_asset_aggregate(tx, &agg, now)?;
            write_asset_v3_ext(tx, &id, &v3_ext)?;
            write_asset_payload(tx, &payload_row)?;
            if let Some(ref dm) = domain_meta {
                write_asset_domain_meta(tx, dm)?;
            }

            let undo_ops = vec![UndoOp::DeleteAsset {
                asset_id: id.clone(),
            }];
            let mut redo_ops = vec![
                UndoOp::UpsertAsset {
                    snapshot: Box::new(agg),
                },
                UndoOp::SetAssetV3Ext {
                    asset_id: id.clone(),
                    ext: v3_ext,
                },
                UndoOp::UpsertAssetPayload {
                    payload: Box::new(payload_row),
                },
            ];
            if let Some(dm) = domain_meta {
                redo_ops.push(UndoOp::UpsertAssetDomainMeta { meta: Box::new(dm) });
            }
            let touched = vec![id.clone()];
            Ok(UndoTxOutcome::new(id, "virtual.create", undo_ops, redo_ops, touched, Vec::new()).with_fts())
        })
    }

    /// Update an existing Virtual asset's metadata and/or `asset_payloads` with full Undo + Redo.
    pub fn update_virtual_asset(
        &mut self,
        req: VirtualAssetUpdate,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let prev_agg = load_asset_aggregate(tx, &req.asset_id)?.ok_or_else(|| {
                StoreError::NotFound(format!("virtual asset not found: {}", req.asset_id))
            })?;
            let prev_payload = tx
                .prepare_cached(
                    "SELECT asset_id, payload_kind, schema_version, mime, body_text, body_json,
                            preview_text, content_sha256, updated_at_ms
                     FROM asset_payloads WHERE asset_id = ?1",
                )?
                .query_row(params![&req.asset_id], |r| {
                    Ok(AssetPayloadRow {
                        asset_id: r.get(0)?,
                        payload_kind: r.get(1)?,
                        schema_version: r.get(2)?,
                        mime: r.get(3)?,
                        body_text: r.get(4)?,
                        body_json: r.get(5)?,
                        preview_text: r.get(6)?,
                        content_sha256: r.get(7)?,
                        updated_at_ms: r.get(8)?,
                    })
                })
                .optional()?
                .ok_or_else(|| {
                    StoreError::NotFound(format!("asset_payloads row missing: {}", req.asset_id))
                })?;

            let mut next_payload = prev_payload.clone();
            if let Some(bt) = req.body_text {
                next_payload.body_text = bt;
            }
            if let Some(bj) = req.body_json {
                next_payload.body_json = bj;
            }
            let total_bytes =
                next_payload.body_text.len() + next_payload.body_json.as_ref().map_or(0, String::len);
            if total_bytes > MAX_VIRTUAL_PAYLOAD_BYTES {
                return Err(StoreError::InvalidArgument(format!(
                    "virtual asset payload exceeds 2 MiB ceiling ({total_bytes} bytes)"
                )));
            }
            next_payload.preview_text = req
                .preview_text
                .unwrap_or_else(|| build_preview_text(&next_payload.body_text, next_payload.body_json.as_deref()));
            next_payload.updated_at_ms = now;

            let mut next_agg = prev_agg.clone();
            if let Some(nm) = req.name {
                if !nm.trim().is_empty() {
                    next_agg.asset.name = nm.trim().to_string();
                }
            }
            if let Some(u) = req.url {
                next_agg.asset.url = u;
            }
            if let Some(ann) = req.annotation {
                next_agg.asset.annotation = ann;
            }
            if let Some(dom) = req.dominant_rgb {
                next_agg.asset.dominant_rgb = dom;
            }
            if let Some(pal) = req.palettes_json {
                next_agg.asset.palettes_json = pal;
            }
            if let Some(tr) = req.thumb_rel_path {
                next_agg.asset.thumb_rel_path = tr;
            }
            next_agg.asset.size_bytes = total_bytes as i64;
            next_agg.asset.mtime_ms = now;

            write_asset_aggregate(tx, &next_agg, now)?;
            write_asset_payload(tx, &next_payload)?;

            let mut undo_ops = vec![
                UndoOp::UpsertAssetPayload {
                    payload: Box::new(prev_payload),
                },
                UndoOp::UpsertAsset {
                    snapshot: Box::new(prev_agg),
                },
            ];
            let mut redo_ops = vec![
                UndoOp::UpsertAsset {
                    snapshot: Box::new(next_agg),
                },
                UndoOp::UpsertAssetPayload {
                    payload: Box::new(next_payload),
                },
            ];

            if let Some(lang) = req.code_lang {
                let prev_dm = load_domain_meta_in_tx(tx, &req.asset_id)?;
                let mut next_dm = prev_dm.clone().unwrap_or_else(|| AssetDomainMetaRow {
                    asset_id: req.asset_id.clone(),
                    updated_at_ms: now,
                    ..Default::default()
                });
                next_dm.code_lang = Some(lang);
                next_dm.updated_at_ms = now;
                write_asset_domain_meta(tx, &next_dm)?;
                if let Some(p) = prev_dm {
                    undo_ops.push(UndoOp::UpsertAssetDomainMeta { meta: Box::new(p) });
                } else {
                    undo_ops.push(UndoOp::DeleteAssetDomainMeta {
                        asset_id: req.asset_id.clone(),
                    });
                }
                redo_ops.push(UndoOp::UpsertAssetDomainMeta {
                    meta: Box::new(next_dm),
                });
            }

            Ok(UndoTxOutcome::new(
                (),
                "virtual.update",
                undo_ops,
                redo_ops,
                vec![req.asset_id],
                Vec::new(),
            )
            .with_fts())
        })
    }

    /// Manually group >=2 assets into a Compound bundle under `primary_id` (`bundle_policy=1 (Locked)`
    /// + `AssetTraits::COMPOUND_LOCKED (bit 62)`), with complete ACID Undo + Redo.
    pub fn group_compound_assets(
        &mut self,
        primary_id: &str,
        member_ids: &[String],
        compound_kind: CompoundKind,
        roles: Option<&HashMap<String, String>>,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let primary_agg = load_asset_aggregate(tx, primary_id)?
                .ok_or_else(|| StoreError::NotFound(format!("primary asset not found: {primary_id}")))?;
            let prev_primary_v3 = load_v3_ext_in_tx(tx, primary_id)?;
            let prev_primary_members = load_members_in_tx(tx, primary_id)?;

            // Collect unique secondary member IDs excluding primary_id
            let mut ordered_ids: Vec<String> = vec![primary_id.to_string()];
            let mut seen: HashSet<String> = [primary_id.to_string()].into_iter().collect();
            for mid in member_ids {
                if seen.insert(mid.clone()) {
                    ordered_ids.push(mid.clone());
                }
            }
            if ordered_ids.len() < 2 {
                return Err(StoreError::InvalidArgument(
                    "compound.group requires at least 2 distinct asset IDs".into(),
                ));
            }

            let mut undo_ops: Vec<UndoOp> = Vec::new();
            let mut redo_ops: Vec<UndoOp> = Vec::new();
            let mut new_members: Vec<AssetMemberRow> = Vec::with_capacity(ordered_ids.len());
            let mut seen_member_paths: HashSet<(String, String)> = HashSet::new();
            let mut merged_tags: HashSet<String> = primary_agg.tags.iter().cloned().collect();
            let mut merged_folders: HashSet<String> = primary_agg.folder_ids.iter().cloned().collect();
            let mut best_star = primary_agg.asset.star;
            let mut del_asset = tx.prepare_cached("DELETE FROM assets WHERE id = ?1")?;

            for (idx, aid) in ordered_ids.iter().enumerate() {
                let agg = if aid == primary_id {
                    primary_agg.clone()
                } else {
                    load_asset_aggregate(tx, aid)?
                        .ok_or_else(|| StoreError::NotFound(format!("member asset not found: {aid}")))?
                };
                let existing_members = if aid == primary_id {
                    prev_primary_members.clone()
                } else {
                    agg.members.clone()
                };
                let role = roles
                    .and_then(|m| m.get(aid))
                    .cloned()
                    .unwrap_or_else(|| if idx == 0 { "primary".into() } else { "member".into() });
                if seen_member_paths.insert((agg.asset.root_id.clone(), agg.asset.rel_path.clone())) {
                    let sort_ord = new_members.len() as i64;
                    new_members.push(AssetMemberRow {
                        id: format!("mem_{primary_id}_{sort_ord}_{aid}"),
                        parent_asset_id: primary_id.to_string(),
                        root_id: agg.asset.root_id.clone(),
                        rel_path: agg.asset.rel_path.clone(),
                        role,
                        is_primary: idx == 0,
                        sort_order: sort_ord,
                        frame_index: None,
                        weight_value: None,
                        sub_label: agg.asset.ext.to_ascii_uppercase(),
                        ext: agg.asset.ext.clone(),
                        size_bytes: agg.asset.size_bytes,
                        width: agg.asset.width,
                        height: agg.asset.height,
                        fs_dev: agg.asset.fs_dev,
                        fs_ino: agg.asset.fs_ino,
                        file_mtime_ns: agg.asset.file_mtime_ns,
                        content_prefix_sha1: agg.asset.content_prefix_sha1.clone(),
                        content_sha256: agg.asset.content_sha256.clone(),
                        is_missing: agg.asset.is_missing,
                        meta_json: None,
                    });
                }
                // Flatten any pre-existing non-primary `asset_members` when an input is already compound.
                for mut em in existing_members {
                    if seen_member_paths.insert((em.root_id.clone(), em.rel_path.clone())) {
                        let sort_ord = new_members.len() as i64;
                        em.id = format!("mem_{primary_id}_{sort_ord}_{aid}");
                        em.parent_asset_id = primary_id.to_string();
                        em.is_primary = false;
                        em.sort_order = sort_ord;
                        new_members.push(em);
                    }
                }
                if aid != primary_id {
                    let sec_v3 = load_v3_ext_in_tx(tx, aid)?;
                    for t in &agg.tags {
                        merged_tags.insert(t.clone());
                    }
                    for f in &agg.folder_ids {
                        merged_folders.insert(f.clone());
                    }
                    if agg.asset.star > best_star {
                        best_star = agg.asset.star;
                    }
                    // Push SetAssetV3Ext BEFORE UpsertAsset because `undo_ops.reverse()` runs below,
                    // ensuring UpsertAsset inserts the row first and SetAssetV3Ext runs second!
                    undo_ops.push(UndoOp::SetAssetV3Ext {
                        asset_id: aid.clone(),
                        ext: sec_v3,
                    });
                    undo_ops.push(UndoOp::UpsertAsset {
                        snapshot: Box::new(agg),
                    });
                    del_asset.execute(params![aid])?;
                    redo_ops.push(UndoOp::DeleteAsset {
                        asset_id: aid.clone(),
                    });
                }
            }
            drop(del_asset);

            let mut next_primary_agg = primary_agg.clone();
            next_primary_agg.tags = merged_tags.into_iter().collect();
            next_primary_agg.folder_ids = merged_folders.into_iter().collect();
            next_primary_agg.asset.star = best_star;
            next_primary_agg.asset.mtime_ms = now;
            write_asset_aggregate(tx, &next_primary_agg, now)?;

            let cls = classify_ext_v3(&norm_ext(&primary_agg.asset.ext));
            let mut next_v3 = prev_primary_v3.clone();
            if next_v3.domain == 0 {
                next_v3.domain = cls.domain as u8;
                next_v3.subtype = cls.subtype as u8;
                next_v3.card_grammar = cls.card_grammar as u8;
            }
            next_v3.representation = AssetRepresentation::Compound as u8;
            next_v3.compound_kind = if compound_kind == CompoundKind::None {
                CompoundKind::CustomBundle as u8
            } else {
                compound_kind as u8
            };
            next_v3.compound_count = new_members.len().min(u16::MAX as usize) as u16;
            next_v3.bundle_policy = BundlePolicy::Locked as u8;
            next_v3.traits |= trait_bits::IS_COMPOUND | trait_bits::COMPOUND_LOCKED;
            write_asset_v3_ext(tx, primary_id, &next_v3)?;
            replace_asset_members(tx, primary_id, &new_members)?;

            undo_ops.push(UndoOp::ReplaceAssetMembers {
                parent_asset_id: primary_id.to_string(),
                members: prev_primary_members,
            });
            undo_ops.push(UndoOp::SetAssetV3Ext {
                asset_id: primary_id.to_string(),
                ext: prev_primary_v3,
            });
            undo_ops.push(UndoOp::UpsertAsset {
                snapshot: Box::new(primary_agg),
            });
            undo_ops.reverse();

            redo_ops.push(UndoOp::UpsertAsset {
                snapshot: Box::new(next_primary_agg),
            });
            redo_ops.push(UndoOp::SetAssetV3Ext {
                asset_id: primary_id.to_string(),
                ext: next_v3,
            });
            redo_ops.push(UndoOp::ReplaceAssetMembers {
                parent_asset_id: primary_id.to_string(),
                members: new_members,
            });

            Ok(UndoTxOutcome::new((), "compound.group", undo_ops, redo_ops, ordered_ids, Vec::new()).with_fts())
        })
    }

    /// Dissolve a Compound bundle back into independent Atomic assets:
    /// - Clears `IS_COMPOUND` AND `COMPOUND_LOCKED (bit 62)`;
    /// - Sets `bundle_policy = 2 (SplitExempt)` on the primary and all re-materialized children;
    /// - Writes `bundle_suppressions(root_id, dir_rel, group_key)` so Watch / In-Place never re-merges.
    pub fn dissolve_compound_asset(
        &mut self,
        parent_asset_id: &str,
        label: &str,
    ) -> StoreResult<(Vec<String>, MutationReport)> {
        self.run_undo_tx(label, |tx, now| {
            let parent_agg = load_asset_aggregate(tx, parent_asset_id)?.ok_or_else(|| {
                StoreError::NotFound(format!("compound asset not found: {parent_asset_id}"))
            })?;
            let prev_v3 = load_v3_ext_in_tx(tx, parent_asset_id)?;
            let prev_members = load_members_in_tx(tx, parent_asset_id)?;
            if prev_members.is_empty() && prev_v3.representation != AssetRepresentation::Compound as u8 {
                return Err(StoreError::InvalidArgument(format!(
                    "asset {parent_asset_id} is not a compound bundle"
                )));
            }

            let agg_key: Option<String> = tx
                .prepare_cached("SELECT aggregation_key FROM asset_domain_meta WHERE asset_id = ?1")?
                .query_row(params![parent_asset_id], |r| r.get(0))
                .optional()?
                .flatten();

            let (dir_rel, stem) = split_rel_dir_and_stem(&parent_agg.asset.rel_path);
            let group_key = agg_key.unwrap_or_else(|| {
                format!(
                    "dissolved:{}:{}",
                    CompoundKind::from_u8(prev_v3.compound_kind).key(),
                    stem.to_ascii_lowercase()
                )
            });
            let suppression = BundleSuppressionRow {
                root_id: parent_agg.asset.root_id.clone(),
                dir_rel: dir_rel.clone(),
                group_key: group_key.clone(),
                created_at_ms: now,
            };

            let mut undo_ops: Vec<UndoOp> = Vec::new();
            let mut redo_ops: Vec<UndoOp> = Vec::new();
            let mut restored_ids: Vec<String> = vec![parent_asset_id.to_string()];

            // 1. Update primary asset back to Atomic + SplitExempt + clear IS_COMPOUND & COMPOUND_LOCKED
            let mut next_parent_v3 = prev_v3.clone();
            next_parent_v3.representation = AssetRepresentation::Atomic as u8;
            next_parent_v3.compound_kind = CompoundKind::None as u8;
            next_parent_v3.compound_count = 0;
            next_parent_v3.bundle_policy = BundlePolicy::SplitExempt as u8;
            next_parent_v3.traits &= !(trait_bits::IS_COMPOUND | trait_bits::COMPOUND_LOCKED);
            write_asset_v3_ext(tx, parent_asset_id, &next_parent_v3)?;
            tx.prepare_cached("DELETE FROM asset_members WHERE parent_asset_id = ?1")?
                .execute(params![parent_asset_id])?;
            tx.prepare_cached(
                "INSERT INTO bundle_suppressions (root_id, dir_rel, group_key, created_at_ms)
                 VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(root_id, dir_rel, group_key) DO UPDATE SET created_at_ms = excluded.created_at_ms",
            )?
            .execute(params![
                &suppression.root_id,
                &suppression.dir_rel,
                &suppression.group_key,
                suppression.created_at_ms
            ])?;

            redo_ops.push(UndoOp::SetAssetV3Ext {
                asset_id: parent_asset_id.to_string(),
                ext: next_parent_v3,
            });
            redo_ops.push(UndoOp::ReplaceAssetMembers {
                parent_asset_id: parent_asset_id.to_string(),
                members: Vec::new(),
            });
            redo_ops.push(UndoOp::UpsertBundleSuppression {
                suppression: suppression.clone(),
            });

            // 2. Re-materialize each non-primary member as an independent Atomic SplitExempt asset
            for (i, m) in prev_members.iter().enumerate() {
                if m.is_primary || m.rel_path == parent_agg.asset.rel_path {
                    continue;
                }
                let new_id = generate_dissolved_asset_id(parent_asset_id, i);
                let (_, m_stem) = split_rel_dir_and_stem(&m.rel_path);
                let ext_l = norm_ext(&m.ext);
                let cls = classify_ext_v3(&ext_l);
                let child_agg = AssetAggregate {
                    asset: AssetRow {
                        id: new_id.clone(),
                        root_id: m.root_id.clone(),
                        rel_path: m.rel_path.clone(),
                        fs_dev: m.fs_dev,
                        fs_ino: m.fs_ino,
                        content_prefix_sha1: m.content_prefix_sha1.clone(),
                        content_sha256: m.content_sha256.clone(),
                        name: if m_stem.is_empty() { m.rel_path.clone() } else { m_stem },
                        ext: m.ext.clone(),
                        mime: None,
                        width: m.width,
                        height: m.height,
                        size_bytes: m.size_bytes,
                        duration_sec: None,
                        btime_ms: parent_agg.asset.btime_ms,
                        mtime_ms: now,
                        file_mtime_ns: m.file_mtime_ns,
                        star: parent_agg.asset.star,
                        triage: parent_agg.asset.triage,
                        is_deleted: false,
                        deleted_at_ms: None,
                        is_missing: m.is_missing,
                        url: String::new(),
                        annotation: String::new(),
                        dominant_rgb: None,
                        palettes_json: None,
                        thumb_rel_path: None,
                        thumb_max_dim: 0,
                        ai_privacy: parent_agg.asset.ai_privacy,
                        extra_json: None,
                    },
                    folder_ids: parent_agg.folder_ids.clone(),
                    tags: parent_agg.tags.clone(),
                    shadow_tags: Vec::new(),
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: Vec::new(),
                    v2_ext: None,
                    v3_ext: None,
                    payload: None,
                    members: Vec::new(),
                    quality: None,
                    ai_enrichment: None,
                    video_keyframes: Vec::new(),
                    audio_waveform: None,
                    domain_meta: None,
                    text_chunks: Vec::new(),
                    links: Vec::new(),
                };
                let child_v3 = AssetV3ExtRow {
                    domain: cls.domain as u8,
                    representation: AssetRepresentation::Atomic as u8,
                    subtype: cls.subtype as u8,
                    card_grammar: cls.card_grammar as u8,
                    traits: cls.default_traits,
                    compound_kind: CompoundKind::None as u8,
                    compound_count: 0,
                    bundle_policy: BundlePolicy::SplitExempt as u8,
                };
                write_asset_aggregate(tx, &child_agg, now)?;
                write_asset_v3_ext(tx, &new_id, &child_v3)?;
                undo_ops.push(UndoOp::DeleteAsset {
                    asset_id: new_id.clone(),
                });
                redo_ops.push(UndoOp::UpsertAsset {
                    snapshot: Box::new(child_agg),
                });
                redo_ops.push(UndoOp::SetAssetV3Ext {
                    asset_id: new_id.clone(),
                    ext: child_v3,
                });
                restored_ids.push(new_id);
            }

            undo_ops.push(UndoOp::DeleteBundleSuppression {
                root_id: suppression.root_id,
                dir_rel: suppression.dir_rel,
                group_key: suppression.group_key,
            });
            undo_ops.push(UndoOp::SetAssetV3Ext {
                asset_id: parent_asset_id.to_string(),
                ext: prev_v3,
            });
            undo_ops.push(UndoOp::ReplaceAssetMembers {
                parent_asset_id: parent_asset_id.to_string(),
                members: prev_members,
            });

            Ok(UndoTxOutcome::new(
                restored_ids.clone(),
                "compound.dissolve",
                undo_ops,
                redo_ops,
                restored_ids,
                Vec::new(),
            )
            .with_fts())
        })
    }

    /// Switch which member of a Compound asset is primary (updating `assets.rel_path`/dims/ext
    /// while preserving `parent_asset_id` and all tags/folders/star/annotations) with full Undo + Redo.
    pub fn set_compound_primary(
        &mut self,
        parent_asset_id: &str,
        member_id_or_rel: &str,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let prev_agg = load_asset_aggregate(tx, parent_asset_id)?.ok_or_else(|| {
                StoreError::NotFound(format!("compound asset not found: {parent_asset_id}"))
            })?;
            let prev_members = load_members_in_tx(tx, parent_asset_id)?;
            let target_idx = prev_members
                .iter()
                .position(|m| m.id == member_id_or_rel || m.rel_path == member_id_or_rel)
                .ok_or_else(|| {
                    StoreError::NotFound(format!(
                        "member '{member_id_or_rel}' not found in compound {parent_asset_id}"
                    ))
                })?;

            let mut next_members = prev_members.clone();
            for (i, m) in next_members.iter_mut().enumerate() {
                m.is_primary = i == target_idx;
            }
            let chosen = &next_members[target_idx];
            let mut next_agg = prev_agg.clone();
            next_agg.asset.rel_path = chosen.rel_path.clone();
            next_agg.asset.ext = chosen.ext.clone();
            next_agg.asset.size_bytes = chosen.size_bytes;
            if chosen.width.is_some() {
                next_agg.asset.width = chosen.width;
            }
            if chosen.height.is_some() {
                next_agg.asset.height = chosen.height;
            }
            next_agg.asset.fs_dev = chosen.fs_dev;
            next_agg.asset.fs_ino = chosen.fs_ino;
            next_agg.asset.content_prefix_sha1 = chosen.content_prefix_sha1.clone();
            next_agg.asset.content_sha256 = chosen.content_sha256.clone();
            next_agg.asset.file_mtime_ns = chosen.file_mtime_ns;
            next_agg.asset.mtime_ms = now;

            write_asset_aggregate(tx, &next_agg, now)?;
            replace_asset_members(tx, parent_asset_id, &next_members)?;

            let undo_ops = vec![
                UndoOp::ReplaceAssetMembers {
                    parent_asset_id: parent_asset_id.to_string(),
                    members: prev_members,
                },
                UndoOp::UpsertAsset {
                    snapshot: Box::new(prev_agg),
                },
            ];
            let redo_ops = vec![
                UndoOp::UpsertAsset {
                    snapshot: Box::new(next_agg),
                },
                UndoOp::ReplaceAssetMembers {
                    parent_asset_id: parent_asset_id.to_string(),
                    members: next_members,
                },
            ];
            Ok(UndoTxOutcome::new(
                (),
                "compound.set_primary",
                undo_ops,
                redo_ops,
                vec![parent_asset_id.to_string()],
                Vec::new(),
            )
            .with_fts())
        })
    }

    /// Edit members of a Compound bundle (add atomic assets, remove members, update roles),
    /// locking the bundle (`bundle_policy=1`, `COMPOUND_LOCKED (bit 62)`) with full Undo + Redo.
    pub fn edit_compound_members(
        &mut self,
        parent_asset_id: &str,
        add_asset_ids: &[String],
        remove_member_ids: &[String],
        role_updates: &HashMap<String, String>,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, _now| {
            let prev_agg = load_asset_aggregate(tx, parent_asset_id)?.ok_or_else(|| {
                StoreError::NotFound(format!("compound asset not found: {parent_asset_id}"))
            })?;
            let prev_v3 = load_v3_ext_in_tx(tx, parent_asset_id)?;
            let prev_members = load_members_in_tx(tx, parent_asset_id)?;

            let mut undo_ops: Vec<UndoOp> = Vec::new();
            let mut redo_ops: Vec<UndoOp> = Vec::new();
            let mut touched = vec![parent_asset_id.to_string()];

            let remove_set: HashSet<&str> = remove_member_ids.iter().map(String::as_str).collect();
            let mut next_members: Vec<AssetMemberRow> = prev_members
                .iter()
                .filter(|m| !remove_set.contains(m.id.as_str()) && !remove_set.contains(m.rel_path.as_str()))
                .cloned()
                .collect();

            for m in &mut next_members {
                if let Some(new_role) = role_updates.get(&m.id).or_else(|| role_updates.get(&m.rel_path)) {
                    m.role = new_role.clone();
                }
            }

            let mut next_order = next_members.iter().map(|m| m.sort_order).max().unwrap_or(-1) + 1;
            {
                let mut del_asset = tx.prepare_cached("DELETE FROM assets WHERE id = ?1")?;
                for aid in add_asset_ids {
                    if aid == parent_asset_id {
                        continue;
                    }
                    let agg = load_asset_aggregate(tx, aid)?
                        .ok_or_else(|| StoreError::NotFound(format!("asset to add not found: {aid}")))?;
                    let sec_v3 = load_v3_ext_in_tx(tx, aid)?;
                    let role = role_updates
                        .get(aid)
                        .cloned()
                        .unwrap_or_else(|| "member".into());
                    next_members.push(AssetMemberRow {
                        id: format!("mem_{parent_asset_id}_{next_order}_{aid}"),
                        parent_asset_id: parent_asset_id.to_string(),
                        root_id: agg.asset.root_id.clone(),
                        rel_path: agg.asset.rel_path.clone(),
                        role,
                        is_primary: false,
                        sort_order: next_order,
                        frame_index: None,
                        weight_value: None,
                        sub_label: agg.asset.ext.to_ascii_uppercase(),
                        ext: agg.asset.ext.clone(),
                        size_bytes: agg.asset.size_bytes,
                        width: agg.asset.width,
                        height: agg.asset.height,
                        fs_dev: agg.asset.fs_dev,
                        fs_ino: agg.asset.fs_ino,
                        file_mtime_ns: agg.asset.file_mtime_ns,
                        content_prefix_sha1: agg.asset.content_prefix_sha1.clone(),
                        content_sha256: agg.asset.content_sha256.clone(),
                        is_missing: agg.asset.is_missing,
                        meta_json: None,
                    });
                    next_order += 1;
                    undo_ops.push(UndoOp::UpsertAsset {
                        snapshot: Box::new(agg),
                    });
                    undo_ops.push(UndoOp::SetAssetV3Ext {
                        asset_id: aid.clone(),
                        ext: sec_v3,
                    });
                    del_asset.execute(params![aid])?;
                    redo_ops.push(UndoOp::DeleteAsset {
                        asset_id: aid.clone(),
                    });
                    touched.push(aid.clone());
                }
            }

            if next_members.is_empty() {
                return Err(StoreError::InvalidArgument(
                    "cannot remove all members; use compound.dissolve instead".into(),
                ));
            }

            let mut next_v3 = prev_v3.clone();
            next_v3.representation = AssetRepresentation::Compound as u8;
            next_v3.compound_count = next_members.len().min(u16::MAX as usize) as u16;
            next_v3.bundle_policy = BundlePolicy::Locked as u8;
            next_v3.traits |= trait_bits::IS_COMPOUND | trait_bits::COMPOUND_LOCKED;
            write_asset_v3_ext(tx, parent_asset_id, &next_v3)?;
            replace_asset_members(tx, parent_asset_id, &next_members)?;

            // Promote a new primary automatically if the primary member was removed
            let _ = promote_primary_if_needed_in_tx(tx, parent_asset_id)?;
            let final_agg = load_asset_aggregate(tx, parent_asset_id)?.unwrap_or(prev_agg.clone());
            let final_v3 = load_v3_ext_in_tx(tx, parent_asset_id)?;
            let final_members = load_members_in_tx(tx, parent_asset_id)?;

            undo_ops.push(UndoOp::ReplaceAssetMembers {
                parent_asset_id: parent_asset_id.to_string(),
                members: prev_members,
            });
            undo_ops.push(UndoOp::SetAssetV3Ext {
                asset_id: parent_asset_id.to_string(),
                ext: prev_v3,
            });
            undo_ops.push(UndoOp::UpsertAsset {
                snapshot: Box::new(prev_agg),
            });
            undo_ops.reverse();

            redo_ops.push(UndoOp::UpsertAsset {
                snapshot: Box::new(final_agg),
            });
            redo_ops.push(UndoOp::SetAssetV3Ext {
                asset_id: parent_asset_id.to_string(),
                ext: final_v3,
            });
            redo_ops.push(UndoOp::ReplaceAssetMembers {
                parent_asset_id: parent_asset_id.to_string(),
                members: final_members,
            });

            Ok(UndoTxOutcome::new((), "compound.edit_members", undo_ops, redo_ops, touched, Vec::new()).with_fts())
        })
    }

    /// Add/remove capability trait bits (`AssetTraits(u64)`) on a batch of assets with full Undo + Redo.
    pub fn set_asset_traits_batch(
        &mut self,
        asset_ids: &[String],
        add_mask: u64,
        remove_mask: u64,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, now| {
            let mut undo_ops = Vec::with_capacity(asset_ids.len());
            let mut redo_ops = Vec::with_capacity(asset_ids.len());
            let mut touched = Vec::with_capacity(asset_ids.len());
            for aid in asset_ids {
                if !asset_exists(tx, aid)? {
                    continue;
                }
                let prev = load_v3_ext_in_tx(tx, aid)?;
                let mut next = prev.clone();
                next.traits = (next.traits | add_mask) & !remove_mask;
                if next == prev {
                    continue;
                }
                write_asset_v3_ext(tx, aid, &next)?;
                tx.prepare_cached("UPDATE assets SET mtime_ms = ?1 WHERE id = ?2")?
                    .execute(params![now, aid])?;
                undo_ops.push(UndoOp::SetAssetV3Ext {
                    asset_id: aid.clone(),
                    ext: prev,
                });
                redo_ops.push(UndoOp::SetAssetV3Ext {
                    asset_id: aid.clone(),
                    ext: next,
                });
                touched.push(aid.clone());
            }
            Ok(UndoTxOutcome::new((), "asset.set_traits", undo_ops, redo_ops, touched, Vec::new()))
        })
    }

    /// Create or remove a directional cross-asset link (`asset_links`) with full Undo + Redo.
    pub fn link_assets(
        &mut self,
        src_id: &str,
        dst_id: &str,
        link_kind: &str,
        meta_json: Option<String>,
        remove: bool,
        label: &str,
    ) -> StoreResult<MutationReport> {
        validate_link_kind(link_kind)?;
        self.run_undo_report(label, |tx, now| {
            let prev: Option<AssetLinkRow> = tx
                .prepare_cached(
                    "SELECT src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms
                     FROM asset_links WHERE src_asset_id = ?1 AND dst_asset_id = ?2 AND link_kind = ?3",
                )?
                .query_row(params![src_id, dst_id, link_kind], |r| {
                    Ok(AssetLinkRow {
                        src_asset_id: r.get(0)?,
                        dst_asset_id: r.get(1)?,
                        link_kind: r.get(2)?,
                        meta_json: r.get(3)?,
                        created_at_ms: r.get(4)?,
                    })
                })
                .optional()?;

            let (undo_ops, redo_ops) = if remove {
                tx.prepare_cached(
                    "DELETE FROM asset_links WHERE src_asset_id = ?1 AND dst_asset_id = ?2 AND link_kind = ?3",
                )?
                .execute(params![src_id, dst_id, link_kind])?;
                let u = match prev {
                    Some(p) => vec![UndoOp::UpsertAssetLink { link: p }],
                    None => Vec::new(),
                };
                let r = vec![UndoOp::DeleteAssetLink {
                    src_asset_id: src_id.to_string(),
                    dst_asset_id: dst_id.to_string(),
                    link_kind: link_kind.to_string(),
                }];
                (u, r)
            } else {
                let link = AssetLinkRow {
                    src_asset_id: src_id.to_string(),
                    dst_asset_id: dst_id.to_string(),
                    link_kind: link_kind.to_string(),
                    meta_json,
                    created_at_ms: now,
                };
                tx.prepare_cached(
                    "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5)
                     ON CONFLICT(src_asset_id, dst_asset_id, link_kind) DO UPDATE SET
                        meta_json = excluded.meta_json,
                        created_at_ms = excluded.created_at_ms",
                )?
                .execute(params![
                    &link.src_asset_id,
                    &link.dst_asset_id,
                    &link.link_kind,
                    &link.meta_json,
                    link.created_at_ms
                ])?;
                let u = match prev {
                    Some(p) => vec![UndoOp::UpsertAssetLink { link: p }],
                    None => vec![UndoOp::DeleteAssetLink {
                        src_asset_id: src_id.to_string(),
                        dst_asset_id: dst_id.to_string(),
                        link_kind: link_kind.to_string(),
                    }],
                };
                let r = vec![UndoOp::UpsertAssetLink { link }];
                (u, r)
            };

            Ok(UndoTxOutcome::new(
                (),
                "asset.link",
                undo_ops,
                redo_ops,
                vec![src_id.to_string(), dst_id.to_string()],
                Vec::new(),
            ))
        })
    }

    /// Upsert sparse `asset_domain_meta` row with Undo + FTS5 sync.
    pub fn upsert_asset_domain_meta(
        &mut self,
        meta: &AssetDomainMetaRow,
        label: &str,
    ) -> StoreResult<MutationReport> {
        self.run_undo_report(label, |tx, _now| {
            let prev = load_domain_meta_in_tx(tx, &meta.asset_id)?;
            write_asset_domain_meta(tx, meta)?;
            let undo_ops = match prev {
                Some(p) => vec![UndoOp::UpsertAssetDomainMeta { meta: Box::new(p) }],
                None => vec![UndoOp::DeleteAssetDomainMeta {
                    asset_id: meta.asset_id.clone(),
                }],
            };
            let redo_ops = vec![UndoOp::UpsertAssetDomainMeta {
                meta: Box::new(meta.clone()),
            }];
            Ok(UndoTxOutcome::new(
                (),
                "domain_meta.upsert",
                undo_ops,
                redo_ops,
                vec![meta.asset_id.clone()],
                Vec::new(),
            )
            .with_fts())
        })
    }

    /// Replace chunked full-text rows for `(asset_id, source_kind)` and sync FTS5 if enabled.
    pub fn replace_asset_text_chunks(
        &mut self,
        asset_id: &str,
        source_kind: &str,
        chunks: &[AssetTextChunkRow],
    ) -> StoreResult<()> {
        let fts_enabled = self.fts_enabled;
        self.run_tx(|tx, now| {
            tx.prepare_cached("DELETE FROM asset_text_content WHERE asset_id = ?1 AND source_kind = ?2")?
                .execute(params![asset_id, source_kind])?;
            if !chunks.is_empty() {
                let mut ins = tx.prepare_cached(
                    "INSERT INTO asset_text_content (
                        asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms
                     ) VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8)",
                )?;
                for c in chunks {
                    ins.execute(params![
                        asset_id,
                        source_kind,
                        c.chunk_index,
                        c.ts_start_sec,
                        c.ts_end_sec,
                        c.lang,
                        c.text,
                        if c.updated_at_ms > 0 { c.updated_at_ms } else { now },
                    ])?;
                }
            }
            if source_kind == "transcript" {
                let bit = trait_bits::HAS_TRANSCRIPT as i64;
                if chunks.is_empty() {
                    tx.prepare_cached(
                        "UPDATE assets SET traits = COALESCE(traits, 0) & ?1 WHERE id = ?2",
                    )?
                    .execute(params![!bit, asset_id])?;
                } else {
                    tx.prepare_cached(
                        "UPDATE assets SET traits = COALESCE(traits, 0) | ?1 WHERE id = ?2",
                    )?
                    .execute(params![bit, asset_id])?;
                }
            }
            Self::sync_fts_for_asset_ids_in_tx(tx, fts_enabled, &[asset_id.to_string()])?;
            Ok(())
        })
    }

    /// Explicitly run P1–P7 compound reconciliation over selected parent directories in one transaction.
    pub fn reconcile_compound_dirs(
        &mut self,
        root_id: &str,
        touched_parent_dirs: &BTreeSet<String>,
        hints_by_asset_id: &HashMap<String, CompoundHint>,
    ) -> StoreResult<CompoundReconcileReport> {
        let fts_enabled = self.fts_enabled;
        self.run_tx(|tx, _now| {
            let report = reconcile_dirs_in_tx(tx, root_id, touched_parent_dirs, hints_by_asset_id)?;
            if !report.touched_asset_ids.is_empty() {
                Self::sync_fts_for_asset_ids_in_tx(tx, fts_enabled, &report.touched_asset_ids)?;
            }
            Ok(report)
        })
    }
}

/// Hard ceiling (2 MiB) for inline Virtual payloads in `asset_payloads`.
pub const MAX_VIRTUAL_PAYLOAD_BYTES: usize = 2 * 1024 * 1024;

/// Creation input for `Store::create_virtual_asset`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VirtualAssetCreate {
    #[serde(default)]
    pub id: Option<String>,
    pub payload_kind: String,
    #[serde(default)]
    pub name: String,
    #[serde(default)]
    pub ext: Option<String>,
    #[serde(default)]
    pub mime: Option<String>,
    #[serde(default)]
    pub schema_version: Option<i64>,
    #[serde(default)]
    pub body_text: String,
    #[serde(default)]
    pub body_json: Option<String>,
    #[serde(default)]
    pub preview_text: Option<String>,
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub annotation: Option<String>,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub folder_ids: Vec<String>,
    #[serde(default)]
    pub star: Option<i64>,
    #[serde(default)]
    pub dominant_rgb: Option<i64>,
    #[serde(default)]
    pub palettes_json: Option<String>,
    #[serde(default)]
    pub thumb_rel_path: Option<String>,
    #[serde(default)]
    pub width: Option<f64>,
    #[serde(default)]
    pub height: Option<f64>,
    #[serde(default)]
    pub code_lang: Option<String>,
    #[serde(default)]
    pub domain: Option<u8>,
    #[serde(default)]
    pub extra_traits: u64,
    #[serde(default)]
    pub ai_privacy: Option<i64>,
}

/// Patch input for `Store::update_virtual_asset`.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VirtualAssetUpdate {
    pub asset_id: String,
    #[serde(default)]
    pub name: Option<String>,
    #[serde(default)]
    pub body_text: Option<String>,
    #[serde(default)]
    pub body_json: Option<Option<String>>,
    #[serde(default)]
    pub preview_text: Option<String>,
    #[serde(default)]
    pub url: Option<String>,
    #[serde(default)]
    pub annotation: Option<String>,
    #[serde(default)]
    pub dominant_rgb: Option<Option<i64>>,
    #[serde(default)]
    pub palettes_json: Option<Option<String>>,
    #[serde(default)]
    pub thumb_rel_path: Option<Option<String>>,
    #[serde(default)]
    pub code_lang: Option<String>,
}

fn validate_payload_kind(kind: &str) -> StoreResult<()> {
    const ALLOWED: &[&str] = &[
        "palette",
        "gradient",
        "easing_curve",
        "design_tokens",
        "prompt_template",
        "markdown_note",
        "code_snippet",
        "web_bookmark",
        "cloud_ref",
        "comfy_workflow",
        "archive_manifest",
    ];
    if ALLOWED.contains(&kind) {
        Ok(())
    } else {
        Err(StoreError::InvalidArgument(format!(
            "unsupported payload_kind: {kind}"
        )))
    }
}

/// Outcome summary of `Store::reconcile_aigc_links` / `mutate("aigc_links.reconcile")`.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct AigcLinksReconcileReport {
    pub created: usize,
    pub skipped: usize,
}

fn validate_text_source_kind(kind: &str) -> StoreResult<()> {
    const ALLOWED: &[&str] = &[
        "body",
        "code",
        "doc_page",
        "transcript",
        "web_text",
        "subtitle",
        "archive_names",
    ];
    if ALLOWED.contains(&kind) {
        Ok(())
    } else {
        Err(StoreError::InvalidArgument(format!(
            "unsupported text sourceKind: {kind}"
        )))
    }
}

fn normalize_model_stem(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let last_seg = trimmed
        .rsplit(['/', '\\'])
        .next()
        .unwrap_or(trimmed)
        .trim();
    let mut low = last_seg.to_lowercase();
    for suf in [
        ".safetensors",
        ".ckpt",
        ".pt",
        ".pth",
        ".gguf",
        ".bin",
        ".onnx",
    ] {
        if let Some(stripped) = low.strip_suffix(suf) {
            low = stripped.to_string();
            break;
        }
    }
    let clean = low.trim();
    if clean.len() < 2 {
        None
    } else {
        Some(clean.to_string())
    }
}

fn normalize_model_stem_from_rel_path(rel_path: &str, asset_id: &str) -> Option<String> {
    let fname = rel_path.rsplit(['/', '\\']).next().unwrap_or(rel_path);
    let prefix = format!("{asset_id}__");
    let stripped = fname.strip_prefix(&prefix).unwrap_or(fname);
    normalize_model_stem(stripped)
}

fn bytes_to_hex_lower(bytes: &[u8]) -> String {
    const HEX: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &b in bytes {
        out.push(HEX[(b >> 4) as usize] as char);
        out.push(HEX[(b & 0x0F) as usize] as char);
    }
    out
}

fn canonicalize_json_value(v: &Value, depth: usize) -> Value {
    if depth >= 24 {
        return v.clone();
    }
    match v {
        Value::Object(map) => {
            let mut keys: Vec<&String> = map.keys().collect();
            keys.sort();
            let mut out = serde_json::Map::with_capacity(map.len());
            for k in keys {
                out.insert(k.clone(), canonicalize_json_value(&map[k], depth + 1));
            }
            Value::Object(out)
        }
        Value::Array(arr) => Value::Array(
            arr.iter()
                .map(|x| canonicalize_json_value(x, depth + 1))
                .collect(),
        ),
        _ => v.clone(),
    }
}

fn parse_workflow_signature(raw: &str) -> (Option<String>, Vec<String>) {
    let Ok(val) = serde_json::from_str::<Value>(raw) else {
        return (None, Vec::new());
    };
    let canon = serde_json::to_string(&canonicalize_json_value(&val, 0)).ok();
    let mut classes = Vec::new();
    if let Some(obj) = val.as_object() {
        if let Some(nodes) = obj.get("nodes").and_then(Value::as_array) {
            for n in nodes {
                if let Some(ct) = n
                    .get("type")
                    .or_else(|| n.get("class_type"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    classes.push(ct.to_ascii_lowercase());
                }
            }
        } else {
            for v in obj.values() {
                if let Some(ct) = v
                    .get("class_type")
                    .or_else(|| v.get("type"))
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                {
                    classes.push(ct.to_ascii_lowercase());
                }
            }
        }
    }
    classes.sort();
    (canon, classes)
}

fn normalize_prompt_text(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len().min(4096));
    let mut prev_ws = true;
    for ch in raw.chars() {
        if ch.is_whitespace() {
            if !prev_ws {
                out.push(' ');
                prev_ws = true;
            }
        } else {
            for lc in ch.to_lowercase() {
                out.push(lc);
            }
            prev_ws = false;
        }
    }
    if out.ends_with(' ') {
        out.pop();
    }
    out
}

fn extract_prompt_template_literals(raw: &str) -> Vec<String> {
    if !raw.contains("{{") || !raw.contains("}}") {
        return Vec::new();
    }
    let mut lits = Vec::new();
    let mut rest = raw;
    while let Some(start) = rest.find("{{") {
        let before = normalize_prompt_text(&rest[..start]);
        if before.chars().count() >= 4 {
            lits.push(before);
        }
        let after = &rest[start + 2..];
        let Some(end) = after.find("}}") else {
            rest = "";
            break;
        };
        rest = &after[end + 2..];
    }
    if !rest.is_empty() {
        let tail = normalize_prompt_text(rest);
        if tail.chars().count() >= 4 {
            lits.push(tail);
        }
    }
    let total_chars: usize = lits.iter().map(|s| s.chars().count()).sum();
    if total_chars < 12 {
        Vec::new()
    } else {
        lits
    }
}

fn prompt_matches_template(norm_gen: &str, literals: &[String]) -> bool {
    if literals.is_empty() {
        return false;
    }
    let mut cursor = norm_gen;
    for lit in literals {
        let Some(pos) = cursor.find(lit.as_str()) else {
            return false;
        };
        cursor = &cursor[pos + lit.len()..];
    }
    true
}

fn validate_link_kind(kind: &str) -> StoreResult<()> {
    const ALLOWED: &[&str] = &[
        "prompt_output",
        "workflow_output",
        "model_sample",
        "book_excerpt",
        "lut_reference",
        "derived_from",
        "related",
    ];
    if ALLOWED.contains(&kind) {
        Ok(())
    } else {
        Err(StoreError::InvalidArgument(format!(
            "unsupported link_kind: {kind}"
        )))
    }
}

fn default_virtual_name(kind: &str) -> &'static str {
    match kind {
        "palette" => "Untitled Palette",
        "gradient" => "Untitled Gradient",
        "easing_curve" => "Untitled Easing Curve",
        "design_tokens" => "Design Tokens",
        "prompt_template" => "Untitled Prompt",
        "markdown_note" => "Untitled Note",
        "code_snippet" => "Untitled Snippet",
        "web_bookmark" => "Web Bookmark",
        "cloud_ref" => "External Reference",
        "comfy_workflow" => "ComfyUI Workflow",
        "archive_manifest" => "Archive Manifest",
        _ => "Virtual Asset",
    }
}

fn default_virtual_ext(kind: &str, code_lang: Option<&str>) -> &'static str {
    match kind {
        "palette" | "gradient" => "json",
        "easing_curve" | "design_tokens" | "comfy_workflow" | "archive_manifest" => "json",
        "prompt_template" | "markdown_note" => "md",
        "web_bookmark" | "cloud_ref" => "url",
        "code_snippet" => match code_lang.unwrap_or("").to_ascii_lowercase().as_str() {
            "swift" => "swift",
            "python" | "py" => "py",
            "javascript" | "js" => "js",
            "typescript" | "ts" => "ts",
            "css" => "css",
            "html" => "html",
            "glsl" => "glsl",
            "wgsl" => "wgsl",
            "metal" => "metal",
            "hlsl" => "hlsl",
            "json" => "json",
            "yaml" | "yml" => "yaml",
            "toml" => "toml",
            _ => "txt",
        },
        _ => "txt",
    }
}

fn default_virtual_mime(kind: &str) -> &'static str {
    match kind {
        "prompt_template" | "markdown_note" => "text/markdown",
        "code_snippet" => "text/plain",
        "web_bookmark" | "cloud_ref" => "text/uri-list",
        _ => "application/json",
    }
}

fn build_preview_text(body_text: &str, body_json: Option<&str>) -> String {
    let src = if !body_text.trim().is_empty() {
        body_text
    } else {
        body_json.unwrap_or("")
    };
    let mut out = String::new();
    for ch in src.trim().chars() {
        if out.chars().count() >= 240 {
            break;
        }
        out.push(ch);
    }
    out
}

fn generate_virtual_asset_id() -> String {
    use rand::RngCore;
    let mut rnd = [0u8; 6];
    rand::thread_rng().fill_bytes(&mut rnd);
    let ts = now_ms().max(0) as u64;
    format!(
        "V{:08X}{:02X}{:02X}{:02X}{:02X}",
        (ts & 0xFFFF_FFFF) as u32,
        rnd[0],
        rnd[1],
        rnd[2],
        rnd[3]
    )
}

fn generate_dissolved_asset_id(parent_id: &str, idx: usize) -> String {
    use rand::RngCore;
    let mut rnd = [0u8; 4];
    rand::thread_rng().fill_bytes(&mut rnd);
    let prefix: String = parent_id.chars().take(6).collect();
    format!(
        "D{prefix}{idx:02X}{:02X}{:02X}{:02X}",
        rnd[0], rnd[1], rnd[2]
    )
}

fn load_v3_ext_in_tx(tx: &Transaction<'_>, asset_id: &str) -> StoreResult<AssetV3ExtRow> {
    Ok(tx
        .query_row(
            "SELECT domain, representation, subtype, card_grammar, traits,
                    compound_kind, compound_count, bundle_policy
             FROM assets WHERE id = ?1",
            params![asset_id],
            |r| {
                Ok(AssetV3ExtRow {
                    domain: r.get::<_, i64>(0)?.clamp(0, 255) as u8,
                    representation: r.get::<_, i64>(1)?.clamp(0, 3) as u8,
                    subtype: r.get::<_, i64>(2)?.clamp(0, 255) as u8,
                    card_grammar: r.get::<_, i64>(3)?.clamp(0, 7) as u8,
                    traits: r.get::<_, i64>(4)? as u64,
                    compound_kind: r.get::<_, i64>(5)?.clamp(0, 15) as u8,
                    compound_count: r.get::<_, i64>(6)?.clamp(0, u16::MAX as i64) as u16,
                    bundle_policy: r.get::<_, i64>(7)?.clamp(0, 2) as u8,
                })
            },
        )
        .optional()?
        .unwrap_or_default())
}

fn load_members_in_tx(tx: &Transaction<'_>, parent_asset_id: &str) -> StoreResult<Vec<AssetMemberRow>> {
    let mut stmt = tx.prepare_cached(
        "SELECT id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order,
                frame_index, weight_value, sub_label, ext, size_bytes, width, height,
                fs_dev, fs_ino, file_mtime_ns, content_prefix_sha1, content_sha256,
                is_missing, meta_json
         FROM asset_members WHERE parent_asset_id = ?1 ORDER BY sort_order ASC, id ASC",
    )?;
    let rows = stmt.query_map(params![parent_asset_id], map_asset_member_row)?;
    Ok(rows.collect::<Result<Vec<_>, _>>()?)
}

fn require_str(obj: &serde_json::Map<String, Value>, keys: &[&str]) -> StoreResult<String> {
    for k in keys {
        if let Some(s) = obj
            .get(*k)
            .and_then(|v| v.as_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            return Ok(s.to_string());
        }
    }
    Err(StoreError::InvalidArgument(format!(
        "missing required string field (one of: {})",
        keys.join(", ")
    )))
}

fn extract_id_list(obj: &serde_json::Map<String, Value>, keys: &[&str]) -> Vec<String> {
    for k in keys {
        match obj.get(*k) {
            Some(Value::Array(arr)) => {
                return arr
                    .iter()
                    .filter_map(|v| v.as_str().map(str::trim).filter(|s| !s.is_empty()).map(str::to_string))
                    .collect();
            }
            Some(Value::String(s)) => {
                let t = s.trim();
                if !t.is_empty() {
                    return vec![t.to_string()];
                }
            }
            _ => {}
        }
    }
    Vec::new()
}

fn sanitize_relative_asset_path(raw: &str) -> StoreResult<String> {
    let clean_slashes = raw.trim().replace('\\', "/");
    let mut parts: Vec<String> = Vec::new();
    for comp in Path::new(&clean_slashes).components() {
        match comp {
            Component::CurDir => {}
            Component::Normal(seg) => {
                let s = seg.to_string_lossy();
                if !s.is_empty() {
                    parts.push(s.into_owned());
                }
            }
            Component::ParentDir | Component::RootDir | Component::Prefix(_) => {
                return Err(StoreError::InvalidArgument(format!(
                    "invalid relative asset path: {raw}"
                )));
            }
        }
    }
    if parts.is_empty() {
        return Err(StoreError::InvalidArgument(format!(
            "empty relative asset path: {raw}"
        )));
    }
    Ok(parts.join("/"))
}

fn resolve_asset_base_dir_in_tx(
    tx: &Transaction<'_>,
    mode: StoreMode,
    root_dir: &Path,
    root_id: &str,
) -> StoreResult<PathBuf> {
    if mode == StoreMode::Managed || root_id == "managed" {
        return Ok(root_dir.join("media"));
    }
    let abs: Option<String> = tx
        .query_row(
            "SELECT abs_path FROM in_place_roots WHERE root_id = ?1",
            params![root_id],
            |r| r.get(0),
        )
        .optional()?;
    Ok(abs.map(PathBuf::from).unwrap_or_else(|| root_dir.to_path_buf()))
}

fn gen_unique_folder_id(used: &HashSet<String>) -> String {
    use rand::Rng;
    const ALPHABET: &[u8] = b"0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    let mut rng = rand::thread_rng();
    loop {
        let mut s = String::with_capacity(13);
        for _ in 0..13 {
            s.push(ALPHABET[rng.gen_range(0..ALPHABET.len())] as char);
        }
        if !used.contains(&s) {
            return s;
        }
    }
}

/// Topologically sort folders so parents always precede their children in the returned Vec.
pub fn topo_sort_folders(folders: Vec<FolderRow>) -> Vec<FolderRow> {
    let mut remaining: HashMap<String, FolderRow> = folders
        .into_iter()
        .map(|f| (f.id.clone(), f))
        .collect();
    let mut out = Vec::with_capacity(remaining.len());
    let mut placed: HashSet<String> = HashSet::new();

    while !remaining.is_empty() {
        let mut ready: Vec<String> = remaining
            .iter()
            .filter(|(_, f)| {
                f.parent_id
                    .as_ref()
                    .is_none_or(|pid| !remaining.contains_key(pid) || placed.contains(pid))
            })
            .map(|(id, _)| id.clone())
            .collect();
        ready.sort();
        if ready.is_empty() {
            // Cycle safety fallback
            let mut rest: Vec<String> = remaining.keys().cloned().collect();
            rest.sort();
            ready = rest;
        }
        for id in ready {
            if let Some(row) = remaining.remove(&id) {
                placed.insert(id);
                out.push(row);
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::read::{MoodboardNodeRow, propagate_folder_privacy};
    use crate::{managed_media_rel_path, probe_library, LibraryKind, StoreMode};
    use std::path::PathBuf;
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEST_SEQ: AtomicU64 = AtomicU64::new(1);

    fn temp_dir(tag: &str) -> PathBuf {
        let n = TEST_SEQ.fetch_add(1, Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "trove_store_test_{}_{}_{}",
            tag,
            std::process::id(),
            n
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn make_asset(id: &str, name: &str, ext: &str, ts: i64) -> AssetRow {
        AssetRow {
            id: id.to_string(),
            root_id: "managed".to_string(),
            rel_path: managed_media_rel_path(id, name, ext),
            fs_dev: None,
            fs_ino: None,
            content_prefix_sha1: None,
            content_sha256: None,
            name: name.to_string(),
            ext: ext.to_string(),
            mime: Some("image/png".to_string()),
            width: Some(1920.0),
            height: Some(1080.0),
            size_bytes: 123_456,
            duration_sec: None,
            btime_ms: ts,
            mtime_ms: ts,
            file_mtime_ns: 0,
            star: 0,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: String::new(),
            dominant_rgb: Some(0x00112233),
            palettes_json: Some(r#"[{"color":[17,34,51],"ratio":100}]"#.to_string()),
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        }
    }

    fn make_folder(id: &str, parent_id: Option<&str>, name: &str) -> FolderCreate {
        FolderCreate {
            id: id.to_string(),
            parent_id: parent_id.map(str::to_string),
            name: name.to_string(),
            description: String::new(),
            icon: String::new(),
            icon_color: String::new(),
            source: "virtual".to_string(),
            fs_rel_dir: None,
            sort_order: 0,
            order_by: "GLOBAL".to_string(),
            sort_increase: true,
            ai_indexing_allowed: true,
            mcp_visible: true,
            cloud_ai_allowed: false,
            blueprint_json: None,
            extra_json: None,
        }
    }

    #[test]
    fn create_open_managed_pragmas_no_fts_and_probe() {
        let base = temp_dir("create_managed");
        let lib_path = base.join("Studio.trovelib");

        let store = Store::create_managed(&lib_path, "Studio").unwrap();
        assert_eq!(store.mode(), StoreMode::Managed);
        assert!(store.library_id().starts_with("trv_"));
        assert_eq!(store.library_id().len(), 36);
        assert!(lib_path.join("manifest.json").is_file());
        assert!(lib_path.join("catalog.sqlite").is_file());
        assert!(lib_path.join("media").is_dir());
        assert!(lib_path.join("attachments").is_dir());
        assert!(lib_path.join(".stignore").is_file());

        // Verify mandatory PRAGMAs
        let jm: String = store
            .conn()
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        let sync: i64 = store
            .conn()
            .query_row("PRAGMA synchronous", [], |r| r.get(0))
            .unwrap();
        let fullfsync: i64 = store
            .conn()
            .query_row("PRAGMA fullfsync", [], |r| r.get(0))
            .unwrap();
        let ckpt_fullfsync: i64 = store
            .conn()
            .query_row("PRAGMA checkpoint_fullfsync", [], |r| r.get(0))
            .unwrap();
        let busy: i64 = store
            .conn()
            .query_row("PRAGMA busy_timeout", [], |r| r.get(0))
            .unwrap();
        let fk: i64 = store
            .conn()
            .query_row("PRAGMA foreign_keys", [], |r| r.get(0))
            .unwrap();
        let uv: i32 = store
            .conn()
            .query_row("PRAGMA user_version", [], |r| r.get(0))
            .unwrap();

        assert_eq!(jm.to_ascii_lowercase(), "wal");
        assert_eq!(sync, 1); // NORMAL
        assert_eq!(fullfsync, 0); // OFF
        assert_eq!(ckpt_fullfsync, 0); // OFF
        assert_eq!(busy, 5000);
        assert_eq!(fk, 1);
        assert_eq!(uv, crate::SCHEMA_VERSION);

        // Hard rule: M1-M3 MUST NOT create `fts_assets` virtual table!
        let fts_count: i64 = store
            .conn()
            .query_row(
                "SELECT COUNT(*) FROM sqlite_master WHERE name = 'fts_assets'",
                [],
                |r| r.get(0),
            )
            .unwrap();
        assert_eq!(fts_count, 0, "fts_assets must not exist in M1-M3");

        let lib_id = store.library_id().to_string();
        drop(store);

        // Reopen and verify library_id + probe_library
        let reopened = Store::open_managed(&lib_path).unwrap();
        assert_eq!(reopened.library_id(), lib_id);
        assert_eq!(reopened.name(), "Studio");

        let probe = probe_library(&lib_path, None);
        assert_eq!(probe.library_kind, LibraryKind::TroveManaged);
        assert_eq!(probe.library_id.as_deref(), Some(lib_id.as_str()));
        assert_eq!(probe.name.as_deref(), Some("Studio"));
        assert!(!probe.has_sync_conflict);

        // Probe Eagle legacy & plain dir
        let eagle_dir = base.join("Old.library");
        fs::create_dir_all(eagle_dir.join("images")).unwrap();
        fs::write(eagle_dir.join("metadata.json"), r#"{"name":"Legacy"}"#).unwrap();
        let eagle_probe = probe_library(&eagle_dir, None);
        assert_eq!(eagle_probe.library_kind, LibraryKind::EagleLegacy);
        assert_eq!(eagle_probe.name.as_deref(), Some("Legacy"));

        let plain = base.join("PlainFolder");
        fs::create_dir_all(&plain).unwrap();
        let plain_probe = probe_library(&plain, None);
        assert_eq!(plain_probe.library_kind, LibraryKind::PlainDir);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn batch_write_500_assets_and_undo_redo_roundtrip() {
        let base = temp_dir("batch_500");
        let lib_path = base.join("Batch.trovelib");
        let mut store = Store::create_managed(&lib_path, "Batch").unwrap();

        // Create a folder first
        store
            .create_folders_batch(&[make_folder("fld_1", None, "Imports")], "创建文件夹")
            .unwrap();

        // Batch upsert 500 assets in one transaction
        let mut items = Vec::with_capacity(500);
        for i in 0..500 {
            let id = format!("AST_{i:04}");
            let mut a = make_asset(&id, &format!("shot_{i}"), "png", 1_700_000_000_000 + i);
            a.star = (i % 6) as i64;
            items.push(AssetUpsert {
                asset: a,
                folder_ids: vec!["fld_1".to_string()],
                tags: vec!["batch".to_string(), format!("g{}", i % 5)],
                shadow_tags: if i % 10 == 0 {
                    vec!["auto_shadow".to_string()]
                } else {
                    Vec::new()
                },
                exif: Some(AssetExifRow {
                    asset_id: id.clone(),
                    camera: Some("Sony ILCE-7M4".to_string()),
                    lens: Some("FE 35mm F1.4 GM".to_string()),
                    iso: Some(400.0),
                    aperture: Some(1.4),
                    focal_length: Some(35.0),
                    shutter_sec: Some(0.004),
                    taken_at_ms: Some(1_700_000_000_000),
                    orientation: Some(1),
                    color_space: Some("sRGB".to_string()),
                    gps_lat: None,
                    gps_lon: None,
                    raw_exif_json: None,
                }),
                ai_meta: None,
                ocr: None,
                person_ids: Vec::new(),
            });
        }
        let ins_rep = store.upsert_assets_batch(&items, "导入 500 个素材").unwrap();
        assert_eq!(ins_rep.touched_asset_ids.len(), 500);
        assert!(ins_rep.history.can_undo);
        assert!(!ins_rep.history.can_redo);
        assert_eq!(ins_rep.history.undo_label.as_deref(), Some("导入 500 个素材"));

        let proj = store.load_projection().unwrap();
        assert_eq!(proj.assets.len(), 500);
        assert_eq!(proj.asset_exif.len(), 500);
        assert_eq!(proj.asset_shadow_tags.len(), 50);

        // Batch update 500 assets (star=5, triage=1)
        let patches: Vec<AssetPatch> = (0..500)
            .map(|i| AssetPatch {
                asset_id: format!("AST_{i:04}"),
                star: Some(5),
                triage: Some(1),
                annotation: Some("selected".to_string()),
                ..Default::default()
            })
            .collect();
        let upd_rep = store.update_assets_batch(&patches, "批量精选 500 条").unwrap();
        assert_eq!(upd_rep.touched_asset_ids.len(), 500);

        let proj2 = store.load_projection().unwrap();
        assert!(proj2.assets.iter().all(|a| a.star == 5 && a.triage == 1 && a.annotation == "selected"));

        // Undo batch update -> restores original stars & triage=0
        let u1 = store.undo().unwrap();
        assert!(u1.performed);
        assert_eq!(u1.touched_asset_ids.len(), 500);
        assert!(u1.history.can_undo);
        assert!(u1.history.can_redo);
        assert_eq!(u1.history.redo_label.as_deref(), Some("批量精选 500 条"));

        let proj_after_u1 = store.load_projection().unwrap();
        assert!(proj_after_u1.assets.iter().all(|a| a.triage == 0 && a.annotation.is_empty()));
        assert!(proj_after_u1.assets.iter().any(|a| a.star == 0));

        // Redo batch update -> restores star=5, triage=1
        let r1 = store.redo().unwrap();
        assert!(r1.performed);
        assert_eq!(r1.touched_asset_ids.len(), 500);
        assert!(!r1.history.can_redo);
        let proj_after_r1 = store.load_projection().unwrap();
        assert!(proj_after_r1.assets.iter().all(|a| a.star == 5 && a.triage == 1));

        // Undo twice (back to 0 assets), then redo once (back to 500 assets), then new edit clears redo branch
        store.undo().unwrap(); // undo update
        store.undo().unwrap(); // undo insert 500
        assert_eq!(store.load_projection().unwrap().assets.len(), 0);
        store.redo().unwrap(); // redo insert 500
        assert_eq!(store.load_projection().unwrap().assets.len(), 500);
        assert!(store.history_state().unwrap().can_redo);

        // New edit truncates redo branch
        let p_one = vec![AssetPatch {
            asset_id: "AST_0000".to_string(),
            star: Some(4),
            ..Default::default()
        }];
        let branch_rep = store.update_assets_batch(&p_one, "修改单条评分").unwrap();
        assert!(!branch_rep.history.can_redo);
        assert_eq!(branch_rep.history.undo_label.as_deref(), Some("修改单条评分"));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn folder_privacy_inheritance_and_folder_delete_undo_redo() {
        let base = temp_dir("privacy_folders");
        let lib_path = base.join("Privacy.trovelib");
        let mut store = Store::create_managed(&lib_path, "Privacy").unwrap();

        store
            .create_folders_batch(
                &[
                    make_folder("f_root", None, "Client NDA"),
                    make_folder("f_child", Some("f_root"), "Concepts"),
                    make_folder("f_grand", Some("f_child"), "Final"),
                ],
                "创建层级目录",
            )
            .unwrap();

        store
            .upsert_assets_batch(
                &[AssetUpsert {
                    asset: make_asset("A1", "secret", "png", 1000),
                    folder_ids: vec!["f_grand".to_string()],
                    tags: vec!["nda".to_string()],
                    shadow_tags: Vec::new(),
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: Vec::new(),
                }],
                "导入",
            )
            .unwrap();

        // Restrict root folder privacy -> must propagate fail-closed to child & grandchild
        store
            .set_folder_privacy(
                "f_root",
                FolderPrivacyUpdate {
                    ai_indexing_allowed: false,
                    mcp_visible: false,
                    cloud_ai_allowed: false,
                },
                "设为隐私文件夹",
            )
            .unwrap();

        let eff = store.compute_effective_folder_privacy().unwrap();
        assert!(!eff["f_root"].ai_indexing_allowed);
        assert!(!eff["f_root"].mcp_visible);
        assert!(!eff["f_child"].ai_indexing_allowed);
        assert!(!eff["f_child"].mcp_visible);
        assert!(!eff["f_grand"].ai_indexing_allowed);
        assert!(!eff["f_grand"].mcp_visible);

        // Undo privacy change
        store.undo().unwrap();
        let eff_after_undo = store.compute_effective_folder_privacy().unwrap();
        assert!(eff_after_undo["f_grand"].ai_indexing_allowed);
        assert!(eff_after_undo["f_grand"].mcp_visible);

        // Redo privacy change
        store.redo().unwrap();
        let eff_after_redo = store.compute_effective_folder_privacy().unwrap();
        assert!(!eff_after_redo["f_grand"].mcp_visible);

        // Also check pure helper
        let proj = store.load_projection().unwrap();
        assert_eq!(propagate_folder_privacy(&proj.folders), eff_after_redo);

        // Delete middle + grandchild folders, verify asset_folders & hierarchy restore on Undo!
        store
            .delete_folders(&["f_child".to_string(), "f_grand".to_string()], "删除子目录")
            .unwrap();
        let p_del = store.load_projection().unwrap();
        assert_eq!(p_del.folders.len(), 1);
        assert!(p_del.asset_folders.get("A1").is_none());

        store.undo().unwrap();
        let p_restored = store.load_projection().unwrap();
        assert_eq!(p_restored.folders.len(), 3);
        assert_eq!(
            p_restored.asset_folders.get("A1").unwrap(),
            &vec!["f_grand".to_string()]
        );

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn workflow_crud_tags_fs_move_checkpoint_and_sync_safe() {
        let base = temp_dir("workflow_all");
        let lib_path = base.join("Full.trovelib");
        let mut store = Store::create_managed(&lib_path, "Full").unwrap();

        store
            .create_folders_batch(&[make_folder("F1", None, "Board")], "建夹")
            .unwrap();
        let a1 = make_asset("A1", "hero", "png", 1000);
        let a2 = make_asset("A2", "alt", "png", 1001);
        // Create real backing file for A1 so we can test FsMove Undo/Redo!
        let a1_file = lib_path.join("media").join(&a1.rel_path);
        fs::create_dir_all(a1_file.parent().unwrap()).unwrap();
        fs::write(&a1_file, b"png-bytes").unwrap();

        store
            .upsert_assets_batch(
                &[
                    AssetUpsert {
                        asset: a1.clone(),
                        folder_ids: vec!["F1".to_string()],
                        tags: vec!["UI".to_string()],
                        shadow_tags: Vec::new(),
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: Vec::new(),
                    },
                    AssetUpsert {
                        asset: a2,
                        folder_ids: vec!["F1".to_string()],
                        tags: vec!["UX".to_string()],
                        shadow_tags: Vec::new(),
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: Vec::new(),
                    },
                ],
                "导入两条",
            )
            .unwrap();

        // 1. Tag mutations: rename + star + undo/redo
        store
            .mutate_tags(
                &TagMutation::RenameTag {
                    from: "UI".to_string(),
                    to: "Interface".to_string(),
                },
                "重命名标签",
            )
            .unwrap();
        let p = store.load_projection().unwrap();
        assert_eq!(p.asset_tags["A1"], vec!["Interface".to_string()]);
        store.undo().unwrap();
        assert_eq!(store.load_projection().unwrap().asset_tags["A1"], vec!["UI".to_string()]);
        store.redo().unwrap();
        assert_eq!(
            store.load_projection().unwrap().asset_tags["A1"],
            vec!["Interface".to_string()]
        );

        // 2. Workflow CRUD: Stack, TagSynonym, TagParents, ExclusiveGroup, AutoTriageRule, Moodboard, Blueprint, SmartFolder, SavedFilter, TagGroup, AI Meta, OCR
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertStack(StackRow {
                    id: "stk_1".to_string(),
                    name: "Hero Variants".to_string(),
                    lead_asset_id: "A1".to_string(),
                    created_at_ms: 2000,
                    member_ids: vec!["A1".to_string(), "A2".to_string()],
                }),
                "创建叠放",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::SetTagSynonym {
                    alias: "iface".to_string(),
                    canonical: "Interface".to_string(),
                },
                "设同义词",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::SetTagParents {
                    child: "Interface".to_string(),
                    parents: vec!["Design".to_string()],
                },
                "设父标签",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertExclusiveFolderGroup(ExclusiveFolderGroupRow {
                    id: "ex_1".to_string(),
                    name: "Status".to_string(),
                    folder_ids_json: r#"["F1"]"#.to_string(),
                }),
                "设互斥组",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertAutoTriageRule(AutoTriageRuleRow {
                    id: "rule_1".to_string(),
                    name: "HighRes".to_string(),
                    enabled: true,
                    rule_json: r#"{"minWidth":1920}"#.to_string(),
                    sort_order: 0,
                }),
                "设自动规则",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertMoodboard(MoodboardRow {
                    id: "mb_1".to_string(),
                    name: "Vision Board".to_string(),
                    canvas_state_json: Some(r#"{"zoom":1.0}"#.to_string()),
                    updated_at_ms: 3000,
                    nodes: vec![MoodboardNodeRow {
                        id: "n_1".to_string(),
                        board_id: "mb_1".to_string(),
                        asset_id: "A1".to_string(),
                        x: 10.0,
                        y: 20.0,
                        w: 300.0,
                        h: 200.0,
                        z_index: 1,
                        note: "hero".to_string(),
                        rotation: 0.0,
                        locked: false,
                        kind: "asset".to_string(),
                        meta_json: None,
                    }],
                }),
                "保存情绪板",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::SetFolderBlueprint {
                    folder_id: "F1".to_string(),
                    blueprint_json: Some(r#"{"autoStar":4}"#.to_string()),
                },
                "设文件夹蓝图",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertSmartFolder(SmartFolderRow {
                    id: "sf_1".to_string(),
                    parent_id: None,
                    name: "5 Stars".to_string(),
                    icon: String::new(),
                    icon_color: String::new(),
                    description: String::new(),
                    conditions_json: r#"[{"rules":[{"property":"star","method":"equal","value":5}]}]"#.to_string(),
                    sort_order: 0,
                    updated_at_ms: 3001,
                }),
                "新建智能文件夹",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertSavedFilter(SavedFilterRow {
                    id: "flt_1".to_string(),
                    name: "Recent PNG".to_string(),
                    rule_json: r#"{"ext":"png"}"#.to_string(),
                    sort_order: 0,
                    updated_at_ms: 3002,
                }),
                "保存筛选",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertTagGroup(TagGroupRow {
                    id: "tg_1".to_string(),
                    name: "Design System".to_string(),
                    color: Some("#3366ff".to_string()),
                    description: None,
                    sort_order: 0,
                    members_lower: vec!["interface".to_string(), "ux".to_string()],
                }),
                "建标签组",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertAssetAiMeta(AssetAiMetaRow {
                    asset_id: "A1".to_string(),
                    generator: Some("comfyui".to_string()),
                    prompt: "minimalist industrial design".to_string(),
                    negative_prompt: "blur".to_string(),
                    model_name: Some("flux1-dev".to_string()),
                    model_hash: None,
                    sampler: Some("euler".to_string()),
                    scheduler: Some("simple".to_string()),
                    seed: Some("42".to_string()),
                    steps: Some(24),
                    cfg_scale: Some(3.5),
                    loras_json: Some(r#"["lighting_v1"]"#.to_string()),
                    workflow_json: Some(r#"{"nodes":[]}"#.to_string()),
                    raw_params_text: None,
                }),
                "写入 AI 元数据",
            )
            .unwrap();
        store
            .mutate_workflow(
                &WorkflowMutation::UpsertAssetOcr(AssetOcrRow {
                    asset_id: "A1".to_string(),
                    text: "HELLO TROVE".to_string(),
                    empty_stamp: None,
                    lang: Some("en".to_string()),
                    updated_at_ms: 3005,
                }),
                "写入 OCR",
            )
            .unwrap();

        let proj = store.load_projection().unwrap();
        assert_eq!(proj.stacks.len(), 1);
        assert_eq!(proj.stacks[0].member_ids, vec!["A1", "A2"]);
        assert_eq!(proj.tag_synonyms.get("iface").map(String::as_str), Some("Interface"));
        assert_eq!(proj.tag_parents.get("interface").unwrap(), &vec!["Design".to_string()]);
        assert_eq!(proj.exclusive_folder_groups.len(), 1);
        assert_eq!(proj.auto_triage_rules.len(), 1);
        assert_eq!(proj.moodboards.len(), 1);
        assert_eq!(proj.moodboards[0].nodes.len(), 1);
        assert_eq!(proj.smart_folders.len(), 1);
        assert_eq!(proj.saved_filters.len(), 1);
        assert_eq!(proj.tag_groups.len(), 1);
        assert_eq!(proj.asset_ai_meta["A1"].model_name.as_deref(), Some("flux1-dev"));
        assert_eq!(proj.asset_ocr["A1"].text, "HELLO TROVE");
        assert_eq!(
            store.load_asset_ai_meta_full("A1").unwrap().unwrap().workflow_json.as_deref(),
            Some(r#"{"nodes":[]}"#)
        );

        // 3. FsMove + Undo + Redo restores backing file on disk!
        let moved_rel = "00/A1__hero_renamed.png";
        let moved_abs = lib_path.join("media").join(moved_rel);
        store
            .move_asset_file("A1", moved_rel, Some("hero_renamed"), "重命名文件")
            .unwrap();
        assert!(!a1_file.exists());
        assert!(moved_abs.is_file());

        store.undo().unwrap();
        assert!(a1_file.is_file());
        assert!(!moved_abs.exists());

        store.redo().unwrap();
        assert!(!a1_file.exists());
        assert!(moved_abs.is_file());

        // 4. Checkpoint + Sync-Safe mode toggle + snapshot_to
        let ck = store.checkpoint(true).unwrap();
        assert_eq!(ck.busy, 0);

        store.set_sync_safe_mode(true).unwrap();
        assert!(store.is_sync_safe_mode());
        let jm_del: String = store
            .conn()
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        assert_eq!(jm_del.to_ascii_lowercase(), "delete");

        let snap_path = base.join("backup.sqlite");
        store.snapshot_to(&snap_path).unwrap();
        assert!(snap_path.is_file());

        // Reopen honors persisted sync_safe_mode=1
        drop(store);
        let reopened = Store::open_managed(&lib_path).unwrap();
        assert!(reopened.is_sync_safe_mode());
        let jm_reopen: String = reopened
            .conn()
            .query_row("PRAGMA journal_mode", [], |r| r.get(0))
            .unwrap();
        assert_eq!(jm_reopen.to_ascii_lowercase(), "delete");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn open_inplace_writes_zero_files_inside_user_root() {
        let base = temp_dir("inplace_zero_pollution");
        let user_root = base.join("Photos2026");
        fs::create_dir_all(&user_root).unwrap();
        fs::write(user_root.join("IMG_0001.jpg"), b"fake-jpg").unwrap();

        let state_db = base.join("state").join("inplace").join("test_id").join("catalog.sqlite");
        let store = Store::open_inplace(
            &state_db,
            &user_root,
            Some("Photos 2026"),
            Some(&["*.tmp".to_string()]),
            Some("off"),
        )
        .unwrap();

        assert_eq!(store.mode(), StoreMode::InPlace);
        assert!(state_db.is_file());

        // Zero private files written inside user_root!
        let entries: Vec<String> = fs::read_dir(&user_root)
            .unwrap()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        assert_eq!(entries, vec!["IMG_0001.jpg".to_string()]);

        let proj = store.load_projection().unwrap();
        assert_eq!(proj.in_place_roots.len(), 1);
        assert_eq!(proj.in_place_roots[0].xmp_mode, "off");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn phase1_font_families_activation_card_meta_and_reconcile_preview() {
        let base = temp_dir("p1_font_store");
        let lib_path = base.join("Fonts.trovelib");
        let mut store = Store::create_managed(&lib_path, "Fonts").unwrap();

        let mk_font = |id: &str, rel: &str, ext: &str| AssetUpsert {
            asset: AssetRow {
                id: id.into(),
                root_id: "managed".into(),
                rel_path: rel.into(),
                fs_dev: None,
                fs_ino: None,
                content_prefix_sha1: None,
                content_sha256: None,
                name: id.into(),
                ext: ext.into(),
                mime: None,
                width: None,
                height: None,
                size_bytes: 1024,
                duration_sec: None,
                btime_ms: 1000,
                mtime_ms: 1000,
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
            folder_ids: Vec::new(),
            tags: Vec::new(),
            shadow_tags: Vec::new(),
            person_ids: Vec::new(),
            ocr: None,
            exif: None,
            ai_meta: None,
        };
        store
            .upsert_assets_batch(
                &[
                    mk_font("F1", "fonts/Inter-Regular.otf", "otf"),
                    mk_font("F2", "fonts/Inter-Bold.otf", "otf"),
                    mk_font("F3", "mono/JetBrainsMono.ttf", "ttf"),
                ],
                "seed fonts",
            )
            .unwrap();

        let axes_json = r#"[{"tag":"wght","min":100,"default":400,"max":900}]"#;
        for (id, fam, sub, cls, lic, cjk, axes, meta) in [
            ("F1", "Inter", "Regular", "sans", "SIL OFL-1.1", 1i64, axes_json, Some(r#"{"weightClass":400,"isItalic":false}"#)),
            ("F2", "Inter", "Bold", "sans", "SIL OFL-1.1", 1i64, axes_json, Some(r#"{"weightClass":700,"isItalic":false}"#)),
            ("F3", "JetBrains Mono", "Regular", "mono", "Apache-2.0", 0i64, r#"["wght"]"#, None),
        ] {
            store
                .upsert_asset_domain_meta(
                    &AssetDomainMetaRow {
                        asset_id: id.into(),
                        font_family: Some(fam.into()),
                        font_subfamily: Some(sub.into()),
                        font_style_cls: Some(cls.into()),
                        font_license: Some(lic.into()),
                        font_cjk_mask: cjk,
                        font_axes_json: Some(axes.into()),
                        meta_json: meta.map(str::to_string),
                        updated_at_ms: 1000,
                        ..Default::default()
                    },
                    "seed dm",
                )
                .unwrap();
        }

        // Preview reconcile detects 1 FontFamily bundle in "fonts" without mutating DB
        let targets = store.collect_reconcile_targets(None, None).unwrap();
        assert_eq!(targets.get("managed").unwrap().len(), 1);
        let hints = store.load_compound_exif_hints("managed").unwrap();
        let planned = store
            .preview_compound_reconcile("managed", targets.get("managed").unwrap(), &hints)
            .unwrap();
        assert_eq!(planned.len(), 1);
        assert_eq!(planned[0].compound_kind, CompoundKind::FontFamily);

        // Execute reconcile
        let rec_rep = store
            .reconcile_compound_dirs("managed", targets.get("managed").unwrap(), &hints)
            .unwrap();
        assert_eq!(rec_rep.bundles_formed, 1);
        assert_eq!(rec_rep.members_absorbed, 1);
        let primary_inter = planned[0].primary_asset_id.clone();

        // Batch card meta inputs returns member_count + member_roles + font_axes_json
        let batch = store
            .batch_load_card_meta_inputs(&[primary_inter.as_str(), "F3"], (1 << 0) | (1 << 4))
            .unwrap();
        let b_inter = batch.get(&primary_inter).unwrap();
        assert_eq!(b_inter.member_count, 2);
        assert!(!b_inter.member_roles.is_empty());
        assert_eq!(
            b_inter.domain_meta.as_ref().unwrap().font_family.as_deref(),
            Some("Inter")
        );
        assert!(b_inter.domain_meta.as_ref().unwrap().font_axes_json.is_some());

        // workflow_mutate_json("font.set_activated") + workflow_get_json("font_families")
        let mut_on = store
            .workflow_mutate_json(
                "font.set_activated",
                &json!({"assetId": primary_inter, "activated": true}).to_string(),
            )
            .unwrap();
        assert_eq!(mut_on.touched_asset_ids, vec![primary_inter.clone()]);

        let ff = store.workflow_get_json("font_families").unwrap();
        assert_eq!(ff["totalFamilies"], json!(2));
        assert_eq!(ff["activatedCount"], json!(1));
        let inter_entry = ff["fontFamilies"]
            .as_array()
            .unwrap()
            .iter()
            .find(|x| x["family"] == "Inter")
            .unwrap();
        assert_eq!(inter_entry["memberCount"], json!(2));
        assert_eq!(inter_entry["isActivated"], json!(true));
        assert_eq!(inter_entry["cjkMask"], json!(1));
        assert_eq!(inter_entry["commercialOk"], json!(true));
        assert_eq!(inter_entry["axes"], json!(["wght"]));

        // load_all_asset_domain_meta & load_asset_deltas_by_ids overlay fontActivated, while load_asset_domain_meta stays raw
        let all_dm = store.load_all_asset_domain_meta().unwrap();
        assert!(all_dm[&primary_inter]
            .meta_json
            .as_deref()
            .unwrap()
            .contains("\"fontActivated\":true"));
        let raw_dm = store.load_asset_domain_meta(&primary_inter).unwrap().unwrap();
        assert!(!raw_dm
            .meta_json
            .as_deref()
            .unwrap_or("")
            .contains("fontActivated"));

        let (deltas, _) = store.load_asset_deltas_by_ids(&[primary_inter.clone()]).unwrap();
        assert!(deltas[0]
            .domain_meta
            .as_ref()
            .unwrap()
            .meta_json
            .as_deref()
            .unwrap()
            .contains("\"fontActivated\":true"));

        // Clear activation -> delta clears fontActivated
        let mut_off = store
            .workflow_mutate_json("font.set_activated", r#"{"clearAll":true}"#)
            .unwrap();
        assert_eq!(mut_off.touched_asset_ids, vec![primary_inter.clone()]);
        let (deltas_off, _) = store.load_asset_deltas_by_ids(&[primary_inter.clone()]).unwrap();
        assert!(!deltas_off[0]
            .domain_meta
            .as_ref()
            .unwrap()
            .meta_json
            .as_deref()
            .unwrap_or("")
            .contains("fontActivated"));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn p0_2_move_refuses_distinct_inode_overwrite_exdev_fallback_and_quarantines_compound_members() {
        let base = temp_dir("p0_2_fs_move_quarantine");
        let lib_dir = base.join("SafeMove.trovelib");
        let mut store = Store::create_managed(&lib_dir, "SafeMove").unwrap();
        let now = now_ms();

        // 1. Seed asset A1 and backing file `01/a.jpg`
        let rel_a = "01/a.jpg";
        let rel_b = "01/b.jpg";
        let abs_a = lib_dir.join("media").join(rel_a);
        let abs_b = lib_dir.join("media").join(rel_b);
        fs::create_dir_all(abs_a.parent().unwrap()).unwrap();
        fs::write(&abs_a, b"ORIGINAL_A").unwrap();
        store
            .upsert_assets_batch(
                &[AssetUpsert {
                    asset: AssetRow {
                        id: "A1".into(),
                        root_id: "managed".into(),
                        rel_path: rel_a.into(),
                        fs_dev: None,
                        fs_ino: None,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        name: "a".into(),
                        ext: "jpg".into(),
                        mime: Some("image/jpeg".into()),
                        width: Some(100.0),
                        height: Some(100.0),
                        size_bytes: 10,
                        duration_sec: None,
                        btime_ms: now,
                        mtime_ms: now,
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
                "seed A1",
            )
            .unwrap();

        // Move A1 from a.jpg -> b.jpg
        store.move_asset_file("A1", rel_b, Some("b"), "rename a->b").unwrap();
        assert!(!abs_a.exists());
        assert_eq!(fs::read(&abs_b).unwrap(), b"ORIGINAL_A");

        // Create a distinct new file at a.jpg -> Undo MUST refuse to overwrite it!
        fs::write(&abs_a, b"BRAND_NEW_A_MUST_SURVIVE").unwrap();
        let undo_err = store.undo().expect_err("undo must refuse overwriting distinct-inode a.jpg");
        assert!(
            undo_err.to_string().contains("refusing to overwrite")
                || undo_err.to_string().contains("AlreadyExists"),
            "unexpected error: {undo_err}"
        );
        assert_eq!(fs::read(&abs_a).unwrap(), b"BRAND_NEW_A_MUST_SURVIVE");
        assert_eq!(fs::read(&abs_b).unwrap(), b"ORIGINAL_A");

        // move_asset_file & move_assets_batch also refuse overwriting distinct-inode targets
        let mv_err = store
            .move_asset_file("A1", rel_a, Some("a"), "overwrite attempt")
            .expect_err("move_asset_file must refuse overwriting existing distinct target");
        assert!(mv_err.to_string().contains("refusing to overwrite"));
        let batch_err = store
            .move_assets_batch(
                &[("A1".to_string(), rel_a.to_string(), "a".to_string())],
                "batch overwrite attempt",
            )
            .expect_err("move_assets_batch must refuse overwriting existing distinct target");
        assert!(batch_err.to_string().contains("refusing to overwrite"));
        assert_eq!(fs::read(&abs_a).unwrap(), b"BRAND_NEW_A_MUST_SURVIVE");

        // Remove the blocker file -> Undo now succeeds cleanly
        fs::remove_file(&abs_a).unwrap();
        store.undo().unwrap();
        assert_eq!(fs::read(&abs_a).unwrap(), b"ORIGINAL_A");
        assert!(!abs_b.exists());

        // 2. Test EXDEV fallback (`copy_fsync_remove_no_overwrite`) directly
        let ex_src = base.join("exdev_src.bin");
        let ex_dst = base.join("exdev_dst.bin");
        fs::write(&ex_src, b"CROSS_DEVICE_PAYLOAD").unwrap();
        crate::copy_fsync_remove_no_overwrite(&ex_src, &ex_dst).unwrap();
        assert!(!ex_src.exists());
        assert_eq!(fs::read(&ex_dst).unwrap(), b"CROSS_DEVICE_PAYLOAD");
        // Refuses overwriting existing distinct destination
        fs::write(&ex_src, b"NEW_SRC").unwrap();
        assert!(crate::copy_fsync_remove_no_overwrite(&ex_src, &ex_dst).is_err());
        assert_eq!(fs::read(&ex_dst).unwrap(), b"CROSS_DEVICE_PAYLOAD");

        // 3. Test tampered undo_log FsMove outside library/quarantine roots is rejected fail-closed
        let outside_src = base.join("outside_secret.txt");
        let outside_dst = base.join("outside_stolen.txt");
        fs::write(&outside_src, b"DO_NOT_MOVE").unwrap();
        let bad_ops = serde_json::to_string(&vec![UndoOp::FsMove {
            from_path: outside_src.to_string_lossy().into_owned(),
            to_path: outside_dst.to_string_lossy().into_owned(),
        }])
        .unwrap();
        let cur_seq: i64 = store
            .conn()
            .query_row("SELECT COALESCE(MAX(seq), 0) FROM undo_log", [], |r| r.get(0))
            .unwrap();
        let next_seq = cur_seq + 10;
        store
            .conn()
            .execute(
                "INSERT INTO undo_log (seq, op, label, created_at_ms, undo_ops_json, redo_ops_json, fs_state)
                 VALUES (?1, 'evil', 'evil', ?2, ?3, '[]', 'committed')",
                params![next_seq, now, bad_ops],
            )
            .unwrap();
        store
            .conn()
            .execute(
                "INSERT INTO library_meta (key, value) VALUES ('undo_cursor', ?1)
                 ON CONFLICT(key) DO UPDATE SET value = excluded.value",
                params![next_seq.to_string()],
            )
            .unwrap();
        let esc_err = store
            .undo()
            .expect_err("undo FsMove escaping library/quarantine roots must fail closed");
        assert!(esc_err.to_string().contains("escapes allowed"), "got: {esc_err}");
        assert!(outside_src.exists());
        assert!(!outside_dst.exists());
        // Clean up tampered undo row so subsequent tests stay clean
        store
            .conn()
            .execute("DELETE FROM undo_log WHERE seq = ?1", params![next_seq])
            .unwrap();
        store
            .conn()
            .execute(
                "UPDATE library_meta SET value = ?1 WHERE key = 'undo_cursor'",
                params![cur_seq.to_string()],
            )
            .unwrap();

        // 4. Compound asset quarantine moves BOTH primary and companion files & Undo restores both!
        let cmp_prim_rel = "02/shot.jpg";
        let cmp_raw_rel = "02/shot.cr3";
        let cmp_prim_abs = lib_dir.join("media").join(cmp_prim_rel);
        let cmp_raw_abs = lib_dir.join("media").join(cmp_raw_rel);
        fs::create_dir_all(cmp_prim_abs.parent().unwrap()).unwrap();
        fs::write(&cmp_prim_abs, b"JPG_PRIMARY").unwrap();
        fs::write(&cmp_raw_abs, b"CR3_COMPANION").unwrap();

        store
            .upsert_assets_batch(
                &[
                    AssetUpsert {
                        asset: AssetRow {
                            id: "C1".into(),
                            root_id: "managed".into(),
                            rel_path: cmp_prim_rel.into(),
                            fs_dev: None,
                            fs_ino: None,
                            content_prefix_sha1: None,
                            content_sha256: None,
                            name: "shot".into(),
                            ext: "jpg".into(),
                            mime: Some("image/jpeg".into()),
                            width: Some(800.0),
                            height: Some(600.0),
                            size_bytes: 11,
                            duration_sec: None,
                            btime_ms: now,
                            mtime_ms: now,
                            file_mtime_ns: 0,
                            star: 3,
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
                    },
                    AssetUpsert {
                        asset: AssetRow {
                            id: "C2".into(),
                            root_id: "managed".into(),
                            rel_path: cmp_raw_rel.into(),
                            fs_dev: None,
                            fs_ino: None,
                            content_prefix_sha1: None,
                            content_sha256: None,
                            name: "shot_raw".into(),
                            ext: "cr3".into(),
                            mime: None,
                            width: Some(800.0),
                            height: Some(600.0),
                            size_bytes: 13,
                            duration_sec: None,
                            btime_ms: now,
                            mtime_ms: now,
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
                    },
                ],
                "seed C1 C2",
            )
            .unwrap();
        store
            .group_compound_assets("C1", &["C2".to_string()], CompoundKind::RawJpgPair, None, "group")
            .unwrap();

        let qdir = base.join("quarantine_batch");
        let (removed, _) = store
            .quarantine_delete_assets(&["C1".to_string()], &qdir, "empty trash")
            .unwrap();
        assert_eq!(removed, vec!["C1"]);
        assert!(!cmp_prim_abs.exists(), "primary media must be quarantined");
        assert!(!cmp_raw_abs.exists(), "companion member media must ALSO be quarantined");

        // Undo restores BOTH files and BOTH asset_members rows!
        store.undo().unwrap();
        assert_eq!(fs::read(&cmp_prim_abs).unwrap(), b"JPG_PRIMARY");
        assert_eq!(fs::read(&cmp_raw_abs).unwrap(), b"CR3_COMPANION");
        let restored_agg = store.load_asset_aggregate_by_id("C1").unwrap().unwrap();
        assert_eq!(restored_agg.members.len(), 2);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn p1_3_undo_delete_and_group_compound_preserve_v2_v3_and_flatten_members() {
        let base = temp_dir("p1_3_undo_v2_v3");
        let lib_dir = base.join("UndoV3.trovelib");
        let mut store = Store::create_managed(&lib_dir, "UndoV3").unwrap();
        let now = now_ms();

        // Create target peer asset P_LINK for asset_links FK + rich asset V1 + virtual asset VIRT1
        let make_row = |id: &str, rel: &str, ext: &str| AssetRow {
            id: id.into(),
            root_id: "managed".into(),
            rel_path: rel.into(),
            fs_dev: Some(11),
            fs_ino: Some(22),
            content_prefix_sha1: Some(vec![1, 2, 3, 4]),
            content_sha256: Some(vec![5, 6, 7, 8]),
            name: id.into(),
            ext: ext.into(),
            mime: None,
            width: Some(1920.0),
            height: Some(1080.0),
            size_bytes: 1234,
            duration_sec: Some(12.5),
            btime_ms: now,
            mtime_ms: now,
            file_mtime_ns: 99,
            star: 4,
            triage: 1,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url: String::new(),
            annotation: "rich".into(),
            dominant_rgb: None,
            palettes_json: None,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        };
        store
            .upsert_assets_batch(
                &[
                    AssetUpsert {
                        asset: make_row("P_LINK", "01/peer.png", "png"),
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                    AssetUpsert {
                        asset: make_row("RICH1", "01/rich.mp4", "mp4"),
                        folder_ids: vec![],
                        tags: vec!["hero".into()],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                ],
                "seed",
            )
            .unwrap();

        // Populate v2 cols, v3 cols, and ALL 9 cascaded child tables on RICH1
        {
            let c = store.conn();
            c.execute(
                "UPDATE assets SET rotation_deg = 90, focal_x = 0.25, focal_y = 0.75,
                    media_flags = 7, frame_count = 24, raw_preview_offset = 128,
                    raw_preview_len = 4096, color_profile = 'Display P3', xmp_mtime_ns = 777,
                    domain = 3, representation = 2, subtype = 14, card_grammar = 5,
                    traits = 42, compound_kind = 1, compound_count = 2, bundle_policy = 1
                 WHERE id = 'RICH1'",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_payloads (asset_id, payload_kind, schema_version, mime, body_text, body_json, preview_text, content_sha256, updated_at_ms)
                 VALUES ('RICH1', 'markdown_note', 1, 'text/markdown', '# Hello', '{\"k\":1}', 'Hello', X'AABB', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_members (id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order, ext, size_bytes)
                 VALUES ('m1', 'RICH1', 'managed', '01/rich.mp4', 'primary', 1, 0, 'mp4', 1234),
                        ('m2', 'RICH1', 'managed', '01/rich.srt', 'subtitle', 0, 1, 'srt', 321)",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_quality (asset_id, aesthetic_score, is_utility, blur_score, eyes_closed, sharp_score, updated_at_ms)
                 VALUES ('RICH1', 0.91, 0, 0.05, 0, 0.88, ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_ai_enrichment (asset_id, caption, style, lighting, mood, shadow_tags_json, model_id, updated_at_ms)
                 VALUES ('RICH1', 'cinematic shot', 'noir', 'rim', 'tense', '[\"film\"]', 'vlm-1', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO video_keyframes (asset_id, frame_idx, ts_sec, thumb_rel_path, extra_json)
                 VALUES ('RICH1', 0, 1.5, 'attachments/kf0.jpg', '{\"score\":9}')",
                [],
            )
            .unwrap();
            c.execute(
                "INSERT INTO audio_waveforms (asset_id, peaks, sample_rate, bitrate_kbps, bpm, updated_at_ms)
                 VALUES ('RICH1', X'01020304', 48000, 320, 128.0, ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_domain_meta (asset_id, font_family, audio_bpm, code_lang, updated_at_ms)
                 VALUES ('RICH1', 'Inter', 128.0, 'rust', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_text_content (asset_id, source_kind, chunk_index, ts_start_sec, ts_end_sec, lang, text, updated_at_ms)
                 VALUES ('RICH1', 'transcript', 0, 0.0, 2.5, 'en', 'hello world', ?1)",
                params![now],
            )
            .unwrap();
            c.execute(
                "INSERT INTO asset_links (src_asset_id, dst_asset_id, link_kind, meta_json, created_at_ms)
                 VALUES ('RICH1', 'P_LINK', 'derived_from', '{\"v\":1}', ?1)",
                params![now],
            )
            .unwrap();
        }

        let before = store.load_asset_aggregate_by_id("RICH1").unwrap().unwrap();
        assert_eq!(before.v2_ext.as_ref().unwrap().rotation_deg, 90);
        assert_eq!(before.v3_ext.as_ref().unwrap().domain, 3);
        assert!(before.payload.is_some());
        assert_eq!(before.members.len(), 2);
        assert!(before.quality.is_some());
        assert!(before.ai_enrichment.is_some());
        assert_eq!(before.video_keyframes.len(), 1);
        assert!(before.audio_waveform.is_some());
        assert!(before.domain_meta.is_some());
        assert_eq!(before.text_chunks.len(), 1);
        assert_eq!(before.links.len(), 1);

        // Delete via remove_assets_from_catalog (triggers ON DELETE CASCADE on all 9 tables)
        store
            .remove_assets_from_catalog(&["RICH1".to_string()], "remove RICH1")
            .unwrap();
        assert!(store.load_asset_aggregate_by_id("RICH1").unwrap().is_none());

        // Undo MUST restore 100% of v2/v3 columns and all 9 child tables!
        store.undo().unwrap();
        let after = store.load_asset_aggregate_by_id("RICH1").unwrap().unwrap();
        assert_eq!(after, before, "Undo of DeleteAsset must restore 100% of v2/v3 columns and child tables");

        // Now test group_compound_assets:
        // 1) Set custom v3_ext on G2 and make G2 already compound (with companion G2_COMP).
        // 2) Group G1 + G2 -> must flatten G2's pre-existing companion member AND Undo must restore G2's v3_ext + members!
        store
            .upsert_assets_batch(
                &[
                    AssetUpsert {
                        asset: make_row("G1", "03/g1.jpg", "jpg"),
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                    AssetUpsert {
                        asset: make_row("G2", "03/g2.png", "png"),
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                    AssetUpsert {
                        asset: make_row("G2_SUB", "03/g2_sub.psd", "psd"),
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                ],
                "seed G1 G2 G2_SUB",
            )
            .unwrap();
        store
            .group_compound_assets("G2", &["G2_SUB".to_string()], CompoundKind::CustomBundle, None, "pre-group G2")
            .unwrap();
        store
            .conn()
            .execute("UPDATE assets SET domain = 7, subtype = 33 WHERE id = 'G2'", [])
            .unwrap();
        let g2_before = store.load_asset_aggregate_by_id("G2").unwrap().unwrap();
        assert_eq!(g2_before.members.len(), 2);

        store
            .group_compound_assets("G1", &["G2".to_string()], CompoundKind::CustomBundle, None, "group G1+G2")
            .unwrap();
        let g1_grouped = store.load_asset_aggregate_by_id("G1").unwrap().unwrap();
        assert_eq!(
            g1_grouped.members.len(),
            3,
            "grouping an already-compound input must flatten its pre-existing companion members"
        );
        assert!(g1_grouped.members.iter().any(|m| m.rel_path == "03/g2_sub.psd"));

        // Undo group_compound_assets -> restores G2 with its EXACT v3_ext (domain=7, subtype=33) and its 2 members!
        store.undo().unwrap();
        let g2_after = store.load_asset_aggregate_by_id("G2").unwrap().unwrap();
        assert_eq!(g2_after.v3_ext.as_ref().unwrap().domain, 7);
        assert_eq!(g2_after.v3_ext.as_ref().unwrap().subtype, 33);
        assert_eq!(g2_after.members.len(), 2);

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave2_batch_quality_ai_enrichment_text_chunks_fts5_and_ondemand_reads() {
        let base = temp_dir("w2_store_batch_fts");
        let lib_dir = base.join("W2.trovelib");
        let mut store = Store::create_managed(&lib_dir, "W2").unwrap();

        let a1 = AssetUpsert {
            asset: make_asset("A1", "shot", "jpg", 1_700_000_000_000),
            folder_ids: vec![],
            tags: vec!["portrait".into()],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        let a2 = AssetUpsert {
            asset: make_asset("A2", "clip", "mp4", 1_700_000_001_000),
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        store.upsert_assets_batch(&[a1, a2], "seed").unwrap();
        assert!(store.ensure_fts_index().unwrap());

        let undo_before = store.history_state().unwrap().cursor;

        // 1. asset_quality.batch_upsert (camelCase + snake_case + partial update + unknown ID skip + no undo_log)
        let (rep_q1, extra_q1) = store
            .workflow_mutate_with_result_json(
                "asset_quality.batch_upsert",
                &json!({
                    "items": [
                        { "assetId": "A1", "aestheticScore": 0.88, "isUtility": false, "blurScore": 0.12, "eyesClosed": true, "sharpScore": 0.91 },
                        { "asset_id": "A2", "aesthetic_score": 0.42, "is_utility": true, "blur_score": 0.78, "eyes_closed": false, "sharp_score": 0.19 },
                        { "assetId": "MISSING_ID", "aestheticScore": 0.99 }
                    ]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(extra_q1.unwrap()["upserted"], json!(2));
        assert_eq!(rep_q1.touched_asset_ids, vec!["A1", "A2"]);
        assert_eq!(store.history_state().unwrap().cursor, undo_before);

        // Partial update on A1 preserves aestheticScore & eyesClosed while updating blurScore
        let (_, extra_q2) = store
            .workflow_mutate_with_result_json(
                "asset_quality.batch_upsert",
                &json!({
                    "items": [{ "assetId": "A1", "blurScore": 0.08 }]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(extra_q2.unwrap()["upserted"], json!(1));
        let qmap = store.load_all_asset_quality().unwrap();
        let qa1 = qmap.get("A1").unwrap();
        assert!((qa1.aesthetic_score.unwrap() - 0.88).abs() < 1e-4);
        assert!((qa1.blur_score.unwrap() - 0.08).abs() < 1e-4);
        assert!(qa1.eyes_closed);
        assert!(!qa1.is_utility);
        assert!(qmap.get("A2").unwrap().is_utility);

        // 2. asset_ai_enrichment.batch_upsert syncs asset_tags(is_shadow=1) AND FTS5
        let (rep_ai, extra_ai) = store
            .workflow_mutate_with_result_json(
                "asset_ai_enrichment.batch_upsert",
                &json!({
                    "items": [
                        {
                            "assetId": "A1",
                            "caption": "Cyberpunk neon alley rain reflections",
                            "style": "cinematic_noir",
                            "lighting": "volumetric_rim",
                            "mood": "melancholic",
                            "shadowTags": ["霓虹雨夜", "cyberstreet"],
                            "modelId": "qwen2.5-vl-7b"
                        }
                    ]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(extra_ai.unwrap()["upserted"], json!(1));
        assert_eq!(rep_ai.touched_asset_ids, vec!["A1"]);
        assert_eq!(store.history_state().unwrap().cursor, undo_before);

        let stags = store.load_all_shadow_tags().unwrap();
        assert_eq!(stags.get("A1").unwrap().len(), 2);
        // FTS5 hits VLM caption, style, lighting, mood AND shadow tags!
        assert_eq!(
            store.fts_search_ids(&["volumetric_rim"]).unwrap().unwrap(),
            vec!["A1".to_string()]
        );
        assert_eq!(
            store.fts_search_ids(&["cyberstreet"]).unwrap().unwrap(),
            vec!["A1".to_string()]
        );
        assert_eq!(
            store.fts_search_ids(&["霓虹雨夜"]).unwrap().unwrap(),
            vec!["A1".to_string()]
        );

        // 3. asset_text.replace preserves tsStartSec/tsEndSec + default lang + syncs FTS5
        let (_, extra_txt) = store
            .workflow_mutate_with_result_json(
                "asset_text.replace",
                &json!({
                    "assetId": "A2",
                    "sourceKind": "transcript",
                    "lang": "zh-Hans",
                    "chunks": [
                        { "chunkIndex": 0, "tsStartSec": 1.5, "tsEndSec": 4.25, "text": "大家好欢迎来到调色教程" },
                        { "chunkIndex": 1, "tsStartSec": 5.0, "tsEndSec": 9.5, "text": "cinematic color grading pipeline" }
                    ]
                })
                .to_string(),
            )
            .unwrap();
        assert_eq!(extra_txt.unwrap()["written"], json!(2));
        let chunks = store.load_asset_text_chunks("A2", Some("transcript")).unwrap();
        assert_eq!(chunks.len(), 2);
        assert_eq!(chunks[0].ts_start_sec, Some(1.5));
        assert_eq!(chunks[0].ts_end_sec, Some(4.25));
        assert_eq!(chunks[0].lang.as_deref(), Some("zh-Hans"));
        assert_eq!(
            store.fts_search_ids(&["grading"]).unwrap().unwrap(),
            vec!["A2".to_string()]
        );
        assert!(store
            .workflow_mutate_with_result_json(
                "asset_text.replace",
                &json!({"assetId": "A2", "sourceKind": "invalid_kind", "chunks": []}).to_string()
            )
            .is_err());

        // 4. On-demand video_keyframes:<assetId>
        store
            .workflow_mutate_json(
                "video_keyframes.replace",
                &json!({
                    "assetId": "A2",
                    "frames": [
                        { "frameIdx": 0, "tsSec": 0.5, "thumbRelPath": "kf/0.jpg", "extra": {"shot": 1} },
                        { "frameIdx": 1, "tsSec": 3.25, "thumbRelPath": "kf/1.jpg" }
                    ]
                })
                .to_string(),
            )
            .unwrap();
        let kf_res = store.workflow_get_json("video_keyframes:A2").unwrap();
        assert_eq!(kf_res["assetId"], json!("A2"));
        let frames = kf_res["frames"].as_array().unwrap();
        assert_eq!(frames.len(), 2);
        assert_eq!(frames[0]["tsSec"], json!(0.5));
        assert_eq!(frames[0]["extra"]["shot"], json!(1));
        assert_eq!(frames[1]["frameIdx"], json!(1));

        // 5. On-demand c2pa:<assetId> (with meta_json["c2pa"] and without)
        let c2pa_none = store.workflow_get_json("c2pa:A1").unwrap();
        assert_eq!(c2pa_none["hasC2pa"], json!(false));
        assert_eq!(c2pa_none["verifiedChain"], json!(false));
        assert_eq!(c2pa_none["actions"], json!([]));

        store
            .workflow_mutate_json(
                "domain_meta.upsert",
                &json!({
                    "assetId": "A1",
                    "metaJsonPatch": {
                        "c2pa": {
                            "hasC2pa": true,
                            "issuer": "Leica Camera AG",
                            "digitalSourceType": "camera",
                            "claimGenerator": "Leica M11-P 2.1",
                            "actions": ["c2pa.created"],
                            "signedAt": "2026-05-01T10:20:30Z",
                            "verifiedChain": true
                        }
                    }
                })
                .to_string(),
            )
            .unwrap();
        let c2pa_hit = store.workflow_get_json("c2pa:A1").unwrap();
        assert_eq!(c2pa_hit["assetId"], json!("A1"));
        assert_eq!(c2pa_hit["hasC2pa"], json!(true));
        assert_eq!(c2pa_hit["issuer"], json!("Leica Camera AG"));
        assert_eq!(c2pa_hit["digitalSourceType"], json!("camera"));
        assert_eq!(c2pa_hit["claimGenerator"], json!("Leica M11-P 2.1"));
        assert_eq!(c2pa_hit["actions"], json!(["c2pa.created"]));
        assert_eq!(c2pa_hit["signedAt"], json!("2026-05-01T10:20:30Z"));
        assert_eq!(c2pa_hit["verifiedChain"], json!(true));

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave2_aigc_links_reconcile_models_workflows_prompts_dry_run_and_rev_link_summaries() {
        let base = temp_dir("w2_aigc_links");
        let lib_dir = base.join("Aigc.trovelib");
        let mut store = Store::create_managed(&lib_dir, "Aigc").unwrap();

        let mut model_row = make_asset("MOD1", "flux1_dev_fp8", "safetensors", 1_700_000_000_000);
        model_row.content_sha256 = Some(vec![0xAB, 0xCD, 0xEF, 0x12, 0x34, 0x56, 0x78, 0x90]);

        let lora_row = make_asset("LORA1", "cinematic_v2", "safetensors", 1_700_000_000_100);
        let prompt_file = make_asset("PRM1", "Hero Prompt", "prompt", 1_700_000_000_200);

        let wf_json = r#"{"1":{"class_type":"CheckpointLoaderSimple"},"2":{"class_type":"KSampler"},"3":{"class_type":"VAEDecode"}}"#;
        let gen1 = AssetUpsert {
            asset: make_asset("GEN1", "out1", "png", 1_700_000_000_300),
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: Some(AssetAiMetaRow {
                asset_id: "GEN1".into(),
                generator: Some("ComfyUI".into()),
                prompt: "a futuristic neon cyberpunk samurai standing in rain, ultra detailed 8k".into(),
                negative_prompt: String::new(),
                model_name: Some("checkpoints/flux1_dev_fp8.safetensors".into()),
                model_hash: Some("abcdef1234".into()),
                sampler: Some("euler".into()),
                scheduler: None,
                seed: Some("42".into()),
                steps: Some(28),
                cfg_scale: Some(7.0),
                loras_json: Some(r#"["cinematic_v2:0.75"]"#.into()),
                workflow_json: Some(wf_json.into()),
                raw_params_text: None,
            }),
            ocr: None,
            person_ids: vec![],
        };

        store
            .upsert_assets_batch(
                &[
                    AssetUpsert {
                        asset: model_row,
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                    AssetUpsert {
                        asset: lora_row,
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                    AssetUpsert {
                        asset: prompt_file,
                        folder_ids: vec![],
                        tags: vec![],
                        shadow_tags: vec![],
                        exif: None,
                        ai_meta: None,
                        ocr: None,
                        person_ids: vec![],
                    },
                    gen1,
                ],
                "seed aigc",
            )
            .unwrap();

        // Populate .prompt file text chunk (template with {{var}})
        store
            .workflow_mutate_json(
                "asset_text.replace",
                &json!({
                    "assetId": "PRM1",
                    "sourceKind": "body",
                    "chunks": [{ "chunkIndex": 0, "text": "a futuristic {{style}} samurai standing in rain, ultra detailed 8k" }]
                })
                .to_string(),
            )
            .unwrap();

        // Create a virtual ComfyUI workflow asset with differently formatted JSON
        let (wf_id, _) = store
            .create_virtual_asset(
                VirtualAssetCreate {
                    id: Some("WF1".into()),
                    name: "Flux Studio Graph".into(),
                    ext: Some("json".into()),
                    payload_kind: "comfy_workflow".into(),
                    mime: Some("application/json".into()),
                    body_text: String::new(),
                    body_json: Some(r#"{ "3": { "class_type": "VAEDecode" }, "1": { "class_type": "CheckpointLoaderSimple" }, "2": { "class_type": "KSampler" } }"#.into()),
                    preview_text: Some("Flux Studio".into()),
                    ..Default::default()
                },
                "create workflow",
            )
            .unwrap();
        assert_eq!(wf_id, "WF1");

        // Dry run predicts 4 links: MOD1->GEN1, LORA1->GEN1, WF1->GEN1, PRM1->GEN1
        let (dry_rep, dry_extra) = store
            .workflow_mutate_with_result_json(
                "aigc_links.reconcile",
                &json!({ "dryRun": true }).to_string(),
            )
            .unwrap();
        assert_eq!(dry_extra.unwrap(), json!({ "created": 4, "skipped": 0 }));
        assert!(dry_rep.touched_asset_ids.is_empty());
        assert!(store.load_asset_links("GEN1").unwrap().is_empty());

        // Real run creates all 4 links
        let (real_rep, real_extra) = store
            .workflow_mutate_with_result_json("aigc_links.reconcile", "{}")
            .unwrap();
        assert_eq!(real_extra.unwrap(), json!({ "created": 4, "skipped": 0 }));
        assert!(real_rep.touched_asset_ids.contains(&"GEN1".to_string()));
        assert!(real_rep.touched_asset_ids.contains(&"MOD1".to_string()));

        // Re-running is idempotent: 0 created, 4 skipped
        let (_, again_extra) = store
            .workflow_mutate_with_result_json("aigc_links.reconcile", "{}")
            .unwrap();
        assert_eq!(again_extra.unwrap(), json!({ "created": 0, "skipped": 4 }));

        // Verify rev_link_summaries (add a revision member on GEN1 as well)
        store
            .conn()
            .execute(
                "INSERT INTO asset_members (id, parent_asset_id, root_id, rel_path, role, sort_order, ext, size_bytes)
                 VALUES ('REV1', 'GEN1', 'managed', '04/GEN1__rev1__out1.png', 'revision', 1, 'png', 123)",
                [],
            )
            .unwrap();
        let all_rl = store.load_all_rev_link_summaries().unwrap();
        let g1_rl = all_rl.get("GEN1").unwrap();
        assert_eq!(g1_rl.rev_count, 1);
        assert_eq!(g1_rl.link_count, 4);
        let expect_mask = crate::read::link_kind_to_bit("model_sample")
            | crate::read::link_kind_to_bit("workflow_output")
            | crate::read::link_kind_to_bit("prompt_output");
        assert_eq!(g1_rl.link_kinds_mask, expect_mask);

        let by_ids = store
            .load_rev_link_summaries_by_ids(&["GEN1".into(), "MOD1".into()])
            .unwrap();
        assert_eq!(by_ids.get("GEN1"), Some(g1_rl));
        assert_eq!(by_ids.get("MOD1").unwrap().link_count, 1);

        let _ = fs::remove_dir_all(&base);
    }
}
