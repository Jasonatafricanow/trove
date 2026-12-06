//! Bidirectional library converters & anti-lock-in exporters:
//! - `migrate_inplace_to_trovelib`: One-click archival upgrade from an In-Place folder into a
//!   self-contained `.trovelib` v2 package (zero modification to source folder; full SQLite
//!   metadata + workflow + `STATE_DIR` inheritance).
//! - `export_trovelib_to_directory`: Anti-lock-in export to a clean human-readable folder tree
//!   with optional standard Adobe `.xmp` sidecars.
//! - `export_trovelib_to_eagle`: Anti-lock-in export back to a valid Eagle `.library` directory.

use rusqlite::{params, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::{json, Map, Value};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;
use trove_core::asset::clean_name;
use trove_core::platform::{path_is_inside, same_path, state_dir_default};
use trove_store::xmp::{write_sidecar_for_asset, XmpSidecarData};
use trove_store::{now_ms, sanitize_filename_segment, InPlaceOpenOptions, Store};

use crate::clone_fs::{
    managed_media_rel_path, place_entry, precreate_media_shards, sha256_file, CopyOutcome,
    FileCopyMode,
};
use crate::state_migrate::{
    build_state_clone_plan_for_key, execute_state_clone_plan, rollback_created_state_paths,
};
use crate::{
    staging_path_for, MigrateResult, MigrationError, MigrationOptions, MigrationReport,
    StagingGuard, VerificationCounts,
};

fn unique_dest_file(dir: &Path, stem: &str, ext: &str) -> PathBuf {
    let safe_stem = sanitize_filename_segment(stem, "asset", 0);
    let clean_ext = ext
        .trim()
        .trim_start_matches('.')
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || *c == '_' || *c == '-')
        .collect::<String>();
    let mk_name = |suffix: usize| -> String {
        let base = if suffix == 0 {
            safe_stem.clone()
        } else {
            format!("{safe_stem}-{suffix}")
        };
        if clean_ext.is_empty() {
            base
        } else {
            format!("{base}.{clean_ext}")
        }
    };
    for i in 0..10_000usize {
        let cand = dir.join(mk_name(i));
        if !cand.exists() {
            return cand;
        }
    }
    dir.join(format!("{safe_stem}_{}", now_ms()))
}

// ============================================================================
// 1. In-Place → `.trovelib` One-Click Archival Upgrade
// ============================================================================

