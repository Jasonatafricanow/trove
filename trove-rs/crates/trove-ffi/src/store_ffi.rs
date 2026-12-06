//! M2 + M3 C-ABI exports (63 -> 67 total):
//! `.trovelib` creation, library probing, true Redo, history state introspection,
//! WAL checkpointing, async Eagle `.library` -> `.trovelib` migration handle,
//! and M3 In-Place open / reconcile + SQLite v7 workflow read/mutate APIs.

use serde_json::{json, Value};
use std::collections::HashMap;
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use trove_core::platform::{same_path, state_dir_default};
use trove_core::{Library, LibraryMode};
use trove_migrate::{
    import_eaglepack_to_trovelib, is_eaglepack_file, is_trovepack_file,
    unpack_trovepack_to_trovelib, MigrationHandle, MigrationOptions, TroveUnpackOptions,
};
use trove_store::{probe_library, HistoryState, InPlaceOpenOptions, ResumeOutcome, Store};
use trove_write::guard::ensure_writable_for_lib;
use trove_write::journal::latest_journal;
use trove_write::store_ops::redo_managed;

use crate::{
    clear_last_error, cstr_opt, extended_sync_info_for_lib, ffi_guard, ffi_guard_else,
    into_c_string, invalidate_writable_cache, json_err_str, json_ok_str,
    reconcile_inplace_two_phase, reload_under_write_lock, resolve_ffi_state_dir, set_last_error,
    wrap_opened_lib, TroveLib,
};

pub struct TroveMigrateJob {
    handle: MigrationHandle,
}

/// Compute authoritative Undo/Redo history state for either `.trovelib` (`ManagedV1`/`InPlace`)
/// or legacy Eagle `.library` (probing `m2-journal`).
pub(crate) fn history_state_for_lib(handle: &TroveLib, l: &trove_core::Library) -> HistoryState {
    if l.mode != LibraryMode::EagleLegacy {
        if let Some(ref mtx) = l.store {
            if let Ok(guard) = mtx.lock() {
                if let Ok(h) = guard.history_state() {
                    return h;
                }
            }
        }
        return l.history_state.clone();
    }
    let jdir = resolve_ffi_state_dir(handle.inner.cache_dir.as_deref()).join("m2-journal");
    let can_undo = latest_journal(&jdir, Some(&l.path)).is_some();
    HistoryState {
        cursor: 0,
        can_undo,
        can_redo: false,
        undo_label: if can_undo {
            Some("上一步操作".to_string())
        } else {
            None
        },
        redo_label: None,
    }
}

/// Create a brand-new empty native `.trovelib` package (`manifest.json` + `catalog.sqlite` + `media/` + `attachments/`).
/// `name_utf8` accepts either a plain display name OR a JSON options object `{"name": "...", "syncSafeMode": true|false}`.
#[no_mangle]
pub extern "C" fn trove_lib_create_managed_json(
    path_utf8: *const c_char,
    name_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_lib_create_managed_json"),
        || {
            let Some(raw_path) = cstr_opt(path_utf8) else {
                return json_err_str("missing path");
            };
            let target = PathBuf::from(raw_path);
            let default_name = target
                .file_stem()
                .and_then(|s| s.to_str())
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .unwrap_or("Trove");
            let raw_name = cstr_opt(name_utf8).map(str::trim).unwrap_or("");
            let (name, sync_safe_opt) = if raw_name.starts_with('{') {
                if let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(raw_name) {
                    let parsed_name = obj
                        .get("name")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .unwrap_or(default_name)
                        .to_string();
                    let parsed_ss = obj
                        .get("syncSafeMode")
                        .or_else(|| obj.get("sync_safe_mode"))
                        .and_then(|v| v.as_bool());
                    (parsed_name, parsed_ss)
                } else {
                    (raw_name.to_string(), None)
                }
            } else if !raw_name.is_empty() {
                (raw_name.to_string(), None)
            } else {
                (default_name.to_string(), None)
            };

            match Store::create_managed_with_options(&target, &name, sync_safe_opt) {
                Ok(store) => {
                    let lib_id = store.library_id().to_string();
                    let sync_safe_mode = store.is_sync_safe_mode();
                    let canon = std::fs::canonicalize(&target).unwrap_or(target);
                    let cloud_provider = trove_store::cloud_provider_for_path(&canon);
                    let payload = json!({
                        "status": "success",
                        "data": {
                            "path": canon.to_string_lossy(),
                            "libraryId": lib_id,
                            "library_key": lib_id,
                            "name": name,
                            "libraryKind": "trove_managed",
                            "formatVersion": trove_store::SCHEMA_VERSION,
                            "syncSafeMode": sync_safe_mode,
                            "isCloudSyncedPath": cloud_provider.is_some(),
                            "cloudProvider": cloud_provider,
                        }
                    });
                    into_c_string(payload.to_string())
                }
                Err(e) => json_err_str(&e.to_string()),
            }
        },
    )
}

/// Probe any path and classify it as `trove_managed`, `eagle_legacy`, `in_place`, or `plain_dir`,
/// including sync conflict detection and item/folder/tag counts.
#[no_mangle]
pub extern "C" fn trove_lib_probe_json(
    path_utf8: *const c_char,
    state_dir_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_lib_probe_json"),
        || {
            let Some(raw_path) = cstr_opt(path_utf8) else {
                return json_err_str("missing path");
            };
            let sdir_opt = cstr_opt(state_dir_utf8).map(PathBuf::from);
            let probe = probe_library(Path::new(raw_path), sdir_opt.as_deref());
            match serde_json::to_string(&probe) {
                Ok(s) => into_c_string(s),
                Err(e) => json_err_str(&e.to_string()),
            }
        },
    )
}

/// Execute true transactional Redo (`⇧⌘Z`) on `.trovelib` libraries with incremental in-memory sync.
#[no_mangle]
pub extern "C" fn trove_redo_json(lib: *mut TroveLib) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_redo_json"),
        || {
            if lib.is_null() {
                return json_err_str("null library");
            }
            let handle = unsafe { &*lib };
            let _wguard = handle.lock_write();
            let (lib_path, mode) = {
                let r = handle.read_lib();
                (r.path.clone(), r.mode)
            };
            if mode == LibraryMode::EagleLegacy {
                return json_err_str(
                    "当前 Eagle 兼容库不支持重做（Redo），升级为 .trovelib 后即可体验无限级撤销与重做",
                );
            }
            handle.mark_self_write();
            let redo_res = {
                let rlib = handle.read_lib();
                redo_managed(&lib_path, Some(&*rlib), false)
            };
            match redo_res {
                Ok((res, val)) => {
                    handle.mark_self_write();
                    let meta_changed = !res.touched_folder_ids.is_empty() || res.workflow_changed;
                    {
                        let mut w = handle.write_lib();
                        w.sync_from_store_delta(
                            &res.touched_asset_ids,
                            meta_changed,
                            Some(res.history),
                        );
                    }
                    into_c_string(json!({"status": "success", "data": val}).to_string())
                }
                Err(e) => {
                    invalidate_writable_cache(handle);
                    json_err_str(&e.to_string())
                }
            }
        },
    )
}

/// Return current Undo/Redo stack state (`cursor`, `canUndo`, `canRedo`, `undoLabel`, `redoLabel`).
#[no_mangle]
pub extern "C" fn trove_lib_history_state_json(lib: *const TroveLib) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let l = handle.read_lib();
        let h = history_state_for_lib(handle, &l);
        let payload = json!({
            "cursor": h.cursor,
            "canUndo": h.can_undo,
            "canRedo": h.can_redo,
            "undoLabel": h.undo_label.unwrap_or_default(),
            "redoLabel": h.redo_label.unwrap_or_default(),
        });
        into_c_string(payload.to_string())
    })
}

/// Flush SQLite WAL back into `catalog.sqlite` (`PRAGMA wal_checkpoint(TRUNCATE|PASSIVE)`).
/// Safe no-op returning `true` for legacy Eagle `.library` bundles.
#[no_mangle]
pub extern "C" fn trove_lib_checkpoint(lib: *mut TroveLib, truncate: bool) -> bool {
    ffi_guard(false, || {
        if lib.is_null() {
            return false;
        }
        let handle = unsafe { &*lib };
        let _wguard = handle.lock_write();
        let l = handle.read_lib();
        let Some(ref mtx) = l.store else {
            return true;
        };
        let store = mtx.lock().unwrap_or_else(|e| e.into_inner());
        store.checkpoint(truncate).is_ok()
    })
}

/// Spawn an asynchronous Eagle `.library` -> `.trovelib` migration job on a background thread.
/// Returns `NULL` on immediate path/option validation failure.
#[no_mangle]
pub extern "C" fn trove_migrate_eagle_start(
    src_utf8: *const c_char,
    dst_utf8: *const c_char,
    state_dir_utf8: *const c_char,
    opts_json_utf8: *const c_char,
) -> *mut TroveMigrateJob {
    ffi_guard(std::ptr::null_mut(), || {
        let Some(src) = cstr_opt(src_utf8) else {
            return std::ptr::null_mut();
        };
        let Some(dst) = cstr_opt(dst_utf8) else {
            return std::ptr::null_mut();
        };
        let state_dir_opt = cstr_opt(state_dir_utf8).map(PathBuf::from);
        let opts: MigrationOptions = match cstr_opt(opts_json_utf8) {
            Some(s) => match serde_json::from_str::<MigrationOptions>(s) {
                Ok(o) => o,
                Err(_) => {
                    // Tolerate empty `{}` or partial option dicts gracefully
                    serde_json::from_str::<Value>(s)
                        .ok()
                        .and_then(|v| serde_json::from_value::<MigrationOptions>(v).ok())
                        .unwrap_or_default()
                }
            },
            None => MigrationOptions::default(),
        };
        match MigrationHandle::start(Path::new(src), Path::new(dst), state_dir_opt.as_deref(), opts)
        {
            Ok(handle) => Box::into_raw(Box::new(TroveMigrateJob { handle })),
            Err(e) => {
                set_last_error("migrate_start_failed", &e.to_string(), Some(src));
                std::ptr::null_mut()
            }
        }
    })
}

/// Poll live migration progress as JSON matching Swift `MigrationPollSnapshot`.
#[no_mangle]
pub extern "C" fn trove_migrate_poll_json(job: *const TroveMigrateJob) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if job.is_null() {
            return std::ptr::null_mut();
        }
        let j = unsafe { &*job };
        into_c_string(j.handle.poll_json())
    })
}

/// Request cooperative cancellation of a running Eagle migration job.
#[no_mangle]
pub extern "C" fn trove_migrate_cancel(job: *mut TroveMigrateJob) {
    ffi_guard((), || {
        if job.is_null() {
            return;
        }
        let j = unsafe { &*job };
        j.handle.cancel();
    });
}

/// Cancel (if still running), join background worker thread, and free the migration job handle.
#[no_mangle]
pub extern "C" fn trove_migrate_free(job: *mut TroveMigrateJob) {
    ffi_guard((), || {
        if !job.is_null() {
            unsafe {
                drop(Box::from_raw(job));
            }
        }
    });
}

// ============================================================================
// M3 C-ABI Exports (+4 -> 67 total): In-Place & SQLite v7 Workflow
// ============================================================================

/// Open (or initialize) an In-Place library stored strictly outside the mounted directory under
/// `<state_dir>/inplace/<library_id>/catalog.sqlite`.
/// Offline / unmounted registered volumes open in read-only preview mode (`writable = false`).
#[no_mangle]
pub extern "C" fn trove_lib_open_inplace(
    root_dir_utf8: *const c_char,
    state_dir_utf8: *const c_char,
    options_json_utf8: *const c_char,
) -> *mut TroveLib {
    ffi_guard(std::ptr::null_mut(), || {
        clear_last_error();
        let Some(root_raw) = cstr_opt(root_dir_utf8) else {
            set_last_error("invalid_arg", "trove_lib_open_inplace: missing root_dir", None);
            return std::ptr::null_mut();
        };
        let state_dir = cstr_opt(state_dir_utf8)
            .map(PathBuf::from)
            .unwrap_or_else(|| state_dir_default(None));
        let opts: InPlaceOpenOptions = match cstr_opt(options_json_utf8) {
            Some(s) => serde_json::from_str::<InPlaceOpenOptions>(s).unwrap_or_default(),
            None => InPlaceOpenOptions::default(),
        };
        let lib = match Library::open_inplace(Path::new(root_raw), &state_dir, &opts) {
            Ok(l) => l,
            Err(e) => {
                set_last_error("inplace_open_failed", &e, Some(root_raw));
                return std::ptr::null_mut();
            }
        };
        wrap_opened_lib(lib, Some(state_dir.join("libindex")))
    })
}

/// Run deterministic incremental or full reconciliation on an open `InPlace` library in TWO PHASES:
/// Phase 1 runs lock-free disk walk + EXIF/AI/XMP probing outside all `Library` locks so UI frames
/// never stall; Phase 2 commits the prepared plan under a short write lock.
#[no_mangle]
pub extern "C" fn trove_lib_reconcile_paths_json(
    lib: *mut TroveLib,
    changed_paths_json_utf8: *const c_char,
    full_scan: bool,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_lib_reconcile_paths_json"),
        || {
            if lib.is_null() {
                return json_err_str("null library");
            }
            let changed_paths: Vec<String> = match cstr_opt(changed_paths_json_utf8) {
                Some(raw) => match serde_json::from_str::<Vec<String>>(raw) {
                    Ok(v) => v,
                    Err(e) => {
                        return json_err_str(&format!("invalid changed_paths_json array: {e}"));
                    }
                },
                None => Vec::new(),
            };

            let handle = unsafe { &*lib };
            match reconcile_inplace_two_phase(&handle.inner, &changed_paths, full_scan, false, true)
            {
                Ok(Some((rep, lib_rev))) => json_ok_str(json!({
                    "scanned": rep.scanned,
                    "added": rep.added,
                    "updated": rep.updated,
                    "moved": rep.moved,
                    "relinked": rep.relinked,
                    "restored": rep.restored,
                    "missing": rep.missing,
                    "removed": rep.missing,
                    "unchanged": rep.unchanged,
                    "skippedIgnored": rep.skipped_ignored,
                    "skippedCloudEvicted": rep.skipped_cloud_evicted,
                    "foldersAdded": rep.folders_added,
                    "foldersRemoved": rep.folders_removed,
                    "offline": rep.offline,
                    "offlineReadOnly": rep.offline,
                    "fullScan": rep.full_scan,
                    "elapsedMs": rep.elapsed_ms,
                    "touchedIds": rep.touched_ids,
                    "touchedFolderIds": rep.touched_folder_ids,
                    "foldersChanged": rep.folders_changed,
                    "libRev": lib_rev,
                })),
                Ok(None) => json_err_str("not an In-Place library"),
                Err(e) => json_err_str(&e),
            }
        },
    )
}

fn resume_outcome_json(
    handle: &TroveLib,
    outcome: Option<ResumeOutcome>,
    reloaded: bool,
) -> *mut c_char {
    let item_count = handle.read_lib().records.len();
    let data = match outcome {
        Some(o) => json!({
            "ok": true,
            "resumed": o.resumed,
            "reloaded": reloaded,
            "inodeChanged": o.inode_changed,
            "dataVersionChanged": o.data_version_changed,
            "hasSyncConflict": o.has_sync_conflict,
            "conflictFiles": o.conflict_files,
            "itemCount": item_count,
            "dataVersion": o.data_version,
        }),
        None => json!({
            "ok": true,
            "resumed": false,
            "reloaded": false,
            "inodeChanged": false,
            "dataVersionChanged": false,
            "hasSyncConflict": false,
            "conflictFiles": Vec::<String>::new(),
            "itemCount": item_count,
            "dataVersion": 0,
        }),
    };
    json_ok_str(data)
}