/// Upgrade an In-Place folder library into a standalone managed `.trovelib` package.
///
/// Guarantees:
/// - Source folder is strictly read-only (0 bytes modified or created inside `src_inplace_root`).
/// - Preserves 100% of assets, folders (converting `fs` folders to editable `virtual` folders),
///   tags, tag groups, ontology, smart folders, saved filters, EXIF, AI meta, OCR, stacks,
///   moodboards, people, and Schema v2 tables, plus `STATE_DIR` derived caches.
pub fn migrate_inplace_to_trovelib(
    src_inplace_root: &Path,
    dst_trovelib: &Path,
    state_dir: Option<&Path>,
    opts: MigrationOptions,
) -> MigrateResult<MigrationReport> {
    let started = Instant::now();
    if !src_inplace_root.is_dir() {
        return Err(MigrationError::InvalidSource(format!(
            "in-place source directory does not exist: {}",
            src_inplace_root.display()
        )));
    }
    if dst_trovelib.as_os_str().is_empty() {
        return Err(MigrationError::InvalidDestination(
            "destination .trovelib path cannot be empty".into(),
        ));
    }
    if dst_trovelib.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "destination already exists: {}",
            dst_trovelib.display()
        )));
    }
    let staging = staging_path_for(dst_trovelib);
    if staging.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "staging directory already exists: {}",
            staging.display()
        )));
    }
    if same_path(src_inplace_root, dst_trovelib)
        || path_is_inside(dst_trovelib, src_inplace_root)
        || path_is_inside(src_inplace_root, dst_trovelib)
    {
        return Err(MigrationError::InvalidDestination(
            "destination .trovelib cannot overlap with source In-Place directory".into(),
        ));
    }

    let eff_state = state_dir
        .map(Path::to_path_buf)
        .unwrap_or_else(|| state_dir_default(None));

    // Open existing In-Place catalog (or scan on demand without touching user directory)
    let open_opts = InPlaceOpenOptions::default();
    let src_store = Store::open_inplace_in_state_dir(src_inplace_root, &eff_state, &open_opts)?;
    let old_lib_id = src_store.library_id().to_string();
    let lib_name = dst_trovelib
        .file_stem()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| src_store.name())
        .to_string();

    let src_proj = src_store.load_projection()?;
    let src_items = src_proj.assets.len();
    let src_folders = src_proj.folders.len();
    let src_tags = src_proj.tags.len();
    let src_sfs = src_proj.smart_folders.len();
    let src_tgs = src_proj.tag_groups.len();
    let src_svfs = src_proj.saved_filters.len();

    if opts.dry_run {
        let mut total_bytes = 0u64;
        let mut missing_files = 0usize;
        let mut deleted_items = 0usize;
        for a in &src_proj.assets {
            if a.is_deleted {
                deleted_items += 1;
            }
            match src_store.resolve_asset_abs_path(&a.root_id, &a.rel_path) {
                Ok(p) if p.exists() => {
                    total_bytes =
                        total_bytes.saturating_add(fs::metadata(&p).map(|m| m.len()).unwrap_or(0));
                }
                _ => missing_files += 1,
            }
        }
        return Ok(MigrationReport {
            ok: true,
            dry_run: true,
            src_path: src_inplace_root.to_string_lossy().into_owned(),
            dst_path: dst_trovelib.to_string_lossy().into_owned(),
            library_id: "dry_run".into(),
            library_name: lib_name,
            file_mode: opts.file_mode,
            total_items: src_items,
            migrated_items: src_items,
            deleted_items,
            missing_files,
            total_bytes,
            folders_migrated: src_folders,
            tags_migrated: src_tags,
            tag_groups_migrated: src_tgs,
            smart_folders_migrated: src_sfs,
            saved_filters_migrated: src_svfs,
            verification: VerificationCounts {
                source_items: src_items,
                target_items: src_items,
                source_folders: src_folders,
                target_folders: src_folders,
                source_tags: src_tags,
                target_tags: src_tags,
                source_smart_folders: src_sfs,
                target_smart_folders: src_sfs,
                source_tag_groups: src_tgs,
                target_tag_groups: src_tgs,
                source_saved_filters: src_svfs,
                target_saved_filters: src_svfs,
                verified_ok: true,
            },
            elapsed_ms: started.elapsed().as_millis() as u64,
            ..Default::default()
        });
    }

    let mut staging_guard = StagingGuard::new(staging.clone());
    // Use WAL during bulk copy, then switch to Sync-Safe (DELETE) before commit if cloud-synced.
    let mut dst_store = Store::create_managed_with_options(&staging, &lib_name, Some(false))?;
    dst_store.set_wal_autocheckpoint(0)?;
    precreate_media_shards(&staging.join("media"))?;
    let new_lib_id = dst_store.library_id().to_string();

    let mut cloned_files = 0usize;
    let mut hardlinked_files = 0usize;
    let mut copied_files = 0usize;
    let mut missing_files = 0usize;
    let mut deleted_items = 0usize;
    let mut sha256_verified = 0usize;
    let mut total_bytes = 0u64;

    // Place all asset files into 256-bucket `media/<shard2>/` and compute new rel_paths.
    // Virtual assets (`root_id == 'virtual'`) stay virtual with 0 disk copies; `state_attachments/`
    // covers are migrated into `<dst.trovelib>/attachments/`.
    let members_by_parent = src_store.load_all_asset_members_grouped()?;
    let mut new_rel_by_id: HashMap<String, (String, bool, Option<Vec<u8>>)> =
        HashMap::with_capacity(src_items);
    let mut rewritten_thumbs: Vec<(String, String)> = Vec::new();
    let mut member_rel_rewrites: Vec<(String, String, bool)> = Vec::new();
    for asset in &src_proj.assets {
        if asset.is_deleted {
            deleted_items += 1;
        }
        if let Some(ref tr) = asset.thumb_rel_path {
            if let Some(sub) = tr.strip_prefix(trove_store::STATE_ATTACHMENTS_PREFIX) {
                if let Some(src_att) = trove_store::resolve_state_attachment_path(src_store.db_path(), tr) {
                    if src_att.is_file() {
                        let dst_att = staging.join("attachments").join(sub);
                        if let Some(p) = dst_att.parent() {
                            let _ = fs::create_dir_all(p);
                        }
                        if place_entry(&src_att, &dst_att, opts.file_mode).is_ok() {
                            rewritten_thumbs.push((asset.id.clone(), format!("attachments/{sub}")));
                        }
                    }
                }
            }
        }
        if asset.root_id == "virtual" {
            new_rel_by_id.insert(asset.id.clone(), (asset.rel_path.clone(), false, None));
            continue;
        }
        let new_rel = managed_media_rel_path(&asset.id, &asset.name, &asset.ext);
        let src_abs = src_store
            .resolve_asset_abs_path(&asset.root_id, &asset.rel_path)
            .ok();
        let is_missing: bool;
        let mut sha_vec = asset.content_sha256.clone();

        if let Some(ref sp) = src_abs {
            if sp.exists() {
                let dst_media = staging.join("media").join(&new_rel);
                let outcome = place_entry(sp, &dst_media, opts.file_mode)?;
                match outcome {
                    CopyOutcome::Cloned => cloned_files += 1,
                    CopyOutcome::HardLinked => hardlinked_files += 1,
                    CopyOutcome::Copied => copied_files += 1,
                }
                let fsz = fs::metadata(&dst_media).map(|m| m.len()).unwrap_or(0);
                total_bytes = total_bytes.saturating_add(fsz);
                is_missing = false;
                if opts.verify_sha256 && sp.is_file() {
                    let h1 = sha256_file(sp)?;
                    let h2 = sha256_file(&dst_media)?;
                    if h1 != h2 {
                        return Err(MigrationError::VerificationFailed(format!(
                            "SHA-256 mismatch upgrading in-place asset {}",
                            asset.id
                        )));
                    }
                    sha_vec = Some(h1.to_vec());
                    sha256_verified += 1;
                }
            } else {
                is_missing = true;
                missing_files += 1;
            }
        } else {
            is_missing = true;
            missing_files += 1;
        }
        new_rel_by_id.insert(asset.id.clone(), (new_rel.clone(), is_missing, sha_vec));

        // Copy non-primary companion members of Compound assets into `media/<shard2>/`
        if let Some(members) = members_by_parent.get(&asset.id) {
            for mem in members {
                if mem.is_primary {
                    member_rel_rewrites.push((mem.id.clone(), new_rel.clone(), is_missing));
                    continue;
                }
                let m_new_rel = managed_media_rel_path(&mem.id, &mem.role, &mem.ext);
                let m_src = src_store
                    .resolve_asset_abs_path(&mem.root_id, &mem.rel_path)
                    .ok();
                if let Some(ref msp) = m_src {
                    if msp.exists() {
                        let m_dst = staging.join("media").join(&m_new_rel);
                        let _ = place_entry(msp, &m_dst, opts.file_mode);
                        member_rel_rewrites.push((mem.id.clone(), m_new_rel, false));
                        continue;
                    }
                }
                member_rel_rewrites.push((mem.id.clone(), m_new_rel, true));
            }
        }
    }

    // Copy all SQLite tables cleanly in a single ACID transaction using SQLite ATTACH
    let src_db_str = src_store.db_path().to_string_lossy().into_owned();
    let escaped_src = src_db_str.replace('\'', "''");
    // Ensure source WAL is readable cleanly
    let _ = src_store.checkpoint(false);

    dst_store
        .conn()
        .execute_batch(&format!("ATTACH DATABASE '{escaped_src}' AS src_ip;"))?;

    let copy_res: MigrateResult<()> = (|| {
        let tx = dst_store
            .conn_mut()
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        tx.execute_batch("PRAGMA defer_foreign_keys = ON;")?;

        // Provenance metadata
        tx.execute(
            "INSERT INTO library_meta (key, value) VALUES ('upgraded_from_inplace', '1')
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            [],
        )?;
        tx.execute(
            "INSERT INTO library_meta (key, value) VALUES ('upgraded_at_ms', ?1)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![now_ms().to_string()],
        )?;

        // Folders (convert physical `fs` folders -> editable `virtual` folders!)
        tx.execute_batch(
            "INSERT INTO folders (
                id, parent_id, name, description, icon, icon_color, source, fs_rel_dir,
                sort_order, order_by, sort_increase, password_hash, password_tips,
                ai_indexing_allowed, mcp_visible, cloud_ai_allowed, blueprint_json,
                created_at_ms, updated_at_ms, extra_json
             )
             SELECT
                id, parent_id, name, description, icon, icon_color, 'virtual', NULL,
                sort_order, order_by, sort_increase, password_hash, password_tips,
                ai_indexing_allowed, mcp_visible, cloud_ai_allowed, blueprint_json,
                created_at_ms, updated_at_ms, extra_json
             FROM src_ip.folders;",
        )?;

        // Smart folders, saved filters, tags, tag groups
        tx.execute_batch(
            "INSERT INTO smart_folders SELECT * FROM src_ip.smart_folders;
             INSERT INTO saved_filters SELECT * FROM src_ip.saved_filters;
             INSERT INTO tags (id, name, name_lower, is_starred, in_history, color, updated_at_ms)
             SELECT id, name, name_lower, is_starred, in_history, color, updated_at_ms FROM src_ip.tags;
             INSERT INTO tag_groups SELECT * FROM src_ip.tag_groups;
             INSERT INTO tag_group_members SELECT * FROM src_ip.tag_group_members;
             INSERT INTO tag_synonyms SELECT * FROM src_ip.tag_synonyms;
             INSERT INTO tag_parents SELECT * FROM src_ip.tag_parents;
             INSERT INTO exclusive_folder_groups SELECT * FROM src_ip.exclusive_folder_groups;
             INSERT INTO auto_triage_rules SELECT * FROM src_ip.auto_triage_rules;
             INSERT INTO people SELECT * FROM src_ip.people;
             INSERT INTO moodboards SELECT * FROM src_ip.moodboards;",
        )?;

        // Stage rewritten managed `rel_path`s in TEMP tables BEFORE inserting into `assets` and
        // `asset_members` so multi-root In-Place libraries with colliding relative paths across
        // different roots NEVER trigger `UNIQUE(root_id, rel_path)` violations!
        tx.execute_batch(
            "CREATE TEMP TABLE _mig_asset_map (
                id          TEXT PRIMARY KEY,
                new_rel     TEXT NOT NULL,
                new_missing INTEGER NOT NULL,
                new_sha256  BLOB,
                new_thumb   TEXT
             );
             CREATE TEMP TABLE _mig_member_map (
                id          TEXT PRIMARY KEY,
                new_rel     TEXT NOT NULL,
                new_missing INTEGER NOT NULL
             );",
        )?;
        {
            let thumb_by_id: HashMap<&str, &str> = rewritten_thumbs
                .iter()
                .map(|(aid, t)| (aid.as_str(), t.as_str()))
                .collect();
            let mut ins_amap = tx.prepare_cached(
                "INSERT INTO temp._mig_asset_map (id, new_rel, new_missing, new_sha256, new_thumb)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
            )?;
            for (aid, (new_rel, is_miss, sha_opt)) in &new_rel_by_id {
                let thumb_opt = thumb_by_id.get(aid.as_str()).copied();
                ins_amap.execute(params![aid, new_rel, i64::from(*is_miss), sha_opt, thumb_opt])?;
            }
            let mut ins_mmap = tx.prepare_cached(
                "INSERT INTO temp._mig_member_map (id, new_rel, new_missing)
                 VALUES (?1, ?2, ?3)",
            )?;
            for (mid, new_rel, is_miss) in &member_rel_rewrites {
                ins_mmap.execute(params![mid, new_rel, i64::from(*is_miss)])?;
            }
        }

        // Assets (copy base + v2 + v3 columns, directly applying rewritten managed `rel_path`s)
        tx.execute_batch(
            "INSERT INTO assets (
                id, root_id, rel_path, fs_dev, fs_ino, content_prefix_sha1, content_sha256,
                name, ext, mime, width, height, size_bytes, duration_sec, btime_ms, mtime_ms,
                file_mtime_ns, star, triage, is_deleted, deleted_at_ms, is_missing, url,
                annotation, dominant_rgb, palettes_json, thumb_rel_path, thumb_max_dim,
                ai_privacy, extra_json,
                rotation_deg, focal_x, focal_y, media_flags, frame_count,
                raw_preview_offset, raw_preview_len, color_profile, xmp_mtime_ns,
                domain, representation, subtype, card_grammar, traits,
                compound_kind, compound_count, bundle_policy
             )
             SELECT
                a.id, CASE WHEN a.root_id = 'virtual' THEN 'virtual' ELSE 'managed' END,
                COALESCE(m.new_rel, a.rel_path), a.fs_dev, a.fs_ino, a.content_prefix_sha1,
                COALESCE(m.new_sha256, a.content_sha256),
                a.name, a.ext, a.mime, a.width, a.height, a.size_bytes, a.duration_sec,
                a.btime_ms, a.mtime_ms, a.file_mtime_ns, a.star, a.triage, a.is_deleted,
                a.deleted_at_ms, COALESCE(m.new_missing, a.is_missing), a.url, a.annotation,
                a.dominant_rgb, a.palettes_json, COALESCE(m.new_thumb, a.thumb_rel_path),
                a.thumb_max_dim, a.ai_privacy, a.extra_json,
                a.rotation_deg, a.focal_x, a.focal_y, a.media_flags, a.frame_count,
                a.raw_preview_offset, a.raw_preview_len, a.color_profile, a.xmp_mtime_ns,
                a.domain, a.representation, a.subtype, a.card_grammar, a.traits,
                a.compound_kind, a.compound_count, a.bundle_policy
             FROM src_ip.assets a
             LEFT JOIN temp._mig_asset_map m ON m.id = a.id;",
        )?;

        // Asset relations & auxiliary tables (v1 + v2 + v3)
        tx.execute_batch(
            "INSERT INTO asset_folders SELECT * FROM src_ip.asset_folders;
             INSERT INTO asset_tags SELECT * FROM src_ip.asset_tags;
             INSERT INTO asset_exif SELECT * FROM src_ip.asset_exif;
             INSERT INTO asset_ai_meta SELECT * FROM src_ip.asset_ai_meta;
             INSERT INTO asset_ocr SELECT * FROM src_ip.asset_ocr;
             INSERT INTO stacks SELECT * FROM src_ip.stacks;
             INSERT INTO stack_members SELECT * FROM src_ip.stack_members;
             INSERT INTO moodboard_nodes SELECT * FROM src_ip.moodboard_nodes;
             INSERT INTO asset_people SELECT * FROM src_ip.asset_people;
             INSERT INTO asset_quality SELECT * FROM src_ip.asset_quality;
             INSERT INTO asset_ai_enrichment SELECT * FROM src_ip.asset_ai_enrichment;
             INSERT INTO video_keyframes SELECT * FROM src_ip.video_keyframes;
             INSERT INTO dup_ignore_pairs SELECT * FROM src_ip.dup_ignore_pairs;
             INSERT INTO audio_waveforms SELECT * FROM src_ip.audio_waveforms;
             INSERT INTO workflow_kv SELECT * FROM src_ip.workflow_kv;
             INSERT INTO asset_payloads SELECT * FROM src_ip.asset_payloads;
             INSERT INTO asset_domain_meta SELECT * FROM src_ip.asset_domain_meta;
             INSERT INTO asset_text_content SELECT * FROM src_ip.asset_text_content;
             INSERT INTO asset_links SELECT * FROM src_ip.asset_links;
             INSERT INTO bundle_suppressions SELECT * FROM src_ip.bundle_suppressions;
             INSERT INTO asset_members (
                id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order,
                frame_index, weight_value, sub_label, ext, size_bytes, width, height,
                fs_dev, fs_ino, file_mtime_ns, content_prefix_sha1, content_sha256,
                is_missing, meta_json
             )
             SELECT
                am.id, am.parent_asset_id, 'managed', COALESCE(mm.new_rel, am.rel_path),
                am.role, am.is_primary, am.sort_order, am.frame_index, am.weight_value,
                am.sub_label, am.ext, am.size_bytes, am.width, am.height, am.fs_dev, am.fs_ino,
                am.file_mtime_ns, am.content_prefix_sha1, am.content_sha256,
                COALESCE(mm.new_missing, am.is_missing), am.meta_json
             FROM src_ip.asset_members am
             LEFT JOIN temp._mig_member_map mm ON mm.id = am.id;
             DROP TABLE IF EXISTS temp._mig_asset_map;
             DROP TABLE IF EXISTS temp._mig_member_map;",
        )?;

        tx.commit()?;
        Ok(())
    })();

    let _ = dst_store.conn().execute_batch("DETACH DATABASE src_ip;");
    copy_res?;

    // Verify exact parity
    let conn = dst_store.conn();
    let target_items = conn.query_row("SELECT COUNT(*) FROM assets", [], |r| r.get::<_, i64>(0))? as usize;
    let target_folders = conn.query_row("SELECT COUNT(*) FROM folders", [], |r| r.get::<_, i64>(0))? as usize;
    let target_tags = conn.query_row("SELECT COUNT(*) FROM tags", [], |r| r.get::<_, i64>(0))? as usize;
    let target_sfs = conn.query_row("SELECT COUNT(*) FROM smart_folders", [], |r| r.get::<_, i64>(0))? as usize;
    let target_tgs = conn.query_row("SELECT COUNT(*) FROM tag_groups", [], |r| r.get::<_, i64>(0))? as usize;
    let target_svfs = conn.query_row("SELECT COUNT(*) FROM saved_filters", [], |r| r.get::<_, i64>(0))? as usize;
    let exif_probed = conn.query_row("SELECT COUNT(*) FROM asset_exif", [], |r| r.get::<_, i64>(0))? as usize;
    let ai_meta_probed = conn.query_row("SELECT COUNT(*) FROM asset_ai_meta", [], |r| r.get::<_, i64>(0))? as usize;

    let ok = target_items == src_items
        && target_folders == src_folders
        && target_tags == src_tags
        && target_sfs == src_sfs
        && target_tgs == src_tgs
        && target_svfs == src_svfs;
    let verification = VerificationCounts {
        source_items: src_items,
        target_items,
        source_folders: src_folders,
        target_folders,
        source_tags: src_tags,
        target_tags,
        source_smart_folders: src_sfs,
        target_smart_folders: target_sfs,
        source_tag_groups: src_tgs,
        target_tag_groups: target_tgs,
        source_saved_filters: src_svfs,
        target_saved_filters: target_svfs,
        verified_ok: ok,
    };
    if !ok {
        return Err(MigrationError::VerificationFailed(format!(
            "in-place upgrade count mismatch: items {target_items}/{src_items}, folders {target_folders}/{src_folders}, tags {target_tags}/{src_tags}"
        )));
    }
    dst_store.checkpoint(true)?;
    let effective_sync_safe = opts
        .sync_safe_mode
        .unwrap_or_else(|| trove_store::cloud_provider_for_path(dst_trovelib) == Some("icloud"));
    if effective_sync_safe {
        dst_store.set_sync_safe_mode(true)?;
    }
    drop(dst_store);
    drop(src_store);

    // Inherit STATE_DIR derived caches (`semantic`, `facecache`, `vision`, `l0_atlas`, `phash`, `watch-state`)
    let (mut state_report, plan) = build_state_clone_plan_for_key(
        src_inplace_root,
        &old_lib_id,
        &eff_state,
        &new_lib_id,
        opts.migrate_ai_cache,
    );
    let created_state = execute_state_clone_plan(
        &plan,
        &eff_state,
        &new_lib_id,
        opts.file_mode,
        &mut state_report,
    );

    if let Err(e) = fs::rename(&staging, dst_trovelib) {
        rollback_created_state_paths(&created_state);
        return Err(MigrationError::Io(e));
    }
    staging_guard.disarm();

    Ok(MigrationReport {
        ok: true,
        dry_run: false,
        src_path: src_inplace_root.to_string_lossy().into_owned(),
        dst_path: dst_trovelib.to_string_lossy().into_owned(),
        library_id: new_lib_id,
        library_name: lib_name,
        file_mode: opts.file_mode,
        total_items: src_items,
        migrated_items: target_items,
        deleted_items,
        skipped_items: 0,
        corrupt_items: vec![],
        cloned_files,
        hardlinked_files,
        copied_files,
        resumed_items: 0,
        thumb_files_migrated: 0,
        missing_files,
        exif_probed,
        ai_meta_probed,
        sha256_verified,
        total_bytes,
        folders_migrated: target_folders,
        tags_migrated: target_tags,
        tag_groups_migrated: target_tgs,
        smart_folders_migrated: target_sfs,
        saved_filters_migrated: target_svfs,
        state_migration: state_report,
        verification,
        elapsed_ms: started.elapsed().as_millis() as u64,
        warnings: vec![],
    })
}