/// Read structured v7 workflow metadata sections directly from SQLite (`all`, `triage`, `stacks`,
/// `tag_synonyms`, `tag_parents`, `shadow_tags`, `exclusive_folder_groups`, `folder_blueprints`,
/// `auto_triage_rules`, `moodboards`, `people`, `ocr`), plus zero-slot cloud sync introspection
/// sections (`sync_status`, `sync_dataless_stats`).
#[no_mangle]
pub extern "C" fn trove_lib_workflow_get_json(
    lib: *const TroveLib,
    section_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_lib_workflow_get_json"),
        || {
            if lib.is_null() {
                return json_err_str("null library");
            }
            let section = cstr_opt(section_utf8).unwrap_or("all");
            let section_low = section.trim().to_ascii_lowercase();
            let handle = unsafe { &*lib };

            if section_low == "layout_v4_sections" {
                let secs = crate::layout::last_v4_sections_for_lib(lib as usize);
                let arr: Vec<Value> = secs
                    .into_iter()
                    .map(|s| {
                        json!({
                            "key": s.key,
                            "label": s.label,
                            "y64": s.y64,
                            "h": s.h,
                            "itemCount": s.item_count,
                            "firstRectIdx": s.first_rect_idx,
                            "collapsed": s.collapsed,
                        })
                    })
                    .collect();
                return into_c_string(
                    json!({"status": "success", "data": {"sections": arr}}).to_string(),
                );
            }

            let l = handle.read_lib();

            if section_low == "sync_status" {
                let info = extended_sync_info_for_lib(&l);
                let data = json!({
                    "isCloudPath": info.is_cloud_path,
                    "cloudProvider": info.cloud_provider,
                    "syncSafeMode": info.sync_safe_mode,
                    "storeSuspended": info.store_suspended,
                    "hasSyncConflict": info.has_sync_conflict,
                    "conflictFiles": info.conflict_files,
                    "dataVersion": info.data_version,
                    "lastWriterDevice": info.last_writer_device,
                    "lastWriterHost": info.last_writer_host,
                    "lastWriterTsMs": info.last_writer_ts_ms,
                    "isCatalogDataless": info.is_catalog_dataless,
                });
                return into_c_string(json!({"status": "success", "data": data}).to_string());
            }

            if section_low == "sync_dataless_stats" {
                const MAX_EVICTED_IDS: usize = 5000;
                if let Some(ref mtx) = l.store {
                    let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                    if guard.is_apple_photos_source() {
                        match guard.apple_photos_cloud_stats(MAX_EVICTED_IDS) {
                            Ok(st) => {
                                let data = json!({
                                    "evictedCount": st.evicted_count,
                                    "evictedBytes": st.evicted_bytes,
                                    "localCount": st.local_count,
                                    "localBytes": st.local_bytes,
                                    "evictedItemIds": st.evicted_item_ids,
                                    "adjustedItemIds": st.adjusted_item_ids,
                                    "truncated": st.truncated,
                                });
                                return into_c_string(
                                    json!({"status": "success", "data": data}).to_string(),
                                );
                            }
                            Err(e) => return json_err_str(&e.to_string()),
                        }
                    }
                }
                let mut evicted_count: usize = 0;
                let mut evicted_bytes: u64 = 0;
                let mut local_count: usize = 0;
                let mut local_bytes: u64 = 0;
                let mut evicted_item_ids: Vec<String> = Vec::new();
                let mut truncated = false;

                for rec in &l.records {
                    if rec.is_deleted {
                        continue;
                    }
                    let Some(ref orig) = rec.original else {
                        continue;
                    };
                    if trove_store::is_cloud_evicted_path(orig) {
                        evicted_count += 1;
                        let sz = rec
                            .size
                            .map(|s| s.max(0) as u64)
                            .filter(|&b| b > 0)
                            .unwrap_or_else(|| {
                                std::fs::symlink_metadata(orig).map(|m| m.len()).unwrap_or(0)
                            });
                        evicted_bytes = evicted_bytes.saturating_add(sz);
                        if evicted_item_ids.len() < MAX_EVICTED_IDS {
                            evicted_item_ids.push(rec.id.clone());
                        } else {
                            truncated = true;
                        }
                    } else {
                        local_count += 1;
                        let sz = rec.size.map(|s| s.max(0) as u64).unwrap_or(0);
                        local_bytes = local_bytes.saturating_add(sz);
                    }
                }
                let data = json!({
                    "evictedCount": evicted_count,
                    "evictedBytes": evicted_bytes,
                    "localCount": local_count,
                    "localBytes": local_bytes,
                    "evictedItemIds": evicted_item_ids,
                    "truncated": truncated,
                });
                return into_c_string(json!({"status": "success", "data": data}).to_string());
            }

            let Some(ref mtx) = l.store else {
                if matches!(section_low.as_str(), "font_families" | "fontfamilies") {
                    return into_c_string(
                        json!({
                            "status": "success",
                            "data": {
                                "fontFamilies": [],
                                "totalFamilies": 0,
                                "totalFontAssets": 0,
                                "activatedAssetIds": [],
                                "activatedCount": 0,
                            }
                        })
                        .to_string(),
                    );
                }
                if matches!(section_low.as_str(), "font_activated" | "fontactivated") {
                    return into_c_string(
                        json!({
                            "status": "success",
                            "data": {
                                "fontActivated": {},
                                "activatedAssetIds": [],
                            }
                        })
                        .to_string(),
                    );
                }
                return json_err_str("workflow_get 仅支持原生 .trovelib / 原位库");
            };
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            if let Some(rev_res) = guard.revisions_workflow_get_json(section) {
                return match rev_res {
                    Ok(data) => {
                        into_c_string(json!({"status": "success", "data": data}).to_string())
                    }
                    Err(e) => json_err_str(&e.to_string()),
                };
            }
            match guard.workflow_get_json(section) {
                Ok(data) => into_c_string(json!({"status": "success", "data": data}).to_string()),
                Err(e) => json_err_str(&e.to_string()),
            }
        },
    )
}