// ============================================================================
// 2. `.trovelib` → Plain Directory Tree Anti-Lock-In Export (+ Optional `.xmp`)
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DirExportOptions {
    #[serde(default)]
    pub file_mode: FileCopyMode,
    #[serde(default = "default_true_bool")]
    pub write_xmp_sidecars: bool,
    #[serde(default)]
    pub include_deleted: bool,
    #[serde(default)]
    pub dry_run: bool,
}

fn default_true_bool() -> bool {
    true
}

impl Default for DirExportOptions {
    fn default() -> Self {
        Self {
            file_mode: FileCopyMode::CloneFile,
            write_xmp_sidecars: true,
            include_deleted: false,
            dry_run: false,
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct DirExportReport {
    pub ok: bool,
    pub dry_run: bool,
    pub src_path: String,
    pub dst_path: String,
    pub exported_items: usize,
    pub skipped_deleted: usize,
    pub missing_files: usize,
    pub xmp_written: usize,
    pub total_bytes: u64,
    pub elapsed_ms: u64,
}

/// Export a `.trovelib` package into a clean human-readable folder hierarchy with optional
/// standard Adobe `.xmp` sidecars and a `trove-export-manifest.json` index (zero lock-in).
pub fn export_trovelib_to_directory(
    src_trovelib: &Path,
    dst_dir: &Path,
    opts: DirExportOptions,
) -> MigrateResult<DirExportReport> {
    let started = Instant::now();
    if !src_trovelib.is_dir() || !src_trovelib.join("catalog.sqlite").is_file() {
        return Err(MigrationError::InvalidSource(format!(
            "not a valid .trovelib package: {}",
            src_trovelib.display()
        )));
    }
    if dst_dir.as_os_str().is_empty() {
        return Err(MigrationError::InvalidDestination(
            "destination directory cannot be empty".into(),
        ));
    }
    if same_path(src_trovelib, dst_dir) || path_is_inside(dst_dir, src_trovelib) {
        return Err(MigrationError::InvalidDestination(
            "destination directory cannot lie inside source .trovelib".into(),
        ));
    }
    if !opts.dry_run && dst_dir.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "destination directory already exists: {}",
            dst_dir.display()
        )));
    }

    let store = Store::open_managed(src_trovelib)?;
    let proj = store.load_projection()?;

    // Build folder_id -> relative directory path
    let folder_by_id: HashMap<&str, &trove_store::read::FolderRow> =
        proj.folders.iter().map(|f| (f.id.as_str(), f)).collect();
    let mut folder_rel: HashMap<String, PathBuf> = HashMap::new();
    for f in &proj.folders {
        let mut chain = Vec::new();
        let mut cur = Some(f.id.as_str());
        let mut seen = HashSet::new();
        while let Some(cid) = cur {
            if !seen.insert(cid) {
                break;
            }
            if let Some(row) = folder_by_id.get(cid) {
                chain.push(sanitize_filename_segment(&row.name, cid, 0));
                cur = row.parent_id.as_deref();
            } else {
                break;
            }
        }
        chain.reverse();
        let mut rel = PathBuf::new();
        for seg in chain {
            rel.push(seg);
        }
        folder_rel.insert(f.id.clone(), rel);
    }

    let folders_by_asset = &proj.asset_folders;
    let tags_by_asset = &proj.asset_tags;
    let members_by_parent = store.load_all_asset_members_grouped()?;

    let staging = staging_path_for(dst_dir);
    let mut guard = if opts.dry_run {
        None
    } else {
        fs::create_dir_all(&staging)?;
        Some(StagingGuard::new(staging.clone()))
    };

    let mut exported_items = 0usize;
    let mut skipped_deleted = 0usize;
    let mut missing_files = 0usize;
    let mut xmp_written = 0usize;
    let mut total_bytes = 0u64;
    let mut manifest_items: Vec<Value> = Vec::new();

    for asset in &proj.assets {
        if asset.is_deleted && !opts.include_deleted {
            skipped_deleted += 1;
            continue;
        }
        let asset_folder_ids: Vec<String> = folders_by_asset
            .get(asset.id.as_str())
            .cloned()
            .unwrap_or_default();
        let asset_folder_paths: Vec<String> = asset_folder_ids
            .iter()
            .filter_map(|fid| folder_rel.get(fid.as_str()))
            .map(|p| p.to_string_lossy().replace('\\', "/"))
            .collect();
        let sub_dir_rel = asset_folder_ids
            .first()
            .and_then(|fid| folder_rel.get(fid.as_str()))
            .cloned()
            .unwrap_or_else(|| PathBuf::from("Unfiled"));
        let tags = tags_by_asset
            .get(asset.id.as_str())
            .cloned()
            .unwrap_or_default();

        // Anti-lock-in: materialize Virtual assets (`root_id == 'virtual'`) as open standard files
        if asset.root_id == "virtual" {
            if let Ok(Some(payload)) = store.load_asset_payload(&asset.id) {
                if opts.dry_run {
                    exported_items += 1;
                    total_bytes = total_bytes.saturating_add(payload.body_text.len() as u64);
                    continue;
                }
                let target_dir = staging.join(&sub_dir_rel);
                let dm = store.load_asset_domain_meta(&asset.id).ok().flatten();
                let paths = trove_write::virtual_ops::materialize_payload_to_dir(
                    &asset.name,
                    &asset.url,
                    &tags,
                    &payload,
                    dm.as_ref().and_then(|m| m.code_lang.as_deref()),
                    &target_dir,
                )
                .map_err(|e| MigrationError::Io(std::io::Error::other(e.to_string())))?;
                for p in &paths {
                    total_bytes = total_bytes
                        .saturating_add(fs::metadata(p).map(|m| m.len()).unwrap_or(0));
                }
                let dst_file = paths
                    .iter()
                    .find(|p| p.extension().and_then(|s| s.to_str()) == Some("webloc"))
                    .or_else(|| paths.first())
                    .cloned()
                    .unwrap_or_else(|| target_dir.join(&asset.id));
                let companion_url_rel = paths
                    .iter()
                    .find(|p| {
                        *p != &dst_file && p.extension().and_then(|s| s.to_str()) == Some("url")
                    })
                    .map(|p| {
                        p.strip_prefix(&staging)
                            .unwrap_or(p)
                            .to_string_lossy()
                            .replace('\\', "/")
                    });
                let ext_out = match payload.payload_kind.as_str() {
                    "prompt_template" => "prompt.md".to_string(),
                    "palette" | "gradient" | "easing_curve" | "design_tokens" => {
                        "tokens.json".to_string()
                    }
                    "comfy_workflow" => "workflow.json".to_string(),
                    _ => dst_file
                        .extension()
                        .and_then(|s| s.to_str())
                        .unwrap_or("")
                        .to_string(),
                };
                exported_items += 1;
                let rel_exported = dst_file
                    .strip_prefix(&staging)
                    .unwrap_or(&dst_file)
                    .to_string_lossy()
                    .replace('\\', "/");
                let mut item_obj = json!({
                    "id": asset.id,
                    "name": asset.name,
                    "ext": ext_out,
                    "virtualKind": payload.payload_kind,
                    "exportedPath": rel_exported,
                    "star": asset.star,
                    "tags": tags,
                    "folders": asset_folder_paths,
                    "folderIds": asset_folder_ids,
                    "url": asset.url,
                    "annotation": asset.annotation,
                });
                if let (Some(comp), Some(map)) = (companion_url_rel, item_obj.as_object_mut()) {
                    map.insert("companionUrlPath".to_string(), json!(comp));
                }
                manifest_items.push(item_obj);
                continue;
            }
        }

        let src_media = src_trovelib.join("media").join(&asset.rel_path);
        if !src_media.exists() {
            missing_files += 1;
            continue;
        }

        if opts.dry_run {
            exported_items += 1;
            total_bytes =
                total_bytes.saturating_add(fs::metadata(&src_media).map(|m| m.len()).unwrap_or(0));
            continue;
        }

        let target_dir = staging.join(&sub_dir_rel);
        fs::create_dir_all(&target_dir)?;
        let stem = clean_name(&asset.name).unwrap_or_else(|_| asset.id.clone());
        let dst_file = unique_dest_file(&target_dir, &stem, &asset.ext);
        place_entry(&src_media, &dst_file, opts.file_mode)?;
        let fsz = fs::metadata(&dst_file).map(|m| m.len()).unwrap_or(0);
        total_bytes = total_bytes.saturating_add(fsz);
        exported_items += 1;

        // Place companion members of Compound assets alongside the primary file
        if let Some(members) = members_by_parent.get(&asset.id) {
            for mem in members {
                if mem.is_primary || mem.is_missing || mem.rel_path.trim().is_empty() {
                    continue;
                }
                let m_src = src_trovelib.join("media").join(&mem.rel_path);
                if m_src.exists() {
                    let m_stem = format!("{stem}_{}", mem.role);
                    let m_dst = unique_dest_file(&target_dir, &m_stem, &mem.ext);
                    if place_entry(&m_src, &m_dst, opts.file_mode).is_ok() {
                        total_bytes =
                            total_bytes.saturating_add(fs::metadata(&m_dst).map(|m| m.len()).unwrap_or(0));
                    }
                }
            }
        }

        if opts.write_xmp_sidecars
            && (asset.star > 0
                || asset.triage > 0
                || !tags.is_empty()
                || !asset.annotation.trim().is_empty())
        {
            let xmp = XmpSidecarData {
                rating: if asset.star > 0 {
                    Some(asset.star.clamp(0, 5) as u8)
                } else {
                    None
                },
                subjects: tags.clone(),
                description: if asset.annotation.trim().is_empty() {
                    None
                } else {
                    Some(asset.annotation.clone())
                },
                title: Some(asset.name.clone()),
                label: None,
                triage: if asset.triage > 0 {
                    Some(asset.triage.clamp(0, 2) as u8)
                } else {
                    None
                },
                hierarchical_subjects: Vec::new(),
                has_subjects_block: !tags.is_empty(),
            };
            if write_sidecar_for_asset(&dst_file, &xmp).is_ok() {
                xmp_written += 1;
            }
        }

        let rel_out = dst_file
            .strip_prefix(&staging)
            .unwrap_or(&dst_file)
            .to_string_lossy()
            .replace('\\', "/");
        manifest_items.push(json!({
            "id": asset.id,
            "name": asset.name,
            "ext": asset.ext,
            "path": rel_out,
            "star": asset.star,
            "triage": asset.triage,
            "tags": tags,
            "folders": asset_folder_paths,
            "folderIds": asset_folder_ids,
            "url": asset.url,
            "annotation": asset.annotation,
        }));
    }

    if !opts.dry_run {
        let manifest_folders: Vec<Value> = proj
            .folders
            .iter()
            .map(|f| {
                let rel_p = folder_rel
                    .get(f.id.as_str())
                    .map(|p| p.to_string_lossy().replace('\\', "/"))
                    .unwrap_or_else(|| sanitize_filename_segment(&f.name, &f.id, 0));
                json!({
                    "id": f.id,
                    "parentId": f.parent_id,
                    "name": f.name,
                    "path": rel_p,
                })
            })
            .collect();
        let manifest_doc = json!({
            "format": "trove_directory_export",
            "version": 1,
            "exportedAtMs": now_ms(),
            "libraryId": store.library_id(),
            "libraryName": store.name(),
            "exportedItems": exported_items,
            "folders": manifest_folders,
            "items": manifest_items,
        });
        fs::write(
            staging.join("trove-export-manifest.json"),
            serde_json::to_vec_pretty(&manifest_doc)?,
        )?;
        fs::rename(&staging, dst_dir)?;
        if let Some(ref mut g) = guard {
            g.disarm();
        }
    }

    Ok(DirExportReport {
        ok: true,
        dry_run: opts.dry_run,
        src_path: src_trovelib.to_string_lossy().into_owned(),
        dst_path: dst_dir.to_string_lossy().into_owned(),
        exported_items,
        skipped_deleted,
        missing_files,
        xmp_written,
        total_bytes,
        elapsed_ms: started.elapsed().as_millis() as u64,
    })
}

// ============================================================================
// 3. `.trovelib` → Eagle `.library` Anti-Lock-In Export
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EagleExportOptions {
    #[serde(default)]
    pub file_mode: FileCopyMode,
    #[serde(default)]
    pub dry_run: bool,
}

impl Default for EagleExportOptions {
    fn default() -> Self {
        Self {
            file_mode: FileCopyMode::CloneFile,
            dry_run: false,
        }
    }
}

#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct EagleExportReport {
    pub ok: bool,
    pub dry_run: bool,
    pub src_path: String,
    pub dst_path: String,
    pub exported_items: usize,
    pub folders_exported: usize,
    pub tags_exported: usize,
    pub smart_folders_exported: usize,
    pub missing_files: usize,
    pub total_bytes: u64,
    pub elapsed_ms: u64,
}

fn build_eagle_folder_tree(
    rows: &[trove_store::read::FolderRow],
    parent_id: Option<&str>,
    visited: &mut HashSet<String>,
) -> Vec<Value> {
    let mut matching: Vec<&trove_store::read::FolderRow> = rows
        .iter()
        .filter(|r| r.parent_id.as_deref() == parent_id)
        .collect();
    matching.sort_by_key(|r| (r.sort_order, r.id.as_str()));
    let mut out = Vec::with_capacity(matching.len());
    for r in matching {
        if !visited.insert(r.id.clone()) {
            continue;
        }
        let children = build_eagle_folder_tree(rows, Some(&r.id), visited);
        out.push(json!({
            "id": r.id,
            "name": r.name,
            "description": r.description,
            "icon": r.icon,
            "iconColor": r.icon_color,
            "orderBy": r.order_by,
            "sortIncrease": r.sort_increase,
            "password": r.password_hash,
            "passwordTips": r.password_tips,
            "modificationTime": r.updated_at_ms,
            "children": children,
        }));
    }
    out
}