/// Execute an ACID v7 workflow mutation against SQLite with undo_log support and O(K) in-memory sync.
/// Read-only-exempt cloud lifecycle ops (`sync.suspend_store`, `sync.resume_store`,
/// `sync.reopen_if_replaced`, `sync.set_device_info`) are handled BEFORE the write guard.
#[no_mangle]
pub extern "C" fn trove_lib_workflow_mutate_json(
    lib: *mut TroveLib,
    op_utf8: *const c_char,
    payload_json_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_lib_workflow_mutate_json"),
        || {
            if lib.is_null() {
                return json_err_str("null library");
            }
            let Some(op) = cstr_opt(op_utf8) else {
                return json_err_str("missing op");
            };
            let payload_json = cstr_opt(payload_json_utf8).unwrap_or("{}");
            let op_low = op.trim().to_ascii_lowercase();
            let handle = unsafe { &*lib };
            let _wguard = handle.lock_write();

            // Read-only-exempt cloud sync lifecycle operations (still under ffi_guard + write_mutex!)
            match op_low.as_str() {
                "sync.suspend_store" => {
                    let suspend_res = {
                        let rlib = handle.read_lib();
                        if let Some(ref mtx) = rlib.store {
                            let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                            Some(store.suspend())
                        } else {
                            None
                        }
                    };
                    invalidate_writable_cache(handle);
                    return match suspend_res {
                        Some(Ok(snap)) => into_c_string(
                            json!({
                                "status": "success",
                                "data": {
                                    "ok": true,
                                    "suspended": true,
                                    "dataVersion": snap.data_version,
                                    "ino": snap.ino,
                                }
                            })
                            .to_string(),
                        ),
                        Some(Err(e)) => json_err_str(&e.to_string()),
                        None => into_c_string(
                            json!({
                                "status": "success",
                                "data": {
                                    "ok": true,
                                    "suspended": false,
                                    "dataVersion": 0,
                                    "ino": Value::Null,
                                }
                            })
                            .to_string(),
                        ),
                    };
                }
                "sync.resume_store" => {
                    let resume_res = {
                        let rlib = handle.read_lib();
                        if let Some(ref mtx) = rlib.store {
                            let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                            Some(store.resume())
                        } else {
                            None
                        }
                    };
                    return match resume_res {
                        Some(Ok(outcome)) => {
                            let reloaded = if outcome.inode_changed || outcome.data_version_changed {
                                reload_under_write_lock(handle)
                            } else {
                                handle.write_lib().refresh_sync_state();
                                invalidate_writable_cache(handle);
                                false
                            };
                            resume_outcome_json(handle, Some(outcome), reloaded)
                        }
                        Some(Err(e)) => {
                            invalidate_writable_cache(handle);
                            json_err_str(&e.to_string())
                        }
                        None => resume_outcome_json(handle, None, false),
                    };
                }
                "sync.reopen_if_replaced" => {
                    let check_and_resume = {
                        let rlib = handle.read_lib();
                        if let Some(ref mtx) = rlib.store {
                            let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                            match store.check_external_change() {
                                Ok(st) => {
                                    if st.changed || st.suspended {
                                        // Call `resume()` directly without `suspend()` so `last_seen_*`
                                        // is preserved (never clobbered by re-statting the new file)
                                        // and no checkpoint runs against an unlinked fd.
                                        Some(store.resume().map(|mut o| {
                                            o.inode_changed |= st.inode_changed;
                                            o.data_version_changed |= st.data_version_changed;
                                            (true, o)
                                        }))
                                    } else {
                                        let has_conflict = store.has_sync_conflict();
                                        let conflict_files = store.sync_conflict_files().to_vec();
                                        Some(Ok((
                                            false,
                                            ResumeOutcome {
                                                resumed: false,
                                                inode_changed: false,
                                                data_version_changed: false,
                                                has_sync_conflict: has_conflict,
                                                conflict_files,
                                                data_version: st.data_version,
                                            },
                                        )))
                                    }
                                }
                                Err(e) => Some(Err(e)),
                            }
                        } else {
                            None
                        }
                    };
                    return match check_and_resume {
                        Some(Ok((did_reopen, outcome))) => {
                            let reloaded = if did_reopen {
                                reload_under_write_lock(handle)
                            } else {
                                false
                            };
                            resume_outcome_json(handle, Some(outcome), reloaded)
                        }
                        Some(Err(e)) => {
                            invalidate_writable_cache(handle);
                            json_err_str(&e.to_string())
                        }
                        None => resume_outcome_json(handle, None, false),
                    };
                }
                "sync.set_device_info" => {
                    let val: Value = serde_json::from_str(payload_json).unwrap_or_else(|_| json!({}));
                    let dev_id = val
                        .get("deviceId")
                        .or_else(|| val.get("device_id"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string);
                    let host_name = val
                        .get("hostName")
                        .or_else(|| val.get("host_name"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(str::to_string);
                    {
                        let mut di = handle
                            .inner
                            .device_info
                            .lock()
                            .unwrap_or_else(|e| e.into_inner());
                        *di = (dev_id.clone(), host_name.clone());
                    }
                    {
                        let rlib = handle.read_lib();
                        if let Some(ref mtx) = rlib.store {
                            let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                            store.set_device_info(dev_id.clone(), host_name.clone());
                        }
                    }
                    return into_c_string(
                        json!({
                            "status": "success",
                            "data": {
                                "ok": true,
                                "deviceId": dev_id,
                                "hostName": host_name,
                            }
                        })
                        .to_string(),
                    );
                }
                "pack.import" => {
                    let val: Value =
                        serde_json::from_str(payload_json).unwrap_or_else(|_| json!({}));
                    let Some(raw_path) = val
                        .get("path")
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                    else {
                        return json_err_str("pack.import: missing path");
                    };
                    let src_path = PathBuf::from(raw_path);
                    if !src_path.is_file() {
                        return json_err_str(&format!(
                            "pack.import: archive not found: {}",
                            src_path.display()
                        ));
                    }
                    let is_trove = is_trovepack_file(&src_path);
                    let is_eagle = !is_trove && is_eaglepack_file(&src_path);
                    if !is_trove && !is_eagle {
                        return json_err_str(
                            "pack.import: unsupported archive format (expected .trovepack or .eaglepack)",
                        );
                    }
                    let merge = val.get("merge").and_then(|v| v.as_bool()).unwrap_or(true);
                    let dry_run = val
                        .get("dryRun")
                        .or_else(|| val.get("dry_run"))
                        .and_then(|v| v.as_bool())
                        .unwrap_or(false);
                    let opt_dst = val
                        .get("dstPath")
                        .or_else(|| val.get("dst_path"))
                        .and_then(|v| v.as_str())
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(PathBuf::from);

                    let cur_path = handle.read_lib().path.clone();
                    let target_is_current =
                        opt_dst.as_ref().is_none_or(|d| same_path(d, &cur_path));
                    let dst_path = if target_is_current {
                        cur_path
                    } else {
                        opt_dst.unwrap()
                    };

                    if target_is_current && !dry_run {
                        if !merge {
                            return json_err_str(
                                "pack.import: cannot overwrite active library with merge=false; pass dstPath for a new .trovelib",
                            );
                        }
                        {
                            let rlib = handle.read_lib();
                            if rlib.mode != LibraryMode::ManagedV1 || rlib.store.is_none() {
                                return json_err_str(
                                    "pack.import: 合并到当前资源库仅支持原生 .trovelib，请指定 dstPath 解包为独立资源库",
                                );
                            }
                            if rlib.is_offline_readonly {
                                invalidate_writable_cache(handle);
                                return json_err_str("拒绝写入：当前资源库处于离线只读预览态");
                            }
                            if let Some(ref mtx) = rlib.store {
                                let s = mtx.lock().unwrap_or_else(|e| e.into_inner());
                                if s.has_sync_conflict() {
                                    invalidate_writable_cache(handle);
                                    return json_err_str(&format!(
                                        "拒绝写入：检测到云同步冲突副本（{}），当前库已进入冲突只读保护态",
                                        s.sync_conflict_files().join(", ")
                                    ));
                                }
                                if !s.is_writable() {
                                    invalidate_writable_cache(handle);
                                    return json_err_str("拒绝写入：当前库处于只读保护态");
                                }
                            }
                            if let Err(e) = ensure_writable_for_lib(&rlib.path, Some(&*rlib), false)
                            {
                                invalidate_writable_cache(handle);
                                return json_err_str(&e.to_string());
                            }
                        }
                        handle.mark_self_write();
                        let suspend_err = {
                            let rlib = handle.read_lib();
                            if let Some(ref mtx) = rlib.store {
                                let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                                store.suspend().err()
                            } else {
                                None
                            }
                        };
                        if let Some(e) = suspend_err {
                            invalidate_writable_cache(handle);
                            return json_err_str(&format!(
                                "pack.import: failed to suspend store: {e}"
                            ));
                        }
                    }

                    enum PackImportOut {
                        Trove(trove_migrate::TroveUnpackReport),
                        Eagle(trove_migrate::EaglePackReport),
                    }
                    let import_res = if is_trove {
                        unpack_trovepack_to_trovelib(
                            &src_path,
                            &dst_path,
                            TroveUnpackOptions {
                                merge_into_existing: merge,
                                dry_run,
                            },
                        )
                        .map(PackImportOut::Trove)
                    } else {
                        import_eaglepack_to_trovelib(
                            &src_path,
                            &dst_path,
                            MigrationOptions {
                                dry_run,
                                ..Default::default()
                            },
                        )
                        .map(PackImportOut::Eagle)
                    };

                    if target_is_current && !dry_run {
                        let _ = {
                            let rlib = handle.read_lib();
                            if let Some(ref mtx) = rlib.store {
                                let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                                store.resume()
                            } else {
                                Ok(ResumeOutcome {
                                    resumed: false,
                                    inode_changed: false,
                                    data_version_changed: false,
                                    has_sync_conflict: false,
                                    conflict_files: Vec::new(),
                                    data_version: 0,
                                })
                            }
                        };
                    }

                    match import_res {
                        Ok(out) => {
                            let reloaded = if target_is_current && !dry_run {
                                handle.mark_self_write();
                                reload_under_write_lock(handle)
                            } else {
                                false
                            };
                            let lib_rev = handle.read_lib().rev;
                            let data = match out {
                                PackImportOut::Trove(rep) => json!({
                                    "ok": rep.ok,
                                    "kind": "trovepack",
                                    "dryRun": rep.dry_run,
                                    "srcPath": rep.src_path,
                                    "dstPath": rep.dst_path,
                                    "mergedIntoCurrent": target_is_current && !rep.dry_run,
                                    "createdNewLibrary": rep.created_new_library,
                                    "imported": rep.item_count,
                                    "skipped": 0,
                                    "folders": rep.folder_count,
                                    "totalBytes": rep.total_bytes,
                                    "elapsedMs": rep.elapsed_ms,
                                    "reloaded": reloaded,
                                    "libRev": lib_rev,
                                }),
                                PackImportOut::Eagle(rep) => json!({
                                    "ok": rep.ok,
                                    "kind": "eaglepack",
                                    "dryRun": rep.dry_run,
                                    "srcPath": rep.src_path,
                                    "dstPath": rep.dst_path,
                                    "mergedIntoCurrent": target_is_current && !rep.dry_run,
                                    "createdNewLibrary": rep.created_new_library,
                                    "imported": rep.imported_items,
                                    "skipped": rep.skipped_items,
                                    "folders": rep.folders_created,
                                    "totalBytes": rep.total_bytes,
                                    "elapsedMs": rep.elapsed_ms,
                                    "reloaded": reloaded,
                                    "libRev": lib_rev,
                                }),
                            };
                            return json_ok_str(data);
                        }
                        Err(e) => {
                            if target_is_current && !dry_run {
                                invalidate_writable_cache(handle);
                            }
                            return json_err_str(&e.to_string());
                        }
                    }
                }
                _ => {}
            }

            {
                let rlib = handle.read_lib();
                if rlib.mode == LibraryMode::EagleLegacy || rlib.store.is_none() {
                    return json_err_str("workflow_mutate 仅支持原生 .trovelib / 原位库");
                }
                if rlib.is_offline_readonly {
                    invalidate_writable_cache(handle);
                    return json_err_str("拒绝写入：当前原位库处于离线只读预览态");
                }
                if let Some(ref mtx) = rlib.store {
                    let s = mtx.lock().unwrap_or_else(|e| e.into_inner());
                    if s.has_sync_conflict() {
                        invalidate_writable_cache(handle);
                        return json_err_str(&format!(
                            "拒绝写入：检测到云同步冲突副本（{}），当前库已进入冲突只读保护态",
                            s.sync_conflict_files().join(", ")
                        ));
                    }
                    if !s.is_writable() {
                        invalidate_writable_cache(handle);
                        return json_err_str("拒绝写入：当前库处于只读保护态");
                    }
                }
                if let Err(e) = ensure_writable_for_lib(&rlib.path, Some(&*rlib), false) {
                    invalidate_writable_cache(handle);
                    return json_err_str(&e.to_string());
                }
            }

            handle.mark_self_write();
            let op_low = op.trim().to_ascii_lowercase();
            enum WorkflowMutateOutcome {
                Revision {
                    data: Value,
                    touched_asset_ids: Vec<String>,
                    history: Option<trove_store::HistoryState>,
                    sync_safe_mode: bool,
                    xmp_mode: String,
                },
                Standard {
                    rep: trove_store::MutationReport,
                    extra_result: Option<Value>,
                    sync_safe_mode: bool,
                    xmp_mode: String,
                    ap_sync_state: Option<Value>,
                },
            }
            let mutate_res = {
                let rlib = handle.read_lib();
                let Some(ref mtx) = rlib.store else {
                    return json_err_str("store unavailable");
                };
                let mut store = mtx.lock().unwrap_or_else(|e| e.into_inner());
                if let Some(rev_res) = store.revisions_workflow_mutate_json(op, payload_json) {
                    rev_res.map(|(data, touched_asset_ids)| WorkflowMutateOutcome::Revision {
                        data,
                        touched_asset_ids,
                        history: store.history_state().ok(),
                        sync_safe_mode: store.is_sync_safe_mode(),
                        xmp_mode: store.xmp_mode().as_str().to_string(),
                    })
                } else {
                    store
                        .workflow_mutate_with_result_json(op, payload_json)
                        .map(|(rep, extra_result)| {
                            let sync_safe_mode = store.is_sync_safe_mode();
                            let xmp_mode = store.xmp_mode().as_str().to_string();
                            let ap_sync_state = if op_low == "apple_photos.reconcile_removals" {
                                store.apple_photos_persisted_sync_state_json()
                            } else {
                                None
                            };
                            WorkflowMutateOutcome::Standard {
                                rep,
                                extra_result,
                                sync_safe_mode,
                                xmp_mode,
                                ap_sync_state,
                            }
                        })
                }
            };

            match mutate_res {
                Ok(WorkflowMutateOutcome::Revision {
                    mut data,
                    touched_asset_ids,
                    history,
                    sync_safe_mode,
                    xmp_mode,
                }) => {
                    handle.mark_self_write();
                    let lib_rev = {
                        let mut w = handle.write_lib();
                        if !touched_asset_ids.is_empty() {
                            w.sync_from_store_delta(&touched_asset_ids, false, history.clone());
                            w.rev
                        } else {
                            if let Some(h) = history.clone() {
                                w.history_state = h;
                            }
                            w.rev += 1;
                            w.rev
                        }
                    };
                    if let Some(m) = data.as_object_mut() {
                        m.insert("op".to_string(), json!(op_low));
                        m.insert("touchedAssetIds".to_string(), json!(touched_asset_ids));
                        if let Some(h) = history {
                            m.insert("history".to_string(), json!(h));
                        }
                        m.insert("syncSafeMode".to_string(), json!(sync_safe_mode));
                        m.insert("xmpMode".to_string(), json!(xmp_mode));
                        m.insert("libRev".to_string(), json!(lib_rev));
                    }
                    into_c_string(
                        json!({
                            "status": "success",
                            "data": data,
                        })
                        .to_string(),
                    )
                }
                Ok(WorkflowMutateOutcome::Standard {
                    rep,
                    extra_result,
                    sync_safe_mode,
                    xmp_mode,
                    ap_sync_state,
                }) => {
                    handle.mark_self_write();
                    let is_library_config_op = matches!(
                        op_low.as_str(),
                        "library.set_sync_safe_mode"
                            | "set_sync_safe_mode"
                            | "library.set_xmp_mode"
                            | "set_xmp_mode"
                            | "library.ensure_fts_index"
                            | "ensure_fts_index"
                    );
                    if is_library_config_op {
                        invalidate_writable_cache(handle);
                    }
                    let meta_changed = !rep.touched_folder_ids.is_empty()
                        || op_low.starts_with("folder_blueprint")
                        || op_low.starts_with("doc.")
                        || op_low.starts_with("vault_folders.")
                        || op_low == "apple_photos.configure"
                        || op_low == "apple_photos.sync_albums";
                    let lib_rev = {
                        let mut w = handle.write_lib();
                        if is_library_config_op {
                            w.refresh_sync_state();
                        }
                        if op_low == "ocr.clear" && rep.touched_asset_ids.is_empty() {
                            w.set_ocr_map(HashMap::new());
                            w.history_state = rep.history.clone();
                            w.rev
                        } else if !rep.touched_asset_ids.is_empty() || meta_changed {
                            w.sync_from_store_delta(
                                &rep.touched_asset_ids,
                                meta_changed,
                                Some(rep.history.clone()),
                            );
                            w.rev
                        } else {
                            w.history_state = rep.history.clone();
                            w.rev += 1;
                            w.rev
                        }
                    };
                    let mut data = json!({
                        "seq": rep.seq,
                        "op": rep.op,
                        "label": rep.label,
                        "touchedAssetIds": rep.touched_asset_ids,
                        "touchedFolderIds": rep.touched_folder_ids,
                        "history": rep.history,
                        "syncSafeMode": sync_safe_mode,
                        "xmpMode": xmp_mode,
                        "libRev": lib_rev,
                    });
                    if let Some(Value::Object(extra_map)) = extra_result {
                        if let Some(m) = data.as_object_mut() {
                            for (k, v) in extra_map {
                                m.insert(k, v);
                            }
                        }
                    }
                    if op_low == "apple_photos.reconcile_removals" {
                        if let Some(m) = data.as_object_mut() {
                            m.insert("removed".to_string(), json!(rep.touched_asset_ids.len()));
                            if let Some(st) = ap_sync_state {
                                m.insert("syncState".to_string(), st);
                            }
                        }
                    }
                    let out = json!({
                        "status": "success",
                        "data": data,
                    });
                    into_c_string(out.to_string())
                }
                Err(e) => {
                    invalidate_writable_cache(handle);
                    json_err_str(&e.to_string())
                }
            }
        },
    )
}

#[cfg(test)]
mod icloud_sync_ffi_tests {
    use super::*;
    use crate::{
        trove_action_run_json, trove_lib_free, trove_lib_open, trove_lib_summary_json,
        trove_string_free,
    };
    use std::ffi::{CStr, CString};
    use std::time::{SystemTime, UNIX_EPOCH};

    unsafe fn take_json(ptr: *mut c_char) -> Value {
        assert!(!ptr.is_null());
        let s = CStr::from_ptr(ptr).to_str().unwrap().to_string();
        trove_string_free(ptr);
        serde_json::from_str(&s).unwrap_or_else(|e| panic!("invalid json `{s}`: {e}"))
    }

    #[test]
    fn ffi_zero_slot_sync_control_plane_probe_summary_conflict_and_export_preflight() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_ffi_icloud_{}_{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&base).unwrap();

        // 1. `trove_lib_create_managed_json` returns current SCHEMA_VERSION and honors JSON syncSafeMode option
        let lib_dir = base.join("FfiSync.trovelib");
        let p_c = CString::new(lib_dir.to_string_lossy().as_ref()).unwrap();
        let opts_c = CString::new(r#"{"name":"FfiSync","syncSafeMode":true}"#).unwrap();
        let created = unsafe { take_json(trove_lib_create_managed_json(p_c.as_ptr(), opts_c.as_ptr())) };
        assert_eq!(created["status"], json!("success"), "{created}");
        assert_eq!(created["data"]["formatVersion"], json!(trove_store::SCHEMA_VERSION));
        assert_eq!(created["data"]["syncSafeMode"], json!(true));

        // 2. Open library via C-ABI and import 2 items (then evict 1 via `.icloud` placeholder)
        let lib = trove_lib_open(p_c.as_ptr(), std::ptr::null());
        assert!(!lib.is_null());

        let img1 = base.join("one.png");
        let img2 = base.join("two.png");
        let mut png = Vec::new();
        png.extend_from_slice(b"\x89PNG\r\n\x1a\n");
        png.extend_from_slice(&13u32.to_be_bytes());
        png.extend_from_slice(b"IHDR");
        png.extend_from_slice(&8u32.to_be_bytes());
        png.extend_from_slice(&8u32.to_be_bytes());
        png.extend_from_slice(&[8, 2, 0, 0, 0]);
        png.extend_from_slice(&[0u8; 4]);
        std::fs::write(&img1, &png).unwrap();
        std::fs::write(&img2, &png).unwrap();

        // Set runtime device info (zero DB write yet!)
        let op_dev = CString::new("sync.set_device_info").unwrap();
        let pl_dev = CString::new(r#"{"deviceId":"dev-ffi-1","hostName":"TestMac"}"#).unwrap();
        let dev_res = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_dev.as_ptr(),
                pl_dev.as_ptr(),
            ))
        };
        assert_eq!(dev_res["status"], json!("success"));
        assert_eq!(dev_res["data"]["ok"], json!(true));

        // Import files (writes to DB, persisting last_writer_* in library_meta!)
        let act_imp = CString::new("import.files").unwrap();
        let imp_params = CString::new(
            json!({"paths": [img1.to_string_lossy(), img2.to_string_lossy()]}).to_string(),
        )
        .unwrap();
        let imp_res = unsafe {
            take_json(trove_action_run_json(
                lib,
                act_imp.as_ptr(),
                imp_params.as_ptr(),
                false,
                std::ptr::null(),
            ))
        };
        assert_eq!(imp_res["status"], json!("success"), "{imp_res}");
        let ids: Vec<String> = imp_res["data"]["ids"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_str().unwrap().to_string())
            .collect();
        assert_eq!(ids.len(), 2);

        // Evict first item's media file into `.icloud` placeholder
        let first_orig = {
            let h = unsafe { &*lib };
            let r = h.read_lib();
            let idx = r.id_to_idx[&ids[0]];
            r.records[idx].original.clone().unwrap()
        };
        let ph = trove_store::icloud_placeholder_path_for(&first_orig).unwrap();
        std::fs::remove_file(&first_orig).unwrap();
        std::fs::write(&ph, b"bplist").unwrap();

        // 3. `workflow_get("sync_status")` & `workflow_get("sync_dataless_stats")`
        let sec_status = CString::new("sync_status").unwrap();
        let st_json = unsafe { take_json(trove_lib_workflow_get_json(lib, sec_status.as_ptr())) };
        assert_eq!(st_json["status"], json!("success"));
        assert_eq!(st_json["data"]["syncSafeMode"], json!(true));
        assert_eq!(st_json["data"]["storeSuspended"], json!(false));
        assert_eq!(st_json["data"]["isCatalogDataless"], json!(false));
        assert_eq!(st_json["data"]["lastWriterDevice"], json!("dev-ffi-1"));
        assert_eq!(st_json["data"]["lastWriterHost"], json!("TestMac"));
        assert!(st_json["data"]["lastWriterTsMs"].as_i64().is_some());

        let sec_dl = CString::new("sync_dataless_stats").unwrap();
        let dl_json = unsafe { take_json(trove_lib_workflow_get_json(lib, sec_dl.as_ptr())) };
        assert_eq!(dl_json["status"], json!("success"));
        assert_eq!(dl_json["data"]["evictedCount"], json!(1));
        assert_eq!(dl_json["data"]["localCount"], json!(1));
        assert_eq!(dl_json["data"]["evictedItemIds"][0], json!(ids[0]));
        assert_eq!(dl_json["data"]["truncated"], json!(false));

        // 4. `summary_json` & `probe_json` additive fields
        let sum_json = unsafe { take_json(trove_lib_summary_json(lib)) };
        assert_eq!(sum_json["storeSuspended"], json!(false));
        assert_eq!(sum_json["isCatalogDataless"], json!(false));
        assert_eq!(sum_json["lastWriterDevice"], json!("dev-ffi-1"));
        assert_eq!(sum_json["lastWriterHost"], json!("TestMac"));
        assert!(sum_json["dataVersion"].as_i64().is_some());

        let probe_json = unsafe { take_json(trove_lib_probe_json(p_c.as_ptr(), std::ptr::null())) };
        assert_eq!(probe_json["isCatalogDataless"], json!(false));
        assert_eq!(probe_json["storeSuspended"], json!(false));
        assert_eq!(probe_json["lastWriterDevice"], json!("dev-ffi-1"));
        assert_eq!(probe_json["lastWriterHost"], json!("TestMac"));

        // 5. `export.transform` dry-run returns `datalessItems` & `datalessBytes`
        let act_exp = CString::new("export.transform").unwrap();
        let out_dir = base.join("exp_out");
        std::fs::create_dir_all(&out_dir).unwrap();
        let exp_params = CString::new(
            json!({
                "out_dir": out_dir.to_string_lossy(),
                "ids": ids,
                "format": "original",
                "force": false
            })
            .to_string(),
        )
        .unwrap();
        let exp_dry = unsafe {
            take_json(trove_action_run_json(
                lib,
                act_exp.as_ptr(),
                exp_params.as_ptr(),
                true,
                std::ptr::null(),
            ))
        };
        assert_eq!(exp_dry["status"], json!("success"), "{exp_dry}");
        assert_eq!(exp_dry["data"]["datalessItems"].as_array().unwrap().len(), 1);
        assert_eq!(exp_dry["data"]["datalessItems"][0]["id"], json!(ids[0]));
        assert!(exp_dry["data"]["datalessBytes"].as_u64().unwrap() > 0);

        // 6. `sync.suspend_store` -> external DB insert -> `sync.resume_store` reloads cleanly!
        let op_susp = CString::new("sync.suspend_store").unwrap();
        let op_res = CString::new("sync.resume_store").unwrap();
        let empty = CString::new("{}").unwrap();
        let s_res = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_susp.as_ptr(),
                empty.as_ptr(),
            ))
        };
        assert_eq!(s_res["status"], json!("success"));
        assert_eq!(s_res["data"]["suspended"], json!(true));

        // Normal mutation while suspended MUST be rejected!
        let op_wf = CString::new("shelf.set").unwrap();
        let pl_wf = CString::new(r#"{"items":[]}"#).unwrap();
        let blocked = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_wf.as_ptr(),
                pl_wf.as_ptr(),
            ))
        };
        assert_eq!(blocked["status"], json!("error"));

        // External write while suspended (via a separate Store handle simulating another device)
        {
            let mut ext_store = Store::open_managed(&lib_dir).unwrap();
            let ext_asset = trove_store::AssetUpsert {
                asset: trove_store::AssetRow {
                    id: "EXT99".into(),
                    root_id: "managed".into(),
                    rel_path: "00/EXT99__ext.png".into(),
                    fs_dev: None,
                    fs_ino: None,
                    content_prefix_sha1: None,
                    content_sha256: None,
                    name: "ExtItem".into(),
                    ext: "png".into(),
                    mime: Some("image/png".into()),
                    width: Some(8.0),
                    height: Some(8.0),
                    size_bytes: 10,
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
                folder_ids: vec![],
                tags: vec![],
                shadow_tags: vec![],
                exif: None,
                ai_meta: None,
                ocr: None,
                person_ids: vec![],
            };
            ext_store.upsert_assets_batch(&[ext_asset], "ext").unwrap();
        }
        let r_res = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_res.as_ptr(),
                empty.as_ptr(),
            ))
        };
        assert_eq!(r_res["status"], json!("success"), "{r_res}");
        assert_eq!(r_res["data"]["resumed"], json!(true));
        assert_eq!(r_res["data"]["dataVersionChanged"], json!(true));
        assert_eq!(r_res["data"]["reloaded"], json!(true));
        assert_eq!(r_res["data"]["itemCount"], json!(3));

        // 7. `conflict.inspect` & `conflict.resolve` with `extraConflictPaths` + `keep_both`
        let extra_db = base.join("staged_conflict.sqlite");
        std::fs::copy(lib_dir.join("catalog.sqlite"), &extra_db).unwrap();
        let act_ci = CString::new("conflict.inspect").unwrap();
        let ci_params =
            CString::new(json!({"extraConflictPaths": [extra_db.to_string_lossy()]}).to_string())
                .unwrap();
        let ci_res = unsafe {
            take_json(trove_action_run_json(
                lib,
                act_ci.as_ptr(),
                ci_params.as_ptr(),
                false,
                std::ptr::null(),
            ))
        };
        assert_eq!(ci_res["status"], json!("success"), "{ci_res}");
        assert_eq!(ci_res["data"]["hasConflict"], json!(true));
        assert_eq!(ci_res["data"]["sqliteDiffs"].as_array().unwrap().len(), 1);

        let act_cr = CString::new("conflict.resolve").unwrap();
        let cr_params = CString::new(
            json!({
                "strategy": "keep_both",
                "extraConflictPaths": [extra_db.to_string_lossy()]
            })
            .to_string(),
        )
        .unwrap();
        let cr_res = unsafe {
            take_json(trove_action_run_json(
                lib,
                act_cr.as_ptr(),
                cr_params.as_ptr(),
                false,
                std::ptr::null(),
            ))
        };
        assert_eq!(cr_res["status"], json!("success"), "{cr_res}");
        assert_eq!(cr_res["data"]["strategy"], json!("keep_both"));
        assert!(cr_res["data"]["remainingConflicts"].as_array().unwrap().is_empty());

        // 8. `sync.reopen_if_replaced` when unchanged returns reloaded=false;
        //    when externally modified or atomically replaced WITHOUT prior `suspend`,
        //    preserves `dataVersionChanged` / `inodeChanged` accurately!
        let op_reopen = CString::new("sync.reopen_if_replaced").unwrap();
        let ro_res = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_reopen.as_ptr(),
                empty.as_ptr(),
            ))
        };
        assert_eq!(ro_res["status"], json!("success"), "{ro_res}");
        assert_eq!(ro_res["data"]["reloaded"], json!(false));
        assert_eq!(ro_res["data"]["inodeChanged"], json!(false));
        assert_eq!(ro_res["data"]["dataVersionChanged"], json!(false));

        // 8b. External in-place DB write while handle is live (not suspended)
        {
            let mut ext_store = Store::open_managed(&lib_dir).unwrap();
            let ext_asset = trove_store::AssetUpsert {
                asset: trove_store::AssetRow {
                    id: "EXT100".into(),
                    root_id: "managed".into(),
                    rel_path: "00/EXT100__ext2.png".into(),
                    fs_dev: None,
                    fs_ino: None,
                    content_prefix_sha1: None,
                    content_sha256: None,
                    name: "ExtItem2".into(),
                    ext: "png".into(),
                    mime: Some("image/png".into()),
                    width: Some(8.0),
                    height: Some(8.0),
                    size_bytes: 10,
                    duration_sec: None,
                    btime_ms: 1001,
                    mtime_ms: 1001,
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
            };
            ext_store.upsert_assets_batch(&[ext_asset], "ext2").unwrap();
        }
        let ro_upd = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_reopen.as_ptr(),
                empty.as_ptr(),
            ))
        };
        assert_eq!(ro_upd["status"], json!("success"), "{ro_upd}");
        assert_eq!(ro_upd["data"]["reloaded"], json!(true), "{ro_upd}");
        assert_eq!(ro_upd["data"]["dataVersionChanged"], json!(true), "{ro_upd}");
        assert_eq!(ro_upd["data"]["itemCount"], json!(4), "{ro_upd}");

        // 8c. External atomic file replacement (new inode) while handle is live (not suspended)
        {
            let tmp_db = lib_dir.join(".tmp_replace_ffi.sqlite");
            std::fs::copy(lib_dir.join("catalog.sqlite"), &tmp_db).unwrap();
            std::fs::rename(&tmp_db, lib_dir.join("catalog.sqlite")).unwrap();
        }
        let ro_ino = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_reopen.as_ptr(),
                empty.as_ptr(),
            ))
        };
        assert_eq!(ro_ino["status"], json!("success"), "{ro_ino}");
        assert_eq!(ro_ino["data"]["reloaded"], json!(true), "{ro_ino}");
        assert_eq!(ro_ino["data"]["inodeChanged"], json!(true), "{ro_ino}");

        trove_lib_free(lib);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn ffi_apple_photos_zero_slot_sync_uri_cloud_stats_and_probe() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_ffi_ap_{}_{nanos}",
            std::process::id()
        ));
        let sentinel = base.join("apple-photos-mount");
        let state_dir = base.join("state");
        std::fs::create_dir_all(&sentinel).unwrap();
        std::fs::create_dir_all(&state_dir).unwrap();

        let root_c = CString::new(sentinel.to_string_lossy().as_ref()).unwrap();
        let state_c = CString::new(state_dir.to_string_lossy().as_ref()).unwrap();
        let opts_c =
            CString::new(r#"{"name":"Apple 照片","initialScan":false,"ignoreGlobs":["**"]}"#)
                .unwrap();
        let lib = trove_lib_open_inplace(root_c.as_ptr(), state_c.as_ptr(), opts_c.as_ptr());
        assert!(!lib.is_null());

        let op_cfg = CString::new("apple_photos.configure").unwrap();
        let pl_cfg = CString::new(r#"{"name":"Apple 照片"}"#).unwrap();
        let r_cfg = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_cfg.as_ptr(),
                pl_cfg.as_ptr(),
            ))
        };
        assert_eq!(r_cfg["status"], json!("success"), "{r_cfg}");

        let op_alb = CString::new("apple_photos.sync_albums").unwrap();
        let pl_alb = CString::new(
            json!({
                "albums": [
                    {"id": "apf_fav", "name": "个人收藏", "fsRelDir": "apple-photos://smart/favorites", "sortOrder": 0}
                ]
            })
            .to_string(),
        )
        .unwrap();
        let r_alb = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_alb.as_ptr(),
                pl_alb.as_ptr(),
            ))
        };
        assert_eq!(r_alb["status"], json!("success"), "{r_alb}");

        let op_batch = CString::new("apple_photos.sync_batch").unwrap();
        let pl_batch = CString::new(
            json!({
                "items": [
                    {
                        "id": "ap_local_1",
                        "localId": "LOCAL-UUID-1/L0/001",
                        "name": "IMG_0001",
                        "ext": "heic",
                        "width": 4032.0,
                        "height": 3024.0,
                        "sizeBytes": 4200000,
                        "isCloudOnly": false,
                        "hasAdjustments": true,
                        "isLivePhoto": true,
                        "albumIds": ["apf_fav"]
                    },
                    {
                        "id": "ap_cloud_2",
                        "localId": "CLOUD-UUID-2/L0/001",
                        "name": "VID_0002",
                        "ext": "mov",
                        "width": 1920.0,
                        "height": 1080.0,
                        "sizeBytes": 64000000,
                        "durationSec": 8.0,
                        "isCloudOnly": true,
                        "isVideo": true,
                        "albumIds": []
                    }
                ]
            })
            .to_string(),
        )
        .unwrap();
        let r_batch = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_batch.as_ptr(),
                pl_batch.as_ptr(),
            ))
        };
        assert_eq!(r_batch["status"], json!("success"), "{r_batch}");

        let summary = unsafe { take_json(trove_lib_summary_json(lib)) };
        assert_eq!(summary["sourceProvider"], json!("apple_photos"), "{summary}");
        assert_eq!(summary["itemCount"], json!(2), "{summary}");

        // Verify original_path preserves apple-photos:// URI verbatim and detail_json has applePhotos
        let mut found_local = false;
        for idx in 0..2u32 {
            let p_ptr = crate::trove_item_original_path(lib, idx);
            assert!(!p_ptr.is_null());
            let p_str = unsafe { CStr::from_ptr(p_ptr).to_str().unwrap().to_string() };
            trove_string_free(p_ptr);
            assert!(p_str.starts_with("apple-photos://asset/"), "{p_str}");
            if p_str.contains("LOCAL-UUID-1") {
                found_local = true;
                let det = unsafe { take_json(crate::trove_item_detail_json(lib, idx)) };
                assert_eq!(det["applePhotos"]["hasAdjustments"], json!(true), "{det}");
                assert_eq!(det["applePhotos"]["isCloudOnly"], json!(false), "{det}");
            }
        }
        assert!(found_local);

        // Verify sync_dataless_stats reports cloud-only Apple Photos items
        let sec_dl = CString::new("sync_dataless_stats").unwrap();
        let dl = unsafe { take_json(trove_lib_workflow_get_json(lib, sec_dl.as_ptr())) };
        assert_eq!(dl["status"], json!("success"), "{dl}");
        assert_eq!(dl["data"]["evictedCount"], json!(1), "{dl}");
        assert_eq!(dl["data"]["localCount"], json!(1), "{dl}");

        // Verify reconcile_paths is a safe no-op
        let rec = unsafe {
            take_json(trove_lib_reconcile_paths_json(
                lib,
                std::ptr::null(),
                true,
            ))
        };
        assert_eq!(rec["status"], json!("success"), "{rec}");
        assert_eq!(rec["data"]["missing"], json!(0), "{rec}");

        // Verify probe reports sourceProvider = apple_photos
        let probed = unsafe { take_json(trove_lib_probe_json(root_c.as_ptr(), state_c.as_ptr())) };
        assert_eq!(probed["sourceProvider"], json!("apple_photos"), "{probed}");

        // Verify incremental reconcile_removals returns `removed` + recomputed `syncState` + `changeTokenBase64`
        let op_rec = CString::new("apple_photos.reconcile_removals").unwrap();
        let pl_rec = CString::new(
            json!({
                "removedAssetIds": ["ap_cloud_2"],
                "recomputeStats": true,
                "syncState": {
                    "lastSyncMs": 1700000010000_i64,
                    "changeTokenBase64": "FFI_TOKEN_1=="
                }
            })
            .to_string(),
        )
        .unwrap();
        let r_rec = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_rec.as_ptr(),
                pl_rec.as_ptr(),
            ))
        };
        assert_eq!(r_rec["status"], json!("success"), "{r_rec}");
        assert_eq!(r_rec["data"]["removed"], json!(1), "{r_rec}");
        assert_eq!(
            r_rec["data"]["touchedAssetIds"],
            json!(["ap_cloud_2"]),
            "{r_rec}"
        );
        assert_eq!(
            r_rec["data"]["syncState"]["changeTokenBase64"],
            json!("FFI_TOKEN_1=="),
            "{r_rec}"
        );
        assert_eq!(r_rec["data"]["syncState"]["totalCount"], json!(1), "{r_rec}");
        assert_eq!(r_rec["data"]["syncState"]["localCount"], json!(1), "{r_rec}");
        assert_eq!(
            r_rec["data"]["syncState"]["cloudOnlyCount"],
            json!(0),
            "{r_rec}"
        );
        assert_eq!(
            r_rec["data"]["syncState"]["localBytes"],
            json!(4200000),
            "{r_rec}"
        );
        assert_eq!(
            r_rec["data"]["syncState"]["cloudOnlyBytes"],
            json!(0),
            "{r_rec}"
        );

        trove_lib_free(lib);
        let _ = std::fs::remove_dir_all(&base);
    }

    #[test]
    fn ffi_v4_grouped_sections_and_pack_import_merge_and_standalone() {
        use crate::{
            trove_layout_compute_v4, trove_lib_item_count, trove_lib_set_view_meta_json,
            trove_query_free, trove_query_run_v2, TroveCardRectV4, TroveLayoutParamsV3,
            TroveLayoutSummaryV4,
        };

        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_ffi_v4_pack_{}_{nanos}",
            std::process::id()
        ));
        std::fs::create_dir_all(&base).unwrap();

        // 1. Build a source .trovelib with 2 items (.png + .jpg) and pack into .trovepack
        let src_lib_dir = base.join("SrcPack.trovelib");
        let mut src_store = Store::create_managed(&src_lib_dir, "SrcPack").unwrap();
        let png_bytes = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR\x00\x00\x00\x01\x00\x00\x00\x01\x08\x02\x00\x00\x00\x90wS\xde";
        let media_00 = src_lib_dir.join("media").join("00");
        std::fs::create_dir_all(&media_00).unwrap();
        std::fs::write(media_00.join("PK1__one.png"), png_bytes).unwrap();
        std::fs::write(media_00.join("PK2__two.mp4"), b"\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom").unwrap();
        let mk_row = |id: &str, name: &str, ext: &str| trove_store::AssetUpsert {
            asset: trove_store::AssetRow {
                id: id.into(),
                root_id: "managed".into(),
                rel_path: format!("00/{id}__{name}.{ext}"),
                fs_dev: None,
                fs_ino: None,
                content_prefix_sha1: None,
                content_sha256: None,
                name: name.into(),
                ext: ext.into(),
                mime: None,
                width: Some(200.0),
                height: Some(200.0),
                size_bytes: 32,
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
            folder_ids: vec![],
            tags: vec![],
            shadow_tags: vec![],
            exif: None,
            ai_meta: None,
            ocr: None,
            person_ids: vec![],
        };
        src_store
            .upsert_assets_batch(
                &[
                    mk_row("PK1", "one", "png"),
                    mk_row("PK2", "two", "mp4"),
                ],
                "seed",
            )
            .unwrap();
        drop(src_store);

        let pack_path = base.join("sample.trovepack");
        trove_migrate::pack_trovelib_to_trovepack(
            &src_lib_dir,
            &pack_path,
            trove_migrate::TrovePackOptions::default(),
        )
        .unwrap();

        // 2. Open an empty destination .trovelib via C-ABI and run `pack.import` to merge into active lib
        let dst_lib_dir = base.join("ActiveDst.trovelib");
        let dst_c = CString::new(dst_lib_dir.to_string_lossy().as_ref()).unwrap();
        let name_c = CString::new("ActiveDst").unwrap();
        let created = unsafe { take_json(trove_lib_create_managed_json(dst_c.as_ptr(), name_c.as_ptr())) };
        assert_eq!(created["status"], json!("success"), "{created}");

        let lib = trove_lib_open(dst_c.as_ptr(), std::ptr::null());
        assert!(!lib.is_null());
        assert_eq!(trove_lib_item_count(lib), 0);

        let op_pack = CString::new("pack.import").unwrap();
        let pl_dry = CString::new(
            json!({"path": pack_path.to_string_lossy(), "dryRun": true}).to_string(),
        )
        .unwrap();
        let r_dry = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_pack.as_ptr(),
                pl_dry.as_ptr(),
            ))
        };
        assert_eq!(r_dry["status"], json!("success"), "{r_dry}");
        assert_eq!(r_dry["data"]["kind"], json!("trovepack"));
        assert_eq!(r_dry["data"]["imported"], json!(2));
        assert_eq!(r_dry["data"]["reloaded"], json!(false));
        assert_eq!(trove_lib_item_count(lib), 0);

        let pl_merge = CString::new(
            json!({"path": pack_path.to_string_lossy(), "merge": true}).to_string(),
        )
        .unwrap();
        let r_merge = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_pack.as_ptr(),
                pl_merge.as_ptr(),
            ))
        };
        assert_eq!(r_merge["status"], json!("success"), "{r_merge}");
        assert_eq!(r_merge["data"]["ok"], json!(true));
        assert_eq!(r_merge["data"]["mergedIntoCurrent"], json!(true));
        assert_eq!(r_merge["data"]["reloaded"], json!(true));
        assert_eq!(r_merge["data"]["imported"], json!(2));
        assert_eq!(trove_lib_item_count(lib), 2);

        // Standalone unpack to a separate dstPath via `pack.import`
        let standalone_dst = base.join("StandaloneOut.trovelib");
        let pl_sa = CString::new(
            json!({
                "path": pack_path.to_string_lossy(),
                "dstPath": standalone_dst.to_string_lossy(),
                "merge": false
            })
            .to_string(),
        )
        .unwrap();
        let r_sa = unsafe {
            take_json(trove_lib_workflow_mutate_json(
                lib,
                op_pack.as_ptr(),
                pl_sa.as_ptr(),
            ))
        };
        assert_eq!(r_sa["status"], json!("success"), "{r_sa}");
        assert_eq!(r_sa["data"]["mergedIntoCurrent"], json!(false));
        assert_eq!(r_sa["data"]["createdNewLibrary"], json!(true));
        assert_eq!(r_sa["data"]["imported"], json!(2));
        assert!(standalone_dst.join("catalog.sqlite").is_file());

        // 3. Test V4 grouped section headers via `trove_layout_compute_v4` + `layout_v4_sections`
        let q = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            std::ptr::null(),
            false,
            false,
            false,
            false,
            false,
            0,
        );
        assert!(!q.is_null());

        let mut rects = vec![
            TroveCardRectV4 {
                item_uid: 0,
                y: 0.0,
                item_idx: 0,
                x: 0.0,
                w: 0.0,
                h: 0.0,
                aspect: 1.0,
                duration: 0.0,
                width_px: 0,
                height_px: 0,
                media_flags: 0,
                ext_code: 0,
                stack_count: 0,
                thumb_max_dim: 0,
                r: 0,
                g: 0,
                b: 0,
                has_thumb: 0,
                star: 0,
                is_deleted: 0,
                media_kind: 0,
                flags: 0,
                triage_flag: 0,
                focal_x: 128,
                focal_y: 128,
                rotation_q: 0,
                domain_repr: 0,
                grammar_compound: 0,
            };
            4
        ];
        let mut summary = TroveLayoutSummaryV4 {
            total_height: 0.0,
            total_count: 0,
            written_count: 0,
            cols: 1,
        };
        let params_grouped = TroveLayoutParamsV3 {
            viewport_w: 1000.0,
            card_w: 200.0,
            gap_x: 16.0,
            gap_y: 16.0,
            caption_h: 24.0,
            pad_x: 16.0,
            pad_top: 12.0,
            pad_bottom: 24.0,
            section_header_h: 34.0,
            mode: 1,
            group_by_code: 6, // TROVE_GROUP_BY_FORMAT (png + jpg -> 2 sections)
            _pad: [0, 0],
        };
        let n = trove_layout_compute_v4(
            lib,
            q,
            &params_grouped,
            rects.as_mut_ptr(),
            rects.len(),
            &mut summary,
        );
        assert_eq!(n, 2);

        let sec_key = CString::new("layout_v4_sections").unwrap();
        let secs_json = unsafe { take_json(trove_lib_workflow_get_json(lib, sec_key.as_ptr())) };
        assert_eq!(secs_json["status"], json!("success"), "{secs_json}");
        let secs = secs_json["data"]["sections"].as_array().unwrap();
        assert_eq!(secs.len(), 2, "{secs_json}");
        assert_eq!(secs[0]["y64"].as_f64().unwrap(), 12.0);
        assert_eq!(secs[0]["h"].as_f64().unwrap(), 34.0);
        assert_eq!(secs[0]["collapsed"], json!(false));
        let first_idx = secs[0]["firstRectIdx"].as_u64().unwrap() as usize;
        assert!((rects[first_idx].y - (12.0 + 34.0 + 6.0)).abs() < 1e-6);

        // Collapse first section key and confirm collapsed=true & reduced rect count
        let first_key = secs[0]["key"].as_str().unwrap();
        let cg_c = CString::new(json!([first_key]).to_string()).unwrap();
        trove_lib_set_view_meta_json(lib, cg_c.as_ptr(), std::ptr::null(), std::ptr::null());
        let n_col = trove_layout_compute_v4(
            lib,
            q,
            &params_grouped,
            rects.as_mut_ptr(),
            rects.len(),
            &mut summary,
        );
        assert_eq!(n_col, 1);
        let secs_col = unsafe { take_json(trove_lib_workflow_get_json(lib, sec_key.as_ptr())) };
        assert_eq!(secs_col["data"]["sections"][0]["collapsed"], json!(true));
        assert_eq!(secs_col["data"]["sections"][1]["collapsed"], json!(false));

        // Flat layout resets sections to empty
        let mut params_flat = params_grouped;
        params_flat.group_by_code = 0;
        let _ = trove_layout_compute_v4(
            lib,
            q,
            &params_flat,
            rects.as_mut_ptr(),
            rects.len(),
            &mut summary,
        );
        let secs_flat = unsafe { take_json(trove_lib_workflow_get_json(lib, sec_key.as_ptr())) };
        assert!(secs_flat["data"]["sections"].as_array().unwrap().is_empty());

        trove_query_free(q);
        trove_lib_free(lib);
        let _ = std::fs::remove_dir_all(&base);
    }
}