fn write_valid_png_thumbnail(src_thumb: &Path, dst_thumb: &Path, file_mode: FileCopyMode) {
    let mut head = [0u8; 8];
    let is_png = fs::File::open(src_thumb)
        .and_then(|mut f| std::io::Read::read_exact(&mut f, &mut head))
        .is_ok()
        && &head == b"\x89PNG\r\n\x1a\n";
    if is_png {
        let _ = place_entry(src_thumb, dst_thumb, file_mode);
        return;
    }
    if let Ok((png_bytes, _, _)) =
        trove_write::export::transcode_image_file(src_thumb, "png", None, None)
    {
        if png_bytes.starts_with(b"\x89PNG\r\n\x1a\n") {
            let _ = fs::write(dst_thumb, &png_bytes);
        }
    }
}

/// Export a `.trovelib` package back into a valid Eagle `.library` directory (zero lock-in).
pub fn export_trovelib_to_eagle(
    src_trovelib: &Path,
    dst_eagle_lib: &Path,
    opts: EagleExportOptions,
) -> MigrateResult<EagleExportReport> {
    let started = Instant::now();
    if !src_trovelib.is_dir() || !src_trovelib.join("catalog.sqlite").is_file() {
        return Err(MigrationError::InvalidSource(format!(
            "not a valid .trovelib package: {}",
            src_trovelib.display()
        )));
    }
    if dst_eagle_lib.as_os_str().is_empty() {
        return Err(MigrationError::InvalidDestination(
            "destination .library path cannot be empty".into(),
        ));
    }
    if same_path(src_trovelib, dst_eagle_lib) || path_is_inside(dst_eagle_lib, src_trovelib) {
        return Err(MigrationError::InvalidDestination(
            "destination .library cannot lie inside source .trovelib".into(),
        ));
    }
    if !opts.dry_run && dst_eagle_lib.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "destination already exists: {}",
            dst_eagle_lib.display()
        )));
    }

    let store = Store::open_managed(src_trovelib)?;
    let proj = store.load_projection()?;

    if opts.dry_run {
        return Ok(EagleExportReport {
            ok: true,
            dry_run: true,
            src_path: src_trovelib.to_string_lossy().into_owned(),
            dst_path: dst_eagle_lib.to_string_lossy().into_owned(),
            exported_items: proj.assets.len(),
            folders_exported: proj.folders.len(),
            tags_exported: proj.tags.len(),
            smart_folders_exported: proj.smart_folders.len(),
            missing_files: proj
                .assets
                .iter()
                .filter(|a| a.root_id != "virtual" && a.is_missing)
                .count(),
            total_bytes: proj.assets.iter().map(|a| a.size_bytes.max(0) as u64).sum(),
            elapsed_ms: started.elapsed().as_millis() as u64,
        });
    }

    let staging = staging_path_for(dst_eagle_lib);
    if staging.exists() {
        return Err(MigrationError::InvalidDestination(format!(
            "staging directory already exists: {}",
            staging.display()
        )));
    }
    let images_dir = staging.join("images");
    fs::create_dir_all(&images_dir)?;
    let mut guard = StagingGuard::new(staging.clone());

    let mut visited_f = HashSet::new();
    let folders_tree = build_eagle_folder_tree(&proj.folders, None, &mut visited_f);
    let smart_folders_json: Vec<Value> = proj
        .smart_folders
        .iter()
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
        .collect();
    let tag_groups_json: Vec<Value> = proj
        .tag_groups
        .iter()
        .map(|tg| {
            json!({
                "id": tg.id,
                "name": tg.name,
                "color": tg.color.clone().unwrap_or_default(),
                "description": tg.description.clone().unwrap_or_default(),
                "tags": tg.members_lower,
            })
        })
        .collect();

    let meta_doc = json!({
        "folders": folders_tree,
        "smartFolders": smart_folders_json,
        "quickAccess": [],
        "tagsGroups": tag_groups_json,
        "modificationTime": now_ms(),
        "applicationVersion": "4.0.0",
    });
    fs::write(
        staging.join("metadata.json"),
        serde_json::to_vec_pretty(&meta_doc)?,
    )?;

    let history_tags: Vec<&str> = proj
        .tags
        .iter()
        .filter(|t| t.in_history)
        .map(|t| t.name.as_str())
        .collect();
    let starred_tags: Vec<&str> = proj
        .tags
        .iter()
        .filter(|t| t.is_starred)
        .map(|t| t.name.as_str())
        .collect();
    fs::write(
        staging.join("tags.json"),
        serde_json::to_vec_pretty(&json!({
            "historyTags": history_tags,
            "starredTags": starred_tags,
        }))?,
    )?;

    let saved_filters_json: Vec<Value> = proj
        .saved_filters
        .iter()
        .map(|sf| {
            let rule: Value = serde_json::from_str(&sf.rule_json).unwrap_or_else(|_| json!({}));
            json!({
                "id": sf.id,
                "name": sf.name,
                "rule": rule,
            })
        })
        .collect();
    fs::write(
        staging.join("saved-filters.json"),
        serde_json::to_vec_pretty(&saved_filters_json)?,
    )?;

    let folders_by_asset = &proj.asset_folders;
    let tags_by_asset = &proj.asset_tags;
    let members_by_parent = store.load_all_asset_members_grouped()?;

    let mut exported_items = 0usize;
    let mut missing_files = 0usize;
    let mut total_bytes = 0u64;

    for asset in &proj.assets {
        let info_dir = images_dir.join(format!("{}.info", asset.id));
        fs::create_dir_all(&info_dir)?;
        let safe_name = sanitize_filename_segment(&asset.name, &asset.id, 0);
        let asset_tags = tags_by_asset
            .get(asset.id.as_str())
            .cloned()
            .unwrap_or_default();
        let mut eff_ext = asset.ext.clone();
        let mut eff_size = asset.size_bytes;

        if asset.root_id == "virtual" {
            if let Ok(Some(payload)) = store.load_asset_payload(&asset.id) {
                let dm = store.load_asset_domain_meta(&asset.id).ok().flatten();
                let paths = trove_write::virtual_ops::materialize_payload_to_dir_with_stem(
                    &asset.name,
                    Some(&safe_name),
                    &asset.url,
                    &asset_tags,
                    &payload,
                    dm.as_ref().and_then(|m| m.code_lang.as_deref()),
                    &info_dir,
                )
                .map_err(|e| MigrationError::Io(std::io::Error::other(e.to_string())))?;
                let mut mat_bytes = 0u64;
                for p in &paths {
                    mat_bytes = mat_bytes
                        .saturating_add(fs::metadata(p).map(|m| m.len()).unwrap_or(0));
                }
                total_bytes = total_bytes.saturating_add(mat_bytes);
                if let Some(primary) = paths
                    .iter()
                    .find(|p| p.extension().and_then(|s| s.to_str()) == Some("webloc"))
                    .or_else(|| paths.first())
                {
                    if let Some(ext_s) = primary.extension().and_then(|s| s.to_str()) {
                        eff_ext = ext_s.to_string();
                    }
                    eff_size = fs::metadata(primary)
                        .map(|m| m.len() as i64)
                        .unwrap_or(mat_bytes as i64);
                }
            } else {
                missing_files += 1;
            }
        } else {
            let src_media = src_trovelib.join("media").join(&asset.rel_path);
            if src_media.exists() && !asset.ext.is_empty() {
                let dst_media = info_dir.join(format!("{safe_name}.{}", asset.ext));
                place_entry(&src_media, &dst_media, opts.file_mode)?;
                total_bytes =
                    total_bytes.saturating_add(fs::metadata(&dst_media).map(|m| m.len()).unwrap_or(0));
            } else if !asset.ext.is_empty() {
                missing_files += 1;
            }

            // Export non-primary companion members of Compound assets alongside the primary file
            if let Some(members) = members_by_parent.get(&asset.id) {
                for mem in members {
                    if mem.is_primary || mem.is_missing || mem.rel_path.trim().is_empty() {
                        continue;
                    }
                    let m_src = src_trovelib.join("media").join(&mem.rel_path);
                    if m_src.exists() {
                        let raw_stem = Path::new(&mem.rel_path)
                            .file_stem()
                            .and_then(|s| s.to_str())
                            .unwrap_or("");
                        let stripped = raw_stem
                            .strip_prefix(&format!("{}__", asset.id))
                            .unwrap_or(raw_stem);
                        let m_stem = if !stripped.trim().is_empty() {
                            sanitize_filename_segment(
                                stripped,
                                &format!("{safe_name}_{}", mem.role),
                                120,
                            )
                        } else {
                            format!("{safe_name}_{}", mem.role)
                        };
                        let m_dst = unique_dest_file(&info_dir, &m_stem, &mem.ext);
                        if place_entry(&m_src, &m_dst, opts.file_mode).is_ok() {
                            total_bytes = total_bytes.saturating_add(
                                fs::metadata(&m_dst).map(|m| m.len()).unwrap_or(0),
                            );
                        }
                    }
                }
            }
        }

        if let Some(ref tr) = asset.thumb_rel_path {
            let src_thumb = src_trovelib.join(tr);
            if src_thumb.is_file() {
                let dst_thumb = info_dir.join(format!("{safe_name}_thumbnail.png"));
                write_valid_png_thumbnail(&src_thumb, &dst_thumb, opts.file_mode);
            }
        }

        let palettes: Value = asset
            .palettes_json
            .as_deref()
            .and_then(|s| serde_json::from_str(s).ok())
            .unwrap_or_else(|| json!([]));
        let mut item_meta = Map::new();
        item_meta.insert("id".into(), json!(asset.id));
        item_meta.insert("name".into(), json!(safe_name));
        item_meta.insert("ext".into(), json!(eff_ext));
        item_meta.insert("size".into(), json!(eff_size));
        item_meta.insert("btime".into(), json!(asset.btime_ms));
        item_meta.insert("mtime".into(), json!(asset.mtime_ms));
        item_meta.insert("url".into(), json!(asset.url));
        item_meta.insert("annotation".into(), json!(asset.annotation));
        item_meta.insert("tags".into(), json!(asset_tags));
        item_meta.insert(
            "folders".into(),
            json!(folders_by_asset.get(asset.id.as_str()).cloned().unwrap_or_default()),
        );
        item_meta.insert("isDeleted".into(), json!(asset.is_deleted));
        if let Some(dt) = asset.deleted_at_ms {
            item_meta.insert("deletedTime".into(), json!(dt));
        }
        if asset.star > 0 {
            item_meta.insert("star".into(), json!(asset.star));
        }
        if let Some(w) = asset.width {
            item_meta.insert("width".into(), json!(w));
        }
        if let Some(h) = asset.height {
            item_meta.insert("height".into(), json!(h));
        }
        if let Some(d) = asset.duration_sec {
            item_meta.insert("duration".into(), json!(d));
        }
        item_meta.insert("palettes".into(), palettes);

        fs::write(
            info_dir.join("metadata.json"),
            serde_json::to_vec_pretty(&Value::Object(item_meta))?,
        )?;
        exported_items += 1;
    }

    fs::rename(&staging, dst_eagle_lib)?;
    guard.disarm();

    Ok(EagleExportReport {
        ok: true,
        dry_run: false,
        src_path: src_trovelib.to_string_lossy().into_owned(),
        dst_path: dst_eagle_lib.to_string_lossy().into_owned(),
        exported_items,
        folders_exported: proj.folders.len(),
        tags_exported: proj.tags.len(),
        smart_folders_exported: proj.smart_folders.len(),
        missing_files,
        total_bytes,
        elapsed_ms: started.elapsed().as_millis() as u64,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn dir_export_writes_macos_webloc_and_preserves_multi_folder_memberships_in_manifest() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_dir_export_webloc_folders_{}_{nanos}",
            std::process::id()
        ));
        let src_lib = base.join("ExportSrc.trovelib");
        let dst_dir = base.join("PlainOut");

        let mut store = Store::create_managed(&src_lib, "ExportSrc").unwrap();
        store
            .create_folders_batch(
                &[
                    trove_store::FolderCreate {
                        id: "F_ROOT".into(),
                        parent_id: None,
                        name: "Travel".into(),
                        description: String::new(),
                        icon: String::new(),
                        icon_color: String::new(),
                        source: "virtual".into(),
                        fs_rel_dir: None,
                        sort_order: 0,
                        order_by: String::new(),
                        sort_increase: false,
                        ai_indexing_allowed: true,
                        mcp_visible: true,
                        cloud_ai_allowed: true,
                        blueprint_json: None,
                        extra_json: None,
                    },
                    trove_store::FolderCreate {
                        id: "F_CHILD".into(),
                        parent_id: Some("F_ROOT".into()),
                        name: "Tokyo".into(),
                        description: String::new(),
                        icon: String::new(),
                        icon_color: String::new(),
                        source: "virtual".into(),
                        fs_rel_dir: None,
                        sort_order: 1,
                        order_by: String::new(),
                        sort_increase: false,
                        ai_indexing_allowed: true,
                        mcp_visible: true,
                        cloud_ai_allowed: true,
                        blueprint_json: None,
                        extra_json: None,
                    },
                    trove_store::FolderCreate {
                        id: "F_BEST".into(),
                        parent_id: None,
                        name: "Portfolio".into(),
                        description: String::new(),
                        icon: String::new(),
                        icon_color: String::new(),
                        source: "virtual".into(),
                        fs_rel_dir: None,
                        sort_order: 2,
                        order_by: String::new(),
                        sort_increase: false,
                        ai_indexing_allowed: true,
                        mcp_visible: true,
                        cloud_ai_allowed: true,
                        blueprint_json: None,
                        extra_json: None,
                    },
                ],
                "setup folders",
            )
            .unwrap();

        // 1. Physical media asset in TWO folders (Travel/Tokyo AND Portfolio)
        let rel_img = "ab/IMG01__neon.png";
        let abs_img = src_lib.join("media").join(rel_img);
        fs::create_dir_all(abs_img.parent().unwrap()).unwrap();
        fs::write(&abs_img, b"\x89PNG\r\n\x1a\nDEMO").unwrap();
        store
            .upsert_assets_batch(
                &[trove_store::AssetUpsert {
                    asset: trove_store::AssetRow {
                        id: "IMG01".into(),
                        root_id: "managed".into(),
                        rel_path: rel_img.into(),
                        fs_dev: None,
                        fs_ino: None,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        name: "neon".into(),
                        ext: "png".into(),
                        mime: Some("image/png".into()),
                        width: Some(100.0),
                        height: Some(100.0),
                        size_bytes: 12,
                        duration_sec: None,
                        btime_ms: 1700000000000,
                        mtime_ms: 1700000000000,
                        file_mtime_ns: 0,
                        star: 5,
                        triage: 0,
                        is_deleted: false,
                        deleted_at_ms: None,
                        is_missing: false,
                        url: String::new(),
                        annotation: "shinjuku".into(),
                        dominant_rgb: None,
                        palettes_json: None,
                        thumb_rel_path: None,
                        thumb_max_dim: 0,
                        ai_privacy: 0,
                        extra_json: None,
                    },
                    folder_ids: vec!["F_CHILD".into(), "F_BEST".into()],
                    tags: vec!["night".into()],
                    shadow_tags: vec![],
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: vec![],
                }],
                "add multi-folder image",
            )
            .unwrap();

        // 2. Virtual web_bookmark asset with query `&` in URL and TWO folders
        let bm_url = "https://example.com/ref?mode=dark&lang=en";
        let (bm_id, _) = store
            .create_virtual_asset(
                trove_store::VirtualAssetCreate {
                    id: Some("BM01".into()),
                    payload_kind: "web_bookmark".into(),
                    name: "Design Ref".into(),
                    url: Some(bm_url.into()),
                    body_text: bm_url.into(),
                    annotation: Some("great layout".into()),
                    tags: vec!["bookmark".into()],
                    folder_ids: vec!["F_CHILD".into(), "F_BEST".into()],
                    star: Some(3),
                    ..Default::default()
                },
                "create bookmark",
            )
            .unwrap();
        assert_eq!(bm_id, "BM01");
        drop(store);

        let rep = export_trovelib_to_directory(&src_lib, &dst_dir, DirExportOptions::default())
            .unwrap();
        assert!(rep.ok);
        assert_eq!(rep.exported_items, 2);

        // Verify trove-export-manifest.json preserves full multi-folder memberships
        let manifest_raw = fs::read_to_string(dst_dir.join("trove-export-manifest.json")).unwrap();
        let manifest: Value = serde_json::from_str(&manifest_raw).unwrap();
        assert_eq!(manifest["folders"].as_array().unwrap().len(), 3);

        let items = manifest["items"].as_array().unwrap();
        let img_item = items.iter().find(|i| i["id"] == "IMG01").unwrap();
        let img_folders: HashSet<&str> = img_item["folders"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(Value::as_str)
            .collect();
        assert_eq!(img_folders, HashSet::from(["Travel/Tokyo", "Portfolio"]));
        let img_fids: HashSet<&str> = img_item["folderIds"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(Value::as_str)
            .collect();
        assert_eq!(img_fids, HashSet::from(["F_CHILD", "F_BEST"]));

        let bm_item = items.iter().find(|i| i["id"] == "BM01").unwrap();
        assert_eq!(bm_item["ext"], "webloc");
        let bm_rel = bm_item["exportedPath"].as_str().unwrap();
        assert!(bm_rel.ends_with("/Design Ref.webloc"), "unexpected path: {bm_rel}");
        let comp_rel = bm_item["companionUrlPath"].as_str().unwrap();
        assert!(comp_rel.ends_with("/Design Ref.url"), "unexpected companion url: {comp_rel}");
        let bm_folders: HashSet<&str> = bm_item["folders"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(Value::as_str)
            .collect();
        assert_eq!(bm_folders, HashSet::from(["Travel/Tokyo", "Portfolio"]));
        let bm_fids: HashSet<&str> = bm_item["folderIds"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(Value::as_str)
            .collect();
        assert_eq!(bm_fids, HashSet::from(["F_CHILD", "F_BEST"]));

        // Verify macOS .webloc written with XML-escaped URL (plus companion .url)
        let webloc_path = dst_dir.join(bm_rel);
        let url_path = dst_dir.join(comp_rel);
        assert!(webloc_path.is_file(), "macOS .webloc must be written at {webloc_path:?}");
        assert!(url_path.is_file(), "companion .url should also be written at {url_path:?}");
        let webloc_xml = fs::read_to_string(&webloc_path).unwrap();
        assert!(webloc_xml.contains("<key>URL</key>"), "{webloc_xml}");
        assert!(
            webloc_xml.contains("<string>https://example.com/ref?mode=dark&amp;lang=en</string>"),
            "URL must be XML-escaped in .webloc: {webloc_xml}"
        );
        let url_txt = fs::read_to_string(&url_path).unwrap();
        assert!(url_txt.contains("URL=https://example.com/ref?mode=dark&lang=en"), "{url_txt}");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn wave1a_export_trovelib_to_eagle_virtual_compound_and_png_thumb() {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_eagle_wave1a_{}_{nanos}",
            std::process::id()
        ));
        let src_lib = base.join("Src.trovelib");
        let dst_eagle = base.join("Out.library");
        let mut store = Store::create_managed(&src_lib, "Wave1A").unwrap();

        // 1. Compound asset with a companion file and a non-PNG (BMP) thumbnail
        let rel_main = "ab/CMP01__scene.png";
        let abs_main = src_lib.join("media").join(rel_main);
        fs::create_dir_all(abs_main.parent().unwrap()).unwrap();
        fs::write(
            &abs_main,
            b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde\x00\x00\x00\x0cIDATx\x9cc```\x00\x00\x00\x05\x00\x01\x0d\n-\xb4\x00\x00\x00\x00IEND\xaeB`\x82",
        )
        .unwrap();

        let rel_comp = "ab/CMP01__material.mtl";
        let abs_comp = src_lib.join("media").join(rel_comp);
        fs::write(&abs_comp, b"newmtl steel\nKd 0.5 0.5 0.5\n").unwrap();

        // Valid 2x2 24-bit BMP stored as thumbnail so ImageIO converts it to real PNG
        let mut bmp = Vec::new();
        bmp.extend_from_slice(b"BM");
        let file_size: u32 = 54 + 16;
        bmp.extend_from_slice(&file_size.to_le_bytes());
        bmp.extend_from_slice(&0u32.to_le_bytes());
        bmp.extend_from_slice(&54u32.to_le_bytes());
        bmp.extend_from_slice(&40u32.to_le_bytes());
        bmp.extend_from_slice(&2i32.to_le_bytes());
        bmp.extend_from_slice(&2i32.to_le_bytes());
        bmp.extend_from_slice(&1u16.to_le_bytes());
        bmp.extend_from_slice(&24u16.to_le_bytes());
        bmp.extend_from_slice(&[0u8; 24]);
        // 2 rows of 2 pixels (6 bytes + 2 bytes padding each)
        bmp.extend_from_slice(&[255, 0, 0, 0, 255, 0, 0, 0]);
        bmp.extend_from_slice(&[0, 0, 255, 255, 255, 255, 0, 0]);
        let thumb_rel = "thumbs/cmp01.bmp";
        let thumb_abs = src_lib.join("attachments").join(thumb_rel);
        fs::create_dir_all(thumb_abs.parent().unwrap()).unwrap();
        fs::write(&thumb_abs, &bmp).unwrap();

        store
            .upsert_assets_batch(
                &[trove_store::AssetUpsert {
                    asset: trove_store::AssetRow {
                        id: "CMP01".into(),
                        root_id: "managed".into(),
                        rel_path: rel_main.into(),
                        fs_dev: None,
                        fs_ino: None,
                        content_prefix_sha1: None,
                        content_sha256: None,
                        name: "scene".into(),
                        ext: "png".into(),
                        mime: Some("image/png".into()),
                        width: Some(1.0),
                        height: Some(1.0),
                        size_bytes: 67,
                        duration_sec: None,
                        btime_ms: 1700000000000,
                        mtime_ms: 1700000000000,
                        file_mtime_ns: 0,
                        star: 4,
                        triage: 0,
                        is_deleted: false,
                        deleted_at_ms: None,
                        is_missing: false,
                        url: String::new(),
                        annotation: String::new(),
                        dominant_rgb: None,
                        palettes_json: None,
                        thumb_rel_path: Some(format!("attachments/{thumb_rel}")),
                        thumb_max_dim: 2,
                        ai_privacy: 0,
                        extra_json: None,
                    },
                    folder_ids: vec![],
                    tags: vec!["3d".into()],
                    shadow_tags: vec![],
                    exif: None,
                    ai_meta: None,
                    ocr: None,
                    person_ids: vec![],
                }],
                "add compound asset",
            )
            .unwrap();
        store
            .conn()
            .execute(
                "INSERT INTO asset_members (id, parent_asset_id, root_id, rel_path, role, is_primary, sort_order, ext, size_bytes) VALUES ('MEM1', 'CMP01', 'managed', ?1, 'companion', 0, 1, 'mtl', 28)",
                [rel_comp],
            )
            .unwrap();

        // 2. Virtual note asset (must materialize into .info/ instead of empty ghost dir)
        store
            .create_virtual_asset(
                trove_store::VirtualAssetCreate {
                    id: Some("VNOTE1".into()),
                    payload_kind: "markdown_note".into(),
                    name: "Design Note".into(),
                    body_text: "# Hello Eagle\nMaterialized body".into(),
                    ..Default::default()
                },
                "create virtual note",
            )
            .unwrap();
        drop(store);

        let rep = export_trovelib_to_eagle(&src_lib, &dst_eagle, EagleExportOptions::default())
            .unwrap();
        assert!(rep.ok);
        assert_eq!(rep.exported_items, 2);

        // Compound main + companion + valid PNG thumbnail
        let cmp_dir = dst_eagle.join("images").join("CMP01.info");
        assert!(cmp_dir.join("scene.png").is_file());
        assert!(
            cmp_dir.join("material.mtl").is_file(),
            "compound companion must be exported into .info/"
        );
        let thumb_out = cmp_dir.join("scene_thumbnail.png");
        assert!(thumb_out.is_file(), "converted PNG thumbnail must exist");
        let thumb_bytes = fs::read(&thumb_out).unwrap();
        assert!(
            thumb_bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
            "thumbnail must have valid PNG magic bytes"
        );

        // Virtual asset materialized (not an empty ghost .info/ directory)
        let v_dir = dst_eagle.join("images").join("VNOTE1.info");
        assert!(v_dir.join("metadata.json").is_file());
        assert!(
            v_dir.join("Design Note.md").is_file(),
            "virtual note must materialize into Design Note.md"
        );
        let v_meta: Value =
            serde_json::from_str(&fs::read_to_string(v_dir.join("metadata.json")).unwrap())
                .unwrap();
        assert_eq!(v_meta["ext"], "md");

        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn p1_6_multi_root_inplace_colliding_rel_paths_convert_cleanly() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_p1_6_multiroot_{}_{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&base).unwrap();
        let root_a = base.join("RootA");
        let root_b = base.join("RootB");
        let state = base.join("state");
        fs::create_dir_all(&root_a).unwrap();
        fs::create_dir_all(&root_b).unwrap();

        // Identical relative paths in two distinct roots (both primary & compound companion!)
        fs::write(root_a.join("IMG_0001.jpg"), b"\xFF\xD8\xFF\xD9AAA").unwrap();
        fs::write(root_a.join("IMG_0001.cr3"), b"RAW_A").unwrap();
        fs::write(root_b.join("IMG_0001.jpg"), b"\xFF\xD8\xFF\xD9BBB").unwrap();
        fs::write(root_b.join("IMG_0001.cr3"), b"RAW_B").unwrap();

        let mut ip = Store::open_inplace_in_state_dir(
            &root_a,
            &state,
            &trove_store::InPlaceOpenOptions::default(),
        )
        .unwrap();
        ip.add_in_place_root(&root_b, Some("RootB"), None, None).unwrap();
        ip.reconcile_paths(&[], true).unwrap();
        let proj = ip.load_projection().unwrap();
        assert!(proj.assets.len() >= 2, "both roots must be indexed");
        drop(ip);

        let dst_lib = base.join("MergedMultiRoot.trovelib");
        let rep = migrate_inplace_to_trovelib(
            &root_a,
            &dst_lib,
            Some(&state),
            MigrationOptions::default(),
        )
        .expect("multi-root convert with colliding rel_paths must succeed without UNIQUE failure");
        assert!(rep.ok);
        assert!(rep.verification.verified_ok);

        let opened = Store::open_managed(&dst_lib).unwrap();
        let proj2 = opened.load_projection().unwrap();
        assert_eq!(proj2.assets.len(), proj.assets.len());
        let hc = opened.health_check().unwrap();
        assert_eq!(hc.orphan_media_count, 0);

        let _ = fs::remove_dir_all(&base);
    }
}
