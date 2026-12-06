//! Native `.trovelib` (`LibraryMode::ManagedV1`) & `InPlace` ACID write engine backed by `trove-store`.
//!
//! All 57 domain actions, `item.update`, `taggroup.*`, `savedfilter.*`, `undo`, and true `redo`
//! commit in single SQLite transactions with row-level symmetric `undo_log` entries, zero
//! Eagle-41595/`libproc` probing, and zero per-item JSON file I/O.

use serde_json::{json, Map, Value};
use std::collections::{BTreeMap, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use trove_conditions::validate_conditions;
use trove_core::asset::{clean_name, probe_asset_for_import};
use trove_core::meta_probe::probe_file as probe_exif_and_ai;
use trove_core::platform::{is_junk_name, path_is_inside, state_dir_default};
use trove_core::{detect_library_mode, Library, LibraryMode};
use trove_store::{
    guess_mime_from_ext, managed_media_rel_path, probe_library, stat_dev_ino_mtime_ns,
    AssetAiMetaRow, AssetExifRow, AssetPatch, AssetRow, AssetUpsert, FolderCreate, FolderPatch,
    FolderPrivacyUpdate, HistoryState, InPlaceOpenOptions, LibraryKind, MutationReport,
    SavedFilterRow, SmartFolderRow, Store, StoreError, StoreMode, TagGroupRow, TagMutation,
    UndoRedoResult, WorkflowMutation,
};

use crate::atomic::{atomic_write_json, new_id, now_ms, ts_name, WResult, WriteError};
use crate::files::copy_entry_fast;
use crate::folder::FOLDER_ORDER_BY;
use crate::guard::{
    acquire_write_lock_for_lib, ensure_writable_for_lib as guard_ensure_writable_for_lib,
    rel_in_root,
};
use crate::item_update::{as_str_list, merged_str_list as merged_spec_str_list, want_bool};
use crate::meta_tx::op_result;

/// Returns `true` if `lib` is a native `.trovelib` package or a registered `InPlace` directory.
#[inline]
pub fn is_managed_v1(lib: &Path) -> bool {
    match detect_library_mode(lib) {
        Some(LibraryMode::ManagedV1) | Some(LibraryMode::InPlace) => true,
        Some(LibraryMode::EagleLegacy) => false,
        None => {
            probe_library(lib, Some(&state_dir_default(None))).library_kind == LibraryKind::InPlace
        }
    }
}

/// Returns `true` if the library (either via an open handle or on disk) is backed by `trove-store`
/// (`ManagedV1` or `InPlace`).
#[inline]
pub fn is_store_backed(lib: &Path, loaded_lib: Option<&Library>) -> bool {
    loaded_lib.is_some_and(|l| l.mode != LibraryMode::EagleLegacy) || is_managed_v1(lib)
}

pub(crate) fn map_store_err(e: StoreError) -> WriteError {
    match e {
        StoreError::NotFound(m) => WriteError::BadRequest(m),
        StoreError::InvalidArgument(m) => WriteError::BadRequest(m),
        StoreError::Conflict(m) => WriteError::Refused(m),
        StoreError::UnsupportedSchemaVersion(v) => {
            WriteError::Refused(format!("不支持的 .trovelib schema 版本：{v}"))
        }
        StoreError::Sql(e) => WriteError::Io(format!("sqlite error: {e}")),
        StoreError::Io(e) => WriteError::Io(format!("io error: {e}")),
        StoreError::Json(e) => WriteError::Io(format!("json error: {e}")),
    }
}

pub(crate) fn map_store_err_not_found(e: StoreError) -> WriteError {
    match e {
        StoreError::NotFound(m) => WriteError::NotFound(m),
        other => map_store_err(other),
    }
}

pub(crate) fn ensure_store_v3(
    lib: &Path,
    loaded_lib: Option<&Library>,
    action: &str,
) -> WResult<()> {
    if !is_store_backed(lib, loaded_lib) {
        return Err(WriteError::Refused(format!(
            "{action} 仅支持 .trovelib 或原位（In-Place）目录库，不支持只读旧版 Eagle .library"
        )));
    }
    Ok(())
}

/// Canonicalize `lib`, enforce conflict/write guards, acquire the exclusive per-library `flock`,
/// and run `f(store, &lib_canon)` against the managed/in-place `Store`.
pub(crate) fn with_locked_writable_store<T, F>(
    lib: &Path,
    loaded_lib: Option<&Library>,
    force: bool,
    f: F,
) -> WResult<T>
where
    F: FnOnce(&mut Store, &Path) -> WResult<T>,
{
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable_for_lib(&lib, loaded_lib, force)?;
    let _write_lock = acquire_write_lock_for_lib(&lib, loaded_lib)?;
    with_managed_store(&lib, loaded_lib, |store| f(store, &lib))
}

pub(crate) fn store_op_result(
    updated: usize,
    touched: Vec<String>,
    extra: Value,
    history: HistoryState,
) -> Value {
    let mut out = op_result(updated, None, vec![], vec![], touched, extra);
    if let Some(o) = out.as_object_mut() {
        o.insert("history".into(), json!(history));
    }
    out
}

fn clean_nonempty_unique_ids(ids: &[String]) -> Vec<String> {
    let mut clean = Vec::with_capacity(ids.len());
    let mut seen = HashSet::with_capacity(ids.len());
    for id in ids {
        let s = id.trim();
        if !s.is_empty() && seen.insert(s.to_string()) {
            clean.push(s.to_string());
        }
    }
    clean
}

/// Fail-closed write guard for `trove-store` backed libraries: enforces cloud sync conflict
/// read-only protection before delegating to the core write guard.
fn ensure_writable_for_lib(lib: &Path, loaded_lib: Option<&Library>, force: bool) -> WResult<()> {
    if let Some(l) = loaded_lib {
        if l.has_sync_conflict {
            return Err(WriteError::Refused(format!(
                "拒绝写入：检测到云同步冲突副本（{}），当前库处于只读保护态，请先手工核对并清理冲突副本",
                l.conflict_files.join(", ")
            )));
        }
        if let Some(ref mtx) = l.store {
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            if guard.has_sync_conflict() {
                return Err(WriteError::Refused(format!(
                    "拒绝写入：检测到云同步冲突副本（{}），当前库处于只读保护态，请先手工核对并清理冲突副本",
                    guard.sync_conflict_files().join(", ")
                )));
            }
            if !guard.is_writable() {
                return Err(WriteError::Refused(
                    "拒绝写入：当前库处于只读保护或离线预览态".into(),
                ));
            }
        }
    } else {
        let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
        let (scan_dirs, _) = resolve_conflict_scan_targets(&lib_canon, None);
        let mut conflicts = Vec::new();
        for d in &scan_dirs {
            conflicts.extend(trove_store::scan_sync_conflict_files(d));
        }
        conflicts.sort();
        conflicts.dedup();
        if !conflicts.is_empty() {
            return Err(WriteError::Refused(format!(
                "拒绝写入：检测到云同步冲突副本（{}），当前库处于只读保护态，请先手工核对并清理冲突副本",
                conflicts.join(", ")
            )));
        }
    }
    guard_ensure_writable_for_lib(lib, loaded_lib, force)
}

/// Execute `f` against the already-open `Store` inside `loaded_lib` when available,
/// falling back to opening `Store::open_managed(lib)` or `Store::open_inplace_in_state_dir` on demand.
pub fn with_managed_store<T, F>(lib: &Path, loaded_lib: Option<&Library>, f: F) -> WResult<T>
where
    F: FnOnce(&mut Store) -> WResult<T>,
{
    if let Some(l) = loaded_lib {
        if let Some(ref mtx) = l.store {
            let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            return f(&mut guard);
        }
    }
    if detect_library_mode(lib) == Some(LibraryMode::ManagedV1) {
        let mut store = Store::open_managed(lib).map_err(map_store_err)?;
        return f(&mut store);
    }
    let sdir = loaded_lib
        .and_then(|l| l.state_dir.clone())
        .unwrap_or_else(|| state_dir_default(None));
    let opts = InPlaceOpenOptions {
        initial_scan: Some(false),
        ..Default::default()
    };
    let mut store = Store::open_inplace_in_state_dir(lib, &sdir, &opts).map_err(map_store_err)?;
    f(&mut store)
}

fn ensure_not_fs_folder(store: &Store, fid: &str, op_name: &str) -> WResult<()> {
    let source: Option<String> = store
        .conn()
        .query_row("SELECT source FROM folders WHERE id = ?1", [fid], |r| {
            r.get(0)
        })
        .ok();
    if source.as_deref() == Some("fs") {
        return Err(WriteError::Refused(format!(
            "原位模式下禁止对物理磁盘目录执行 {op_name}（{fid}）：请直接在 Finder 中修改磁盘目录，Trove 将自动对账同步"
        )));
    }
    Ok(())
}

fn ensure_subtree_no_fs_folder(store: &Store, fid: &str, recursive: bool) -> WResult<()> {
    ensure_not_fs_folder(store, fid, "folder.delete")?;
    if !recursive {
        return Ok(());
    }
    let meta = store.load_meta_snapshot().map_err(map_store_err)?;
    let mut stack = vec![fid.to_string()];
    let mut seen = HashSet::new();
    seen.insert(fid.to_string());
    while let Some(cur) = stack.pop() {
        for f in &meta.folders {
            if f.parent_id.as_deref() == Some(cur.as_str()) && seen.insert(f.id.clone()) {
                if f.source == "fs" {
                    return Err(WriteError::Refused(format!(
                        "原位模式下禁止递归删除包含物理磁盘目录的子树（{} / {}）",
                        f.name, f.id
                    )));
                }
                stack.push(f.id.clone());
            }
        }
    }
    Ok(())
}

fn dominant_rgb_from_palettes(palettes: &[Value]) -> Option<i64> {
    let first = palettes.first()?;
    let rgb = first.get("color").and_then(trove_types::value_to_rgb)?;
    Some(((rgb[0] as i64) << 16) | ((rgb[1] as i64) << 8) | (rgb[2] as i64))
}

/// Schema v2 extended media fields extracted during managed import (`RAW` preview slice,
/// `media_flags`, `frame_count`, `color_profile`).
#[derive(Debug, Clone)]
pub struct ProbedV2MediaExt {
    pub asset_id: String,
    pub media_flags: u32,
    pub frame_count: u32,
    pub raw_preview_offset: Option<i64>,
    pub raw_preview_len: Option<i64>,
    pub color_profile: Option<String>,
}

/// Probe a copied media file/bundle in `<trovelib>/media/<rel_path>` for dimensions, OKLab
/// palettes, video duration, EXIF camera scalars, AI generation metadata, and Schema v2 media
/// extensions (`RAW` embedded preview slice, HDR/wide-gamut/animated flags, `color_profile`).
#[allow(clippy::too_many_arguments)]
/// Build a complete `AssetUpsert` and optional `ProbedV2MediaExt` by reusing an already-computed
/// `MediaMetaProbeV3` (eliminates double disk probing of EXIF/AI/video/font/3D headers during batch import!).
#[allow(clippy::too_many_arguments)]
pub fn build_managed_asset_upsert_from_v3(
    iid: &str,
    dst_abs: &Path,
    rel_path: &str,
    name: &str,
    ext: &str,
    size_bytes: u64,
    is_package_dir: bool,
    tags: &[String],
    folder_ids: &[String],
    ts_ms: i64,
    overrides: Option<&Map<String, Value>>,
    v3: Option<&trove_core::meta_probe::MediaMetaProbeV3>,
) -> (AssetUpsert, Option<ProbedV2MediaExt>) {
    let (dims, palettes, video) = if is_package_dir {
        ((0, 0), Vec::new(), None)
    } else if let Some(p3) = v3 {
        // Avoid re-parsing video containers when `probe_file_v3_with_name` already probed video metadata
        if p3.base.video_meta.is_some() {
            let d = (p3.width.unwrap_or(0), p3.height.unwrap_or(0));
            (d, Vec::new(), None)
        } else {
            probe_asset_for_import(dst_abs, ext)
        }
    } else {
        probe_asset_for_import(dst_abs, ext)
    };
    let meta_probe = if is_package_dir {
        trove_core::meta_probe::MediaMetaProbe::default()
    } else if let Some(p3) = v3 {
        p3.base.clone()
    } else {
        probe_exif_and_ai(dst_abs)
    };
    build_managed_asset_upsert_inner(
        iid,
        dst_abs,
        rel_path,
        name,
        ext,
        size_bytes,
        dims,
        palettes,
        video,
        meta_probe,
        v3,
        tags,
        folder_ids,
        ts_ms,
        overrides,
    )
}

#[allow(clippy::too_many_arguments)]
pub fn build_managed_asset_upsert_with_v2(
    iid: &str,
    dst_abs: &Path,
    rel_path: &str,
    name: &str,
    ext: &str,
    size_bytes: u64,
    is_package_dir: bool,
    tags: &[String],
    folder_ids: &[String],
    ts_ms: i64,
    overrides: Option<&Map<String, Value>>,
) -> (AssetUpsert, Option<ProbedV2MediaExt>) {
    build_managed_asset_upsert_from_v3(
        iid,
        dst_abs,
        rel_path,
        name,
        ext,
        size_bytes,
        is_package_dir,
        tags,
        folder_ids,
        ts_ms,
        overrides,
        None,
    )
}

#[allow(clippy::too_many_arguments)]
fn build_managed_asset_upsert_inner(
    iid: &str,
    dst_abs: &Path,
    rel_path: &str,
    name: &str,
    ext: &str,
    size_bytes: u64,
    dims: (u32, u32),
    palettes: Vec<Value>,
    video: Option<trove_core::video::VideoProbe>,
    meta_probe: trove_core::meta_probe::MediaMetaProbe,
    v3: Option<&trove_core::meta_probe::MediaMetaProbeV3>,
    tags: &[String],
    folder_ids: &[String],
    ts_ms: i64,
    overrides: Option<&Map<String, Value>>,
) -> (AssetUpsert, Option<ProbedV2MediaExt>) {
    let (fs_dev, fs_ino, file_mtime_ns) = stat_dev_ino_mtime_ns(dst_abs);
    let (content_prefix_sha1, content_sha256) = if !dst_abs.is_dir() {
        trove_store::compute_cas_hashes_streaming(dst_abs)
            .ok()
            .flatten()
            .map(|(p, s)| (Some(p), Some(s)))
            .unwrap_or((None, None))
    } else {
        (None, None)
    };
    let mut dominant_rgb = dominant_rgb_from_palettes(&palettes);
    let mut palettes_json = if palettes.is_empty() {
        None
    } else {
        serde_json::to_string(&palettes).ok()
    };
    if palettes_json.is_none() {
        if let Some(p3) = v3 {
            if !p3.extracted_palettes.is_empty() {
                let synth: Vec<Value> = p3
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
                    if let Some((rgb, _)) = p3.extracted_palettes.first() {
                        dominant_rgb = Some(
                            ((rgb[0] as i64) << 16) | ((rgb[1] as i64) << 8) | (rgb[2] as i64),
                        );
                    }
                }
                palettes_json = serde_json::to_string(&synth).ok();
            }
        }
    }

    let (mut width, mut height) = if let Some(ref v) = video {
        let w = if v.width > 0 { v.width } else { dims.0 };
        let h = if v.height > 0 { v.height } else { dims.1 };
        (
            if w > 0 { Some(w as f64) } else { None },
            if h > 0 { Some(h as f64) } else { None },
        )
    } else {
        (
            if dims.0 > 0 { Some(dims.0 as f64) } else { None },
            if dims.1 > 0 { Some(dims.1 as f64) } else { None },
        )
    };
    if width.is_none() || height.is_none() {
        if let Some(p3) = v3 {
            if let (Some(w), Some(h)) = (p3.width, p3.height) {
                if w > 0 && h > 0 {
                    width = Some(w as f64);
                    height = Some(h as f64);
                }
            }
        }
    }
    let duration_sec = video
        .as_ref()
        .and_then(|v| v.duration)
        .or_else(|| v3.and_then(|p3| p3.duration_sec))
        .or(meta_probe.video_duration_sec)
        .or_else(|| meta_probe.audio.as_ref().and_then(|a| a.duration_sec));

    let mut media_flags = meta_probe.media_flags;
    let frame_count = meta_probe.frame_count.max(1);
    let raw_preview_offset = meta_probe.raw_preview_offset.map(|v| v as i64);
    let raw_preview_len = meta_probe.raw_preview_len.map(|v| v as i64);
    let mut color_profile = meta_probe.color_profile;
    if let Some(ref v) = video {
        if v.is_hdr {
            media_flags |=
                trove_core::record::MEDIA_FLAG_HDR | trove_core::record::MEDIA_FLAG_WIDE_GAMUT;
        }
        if v.has_alpha {
            media_flags |= trove_core::record::MEDIA_FLAG_HAS_ALPHA;
        }
        if v.gps_lat.is_some() && v.gps_lon.is_some() {
            media_flags |= trove_core::record::MEDIA_FLAG_HAS_GPS;
        }
        if color_profile.is_none() {
            color_profile = v.color_profile.clone();
        }
    }
    let v2_ext = if media_flags != 0
        || frame_count > 1
        || raw_preview_offset.is_some()
        || color_profile.is_some()
    {
        Some(ProbedV2MediaExt {
            asset_id: iid.to_string(),
            media_flags,
            frame_count,
            raw_preview_offset,
            raw_preview_len,
            color_profile,
        })
    } else {
        None
    };

    let mut final_name = name.to_string();
    let mut url = String::new();
    let mut annotation = String::new();
    let mut star = 0i64;
    let mut final_tags = tags.to_vec();
    let mut final_folders = folder_ids.to_vec();

    if let Some(ov) = overrides {
        if let Some(n) = ov.get("name").and_then(|v| v.as_str()).map(str::trim).filter(|s| !s.is_empty()) {
            final_name = n.to_string();
        }
        if let Some(u) = ov.get("url").and_then(|v| v.as_str()) {
            url = u.to_string();
        }
        if let Some(a) = ov.get("annotation").and_then(|v| v.as_str()) {
            annotation = a.to_string();
        }
        if let Some(s) = ov.get("star").and_then(|v| v.as_i64()) {
            star = s.clamp(0, 5);
        }
        if let Some(ov_tags) = ov.get("tags").and_then(|v| v.as_array()) {
            for tv in ov_tags {
                if let Some(ts) = tv.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                    if !final_tags.iter().any(|x| x.eq_ignore_ascii_case(ts)) {
                        final_tags.push(ts.to_string());
                    }
                }
            }
        }
        if let Some(ov_flds) = ov.get("folders").and_then(|v| v.as_array()) {
            for fv in ov_flds {
                if let Some(fs_id) = fv.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                    if !final_folders.iter().any(|x| x == fs_id) {
                        final_folders.push(fs_id.to_string());
                    }
                }
            }
        }
    }

    let mut exif = meta_probe.exif.map(|e| AssetExifRow {
        asset_id: iid.to_string(),
        camera: e.camera,
        lens: e.lens,
        iso: e.iso,
        aperture: e.aperture,
        focal_length: e.focal_length,
        shutter_sec: e.shutter_sec,
        taken_at_ms: e.taken_at_ms,
        orientation: e.orientation.map(|o| o as i64),
        color_space: e.color_space,
        gps_lat: e.gps_lat,
        gps_lon: e.gps_lon,
        raw_exif_json: None,
    });
    if let Some(ref v) = video {
        if (v.gps_lat.is_some() && v.gps_lon.is_some()) || v.camera_make_model.is_some() {
            let ex = exif.get_or_insert_with(|| AssetExifRow {
                asset_id: iid.to_string(),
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
            if ex.gps_lat.is_none() && v.gps_lat.is_some() && v.gps_lon.is_some() {
                ex.gps_lat = v.gps_lat;
                ex.gps_lon = v.gps_lon;
            }
            if ex.camera.is_none() {
                ex.camera = v.camera_make_model.clone();
            }
        }
    }
    let ai_meta = meta_probe.ai.map(|a| AssetAiMetaRow {
        asset_id: iid.to_string(),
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

    let upsert = AssetUpsert {
        asset: AssetRow {
            id: iid.to_string(),
            root_id: "managed".to_string(),
            rel_path: rel_path.to_string(),
            fs_dev,
            fs_ino,
            content_prefix_sha1,
            content_sha256,
            name: final_name,
            ext: ext.to_string(),
            mime: guess_mime_from_ext(ext),
            width,
            height,
            size_bytes: size_bytes.min(i64::MAX as u64) as i64,
            duration_sec,
            btime_ms: ts_ms,
            mtime_ms: ts_ms,
            file_mtime_ns,
            star,
            triage: 0,
            is_deleted: false,
            deleted_at_ms: None,
            is_missing: false,
            url,
            annotation,
            dominant_rgb,
            palettes_json,
            thumb_rel_path: None,
            thumb_max_dim: 0,
            ai_privacy: 0,
            extra_json: None,
        },
        folder_ids: final_folders,
        tags: final_tags,
        shadow_tags: Vec::new(),
        exif,
        ai_meta,
        ocr: None,
        person_ids: Vec::new(),
    };
    (upsert, v2_ext)
}

#[allow(clippy::too_many_arguments)]
pub fn build_managed_asset_upsert(
    iid: &str,
    dst_abs: &Path,
    rel_path: &str,
    name: &str,
    ext: &str,
    size_bytes: u64,
    is_package_dir: bool,
    tags: &[String],
    folder_ids: &[String],
    ts_ms: i64,
    overrides: Option<&Map<String, Value>>,
) -> AssetUpsert {
    build_managed_asset_upsert_with_v2(
        iid,
        dst_abs,
        rel_path,
        name,
        ext,
        size_bytes,
        is_package_dir,
        tags,
        folder_ids,
        ts_ms,
        overrides,
    )
    .0
}

fn describe_spec_label(spec: &Map<String, Value>, count: usize) -> String {
    if let Some(dv) = spec
        .get("isDeleted")
        .or_else(|| spec.get("is_deleted"))
        .filter(|v| !v.is_null())
    {
        return if want_bool(dv) {
            format!("移至回收站 ({count})")
        } else {
            format!("从回收站恢复 ({count})")
        };
    }
    if spec.get("name").is_some_and(|v| !v.is_null()) {
        return format!("重命名标题 ({count})");
    }
    if let Some(sv) = spec.get("star").and_then(|v| v.as_i64()) {
        return format!("设为 ★{sv} ({count})");
    }
    if spec.contains_key("addTags")
        || spec.contains_key("removeTags")
        || spec.contains_key("tags_add")
        || spec.contains_key("tags_remove")
        || spec.contains_key("tags")
    {
        return format!("更新标签 ({count})");
    }
    if spec.contains_key("addFolders")
        || spec.contains_key("removeFolders")
        || spec.contains_key("folders_add")
        || spec.contains_key("folders_remove")
        || spec.contains_key("folders")
    {
        return format!("归档到文件夹 ({count})");
    }
    if spec.contains_key("annotation") {
        return format!("更新注释 ({count})");
    }
    if spec.contains_key("url") {
        return format!("更新链接 ({count})");
    }
    format!("更新 {count} 个素材")
}

/// Apply an `item.update` spec map to `ids` on a `ManagedV1` / `InPlace` library in ONE ACID SQLite transaction.
pub fn update_items_from_spec_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    ids: &[String],
    spec: &Map<String, Value>,
    label_override: Option<&str>,
    force: bool,
) -> WResult<(Option<MutationReport>, Value)> {
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable_for_lib(&lib, loaded_lib, force)?;
    let _write_lock = acquire_write_lock_for_lib(&lib, loaded_lib)?;

    if ids.is_empty() {
        return Ok((
            None,
            json!({"updated": 0, "ids": [], "touched": [], "skipped": 0}),
        ));
    }

    // Pre-validate spec values once for the entire batch.
    let want_name: Option<String> = if let Some(nv) = spec.get("name").filter(|v| !v.is_null()) {
        let raw_s = nv
            .as_str()
            .ok_or_else(|| WriteError::BadRequest("name 必须是字符串".into()))?;
        Some(clean_name(raw_s).map_err(WriteError::BadRequest)?)
    } else {
        None
    };

    let want_star: Option<i64> = if let Some(sv) = spec.get("star").filter(|v| !v.is_null()) {
        let v = sv
            .as_i64()
            .or_else(|| sv.as_str().and_then(|s| s.trim().parse::<i64>().ok()))
            .ok_or_else(|| WriteError::BadRequest("star 必须是整数 0..5".into()))?;
        if !(0..=5).contains(&v) {
            return Err(WriteError::BadRequest("star 必须在 0..5".into()));
        }
        Some(v)
    } else {
        None
    };

    let want_triage: Option<i64> = if let Some(tv) = spec.get("triage").filter(|v| !v.is_null()) {
        let v = if let Some(n) = tv.as_i64() {
            if !(0..=2).contains(&n) {
                return Err(WriteError::BadRequest(
                    "triage 必须是 0..2 或 \"none\"/\"pick\"/\"reject\"".into(),
                ));
            }
            n
        } else if let Some(s) = tv.as_str() {
            match s.trim().to_ascii_lowercase().as_str() {
                "none" | "unflagged" | "0" => 0,
                "pick" | "picked" | "1" => 1,
                "reject" | "rejected" | "2" => 2,
                _ => {
                    return Err(WriteError::BadRequest(
                        "triage 必须是 \"none\" / \"pick\" / \"reject\" 或整数 0..2".into(),
                    ))
                }
            }
        } else {
            return Err(WriteError::BadRequest(
                "triage 必须是 \"none\" / \"pick\" / \"reject\" 或整数 0..2".into(),
            ));
        };
        Some(v)
    } else {
        None
    };

    let want_ann: Option<String> = if let Some(av) = spec.get("annotation") {
        if av.is_null() {
            Some(String::new())
        } else {
            Some(
                av.as_str()
                    .ok_or_else(|| WriteError::BadRequest("annotation 只能是字符串或 null".into()))?
                    .to_string(),
            )
        }
    } else {
        None
    };

    let want_url: Option<String> = if let Some(uv) = spec.get("url") {
        if uv.is_null() {
            Some(String::new())
        } else {
            Some(
                uv.as_str()
                    .ok_or_else(|| WriteError::BadRequest("url 只能是字符串或 null".into()))?
                    .to_string(),
            )
        }
    } else {
        None
    };

    let want_deleted: Option<bool> = spec
        .get("isDeleted")
        .or_else(|| spec.get("is_deleted"))
        .filter(|v| !v.is_null())
        .map(want_bool);
    let now = now_ms();

    let replace_tags: Option<Vec<String>> =
        if let Some(tv) = spec.get("tags").filter(|v| !v.is_null()) {
            let mut seen = HashSet::new();
            let mut out = Vec::new();
            for t in as_str_list(Some(tv)) {
                let s = t.trim();
                if !s.is_empty() && seen.insert(s.to_lowercase()) {
                    out.push(s.to_string());
                }
            }
            Some(out)
        } else {
            None
        };
    let add_tags = merged_spec_str_list(spec, "addTags", "tags_add");
    let remove_tags = merged_spec_str_list(spec, "removeTags", "tags_remove");
    let delta_tags = replace_tags.is_none() && (!add_tags.is_empty() || !remove_tags.is_empty());

    let add_folders = merged_spec_str_list(spec, "addFolders", "folders_add");
    let remove_folders = merged_spec_str_list(spec, "removeFolders", "folders_remove");
    let replace_folders: Option<Vec<String>> =
        if let Some(fv) = spec.get("folders").filter(|v| !v.is_null()) {
            let mut seen = HashSet::new();
            let mut out = Vec::new();
            for f in as_str_list(Some(fv)) {
                let s = f.trim();
                if !s.is_empty() && seen.insert(s.to_string()) {
                    out.push(s.to_string());
                }
            }
            Some(out)
        } else {
            None
        };
    let delta_folders =
        replace_folders.is_none() && (!add_folders.is_empty() || !remove_folders.is_empty());

    let mut skipped = 0usize;
    let mut patches: Vec<AssetPatch> = Vec::with_capacity(ids.len());

    with_managed_store(&lib, loaded_lib, |store| {
        // P0 safety guard: NEVER allow adding virtual folder mappings to In-Place physical `source="fs"` folders.
        let fs_folders_map: HashMap<String, String> =
            if replace_folders.is_some() || !add_folders.is_empty() {
                if let Some(l) = loaded_lib {
                    l.flat_folders
                        .iter()
                        .filter(|f| f.source == "fs")
                        .map(|f| (f.id.clone(), f.name.clone()))
                        .collect()
                } else {
                    store
                        .load_meta_snapshot()
                        .map_err(map_store_err)?
                        .folders
                        .into_iter()
                        .filter(|f| f.source == "fs")
                        .map(|f| (f.id, f.name))
                        .collect()
                }
            } else {
                HashMap::new()
            };
        if !fs_folders_map.is_empty() {
            for fid in &add_folders {
                if let Some(fname) = fs_folders_map.get(fid) {
                    return Err(WriteError::Refused(format!(
                        "[fs_folder_readonly] 原位模式下禁止向物理磁盘目录（{fname} / {fid}）添加虚拟归属映射，请改用虚拟文件夹或在 Finder 移动文件"
                    )));
                }
            }
        }

        // If loaded_lib is absent and we need current tags/folders/fields, load deltas once.
        let fallback_deltas: HashMap<String, trove_store::AssetDeltaProjection> =
            if loaded_lib.is_none() {
                let (present, _) = store.load_asset_deltas_by_ids(ids).map_err(map_store_err)?;
                present.into_iter().map(|d| (d.asset.id.clone(), d)).collect()
            } else {
                HashMap::new()
            };

        let mut seen = HashSet::with_capacity(ids.len());
        for iid in ids {
            if !seen.insert(iid.as_str()) {
                continue;
            }
            let (cur_name, cur_star, cur_triage, cur_ann, cur_url, cur_del, cur_tags, cur_folders): (
                &str,
                i64,
                i64,
                &str,
                &str,
                bool,
                &[String],
                &[String],
            ) = if let Some(l) = loaded_lib {
                let Some(&idx) = l.id_to_idx.get(iid) else {
                    skipped += 1;
                    continue;
                };
                let rec = &l.records[idx];
                (
                    rec.name.as_str(),
                    rec.star.unwrap_or(0),
                    rec.triage as i64,
                    rec.annotation.as_str(),
                    rec.url.as_str(),
                    rec.is_deleted,
                    &rec.tags,
                    &rec.folders,
                )
            } else if let Some(d) = fallback_deltas.get(iid) {
                (
                    d.asset.name.as_str(),
                    d.asset.star,
                    d.asset.triage,
                    d.asset.annotation.as_str(),
                    d.asset.url.as_str(),
                    d.asset.is_deleted,
                    &d.tags,
                    &d.folder_ids,
                )
            } else {
                skipped += 1;
                continue;
            };

            let mut patch = AssetPatch {
                asset_id: iid.clone(),
                ..Default::default()
            };
            let mut changed = false;

            if let Some(ref nn) = want_name {
                if cur_name != nn.as_str() {
                    patch.name = Some(nn.clone());
                    changed = true;
                }
            }
            if let Some(s) = want_star {
                if cur_star != s {
                    patch.star = Some(s);
                    changed = true;
                }
            }
            if let Some(t) = want_triage {
                if cur_triage != t {
                    patch.triage = Some(t);
                    changed = true;
                }
            }
            if let Some(ref a) = want_ann {
                if cur_ann != a.as_str() {
                    patch.annotation = Some(a.clone());
                    changed = true;
                }
            }
            if let Some(ref u) = want_url {
                if cur_url != u.as_str() {
                    patch.url = Some(u.clone());
                    changed = true;
                }
            }
            if let Some(d) = want_deleted {
                if cur_del != d {
                    patch.is_deleted = Some(d);
                    patch.deleted_at_ms = Some(if d { Some(now) } else { None });
                    changed = true;
                }
            }
            if let Some(ref rt) = replace_tags {
                if cur_tags != rt.as_slice() {
                    patch.tags = Some(rt.clone());
                    changed = true;
                }
            } else if delta_tags {
                let mut next = cur_tags.to_vec();
                for rem in &remove_tags {
                    let rem_low = rem.to_lowercase();
                    next.retain(|x| x.trim().to_lowercase() != rem_low);
                }
                for add in &add_tags {
                    let add_low = add.to_lowercase();
                    if !next.iter().any(|x| x.trim().to_lowercase() == add_low) {
                        next.push(add.clone());
                    }
                }
                if next.as_slice() != cur_tags {
                    patch.tags = Some(next);
                    changed = true;
                }
            }
            if let Some(ref rf) = replace_folders {
                if !fs_folders_map.is_empty() {
                    for fid in rf {
                        if let Some(fname) = fs_folders_map.get(fid) {
                            if !cur_folders.iter().any(|c| c == fid) {
                                return Err(WriteError::Refused(format!(
                                    "[fs_folder_readonly] 原位模式下禁止向物理磁盘目录（{fname} / {fid}）添加虚拟归属映射，请改用虚拟文件夹或在 Finder 移动文件"
                                )));
                            }
                        }
                    }
                }
                if cur_folders != rf.as_slice() {
                    patch.folder_ids = Some(rf.clone());
                    changed = true;
                }
            } else if delta_folders {
                let mut next = cur_folders.to_vec();
                for rem in &remove_folders {
                    next.retain(|x| x != rem);
                }
                for add in &add_folders {
                    if !next.contains(add) {
                        next.push(add.clone());
                    }
                }
                if next.as_slice() != cur_folders {
                    patch.folder_ids = Some(next);
                    changed = true;
                }
            }

            if changed {
                patches.push(patch);
            }
        }

        if patches.is_empty() {
            return Ok((
                None,
                json!({
                    "updated": 0,
                    "ids": [],
                    "touched": [],
                    "skipped": skipped,
                    "journal": Value::Null,
                }),
            ));
        }

        let label = label_override
            .map(str::to_string)
            .unwrap_or_else(|| describe_spec_label(spec, patches.len()));
        let rep = store
            .update_assets_batch(&patches, &label)
            .map_err(map_store_err)?;
        let out = json!({
            "updated": rep.touched_asset_ids.len(),
            "ids": rep.touched_asset_ids,
            "touched": [],
            "skipped": skipped,
            "journal": Value::Null,
            "seq": rep.seq,
            "history": rep.history,
        });
        Ok((Some(rep), out))
    })
}

/// Apply pre-built `(iid, changes_map)` specifications on a `ManagedV1` library.
pub fn apply_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    items_specs: &[(String, Map<String, Value>)],
    op: &str,
    force: bool,
) -> WResult<Value> {
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable_for_lib(&lib, loaded_lib, force)?;
    let _write_lock = acquire_write_lock_for_lib(&lib, loaded_lib)?;
    if items_specs.is_empty() {
        return Ok(json!({
            "updated": 0,
            "journal": Value::Null,
            "touched": [],
            "skipped": 0,
            "ids": [],
        }));
    }

    let mut patches = Vec::with_capacity(items_specs.len());
    for (iid, ch) in items_specs {
        let mut p = AssetPatch {
            asset_id: iid.clone(),
            ..Default::default()
        };
        if let Some(v) = ch.get("name").and_then(|x| x.as_str()) {
            p.name = Some(v.to_string());
        }
        if let Some(v) = ch.get("star").and_then(|x| x.as_i64()) {
            p.star = Some(v.clamp(0, 5));
        }
        if let Some(v) = ch.get("triage").and_then(|x| x.as_i64()) {
            p.triage = Some(v.clamp(0, 2));
        }
        if let Some(v) = ch.get("isDeleted") {
            let del = want_bool(v);
            p.is_deleted = Some(del);
            let del_ts = ch
                .get("deletedTime")
                .and_then(|x| x.as_i64())
                .or_else(|| if del { Some(now_ms()) } else { None });
            p.deleted_at_ms = Some(if del { del_ts } else { None });
        }
        if let Some(v) = ch.get("annotation") {
            p.annotation = Some(v.as_str().unwrap_or("").to_string());
        }
        if let Some(v) = ch.get("url") {
            p.url = Some(v.as_str().unwrap_or("").to_string());
        }
        if let Some(v) = ch.get("tags") {
            p.tags = Some(as_str_list(Some(v)));
        }
        if let Some(v) = ch.get("folders") {
            p.folder_ids = Some(as_str_list(Some(v)));
        }
        patches.push(p);
    }

    with_managed_store(&lib, loaded_lib, |store| {
        // P0 safety guard: reject adding virtual mappings to physical `source="fs"` folders via `apply_managed`.
        let touches_folders = patches.iter().any(|p| p.folder_ids.is_some());
        if touches_folders && store.mode() == StoreMode::InPlace {
            let fs_folders_map: HashMap<String, String> = store
                .load_meta_snapshot()
                .map_err(map_store_err)?
                .folders
                .into_iter()
                .filter(|f| f.source == "fs")
                .map(|f| (f.id, f.name))
                .collect();
            if !fs_folders_map.is_empty() {
                let ids_check: Vec<String> = patches
                    .iter()
                    .filter(|p| p.folder_ids.is_some())
                    .map(|p| p.asset_id.clone())
                    .collect();
                let (present, _) = store
                    .load_asset_deltas_by_ids(&ids_check)
                    .map_err(map_store_err)?;
                let cur_map: HashMap<String, Vec<String>> = present
                    .into_iter()
                    .map(|d| (d.asset.id, d.folder_ids))
                    .collect();
                for p in &patches {
                    if let Some(ref new_flds) = p.folder_ids {
                        let cur = cur_map.get(&p.asset_id).map(|v| v.as_slice()).unwrap_or(&[]);
                        for fid in new_flds {
                            if let Some(fname) = fs_folders_map.get(fid) {
                                if !cur.iter().any(|c| c == fid) {
                                    return Err(WriteError::Refused(format!(
                                        "[fs_folder_readonly] 原位模式下禁止向物理磁盘目录（{fname} / {fid}）添加虚拟归属映射"
                                    )));
                                }
                            }
                        }
                    }
                }
            }
        }
        let rep = store
            .update_assets_batch(&patches, op)
            .map_err(map_store_err)?;
        Ok(json!({
            "updated": rep.touched_asset_ids.len(),
            "journal": Value::Null,
            "touched": [],
            "skipped": 0,
            "ids": rep.touched_asset_ids,
            "seq": rep.seq,
            "history": rep.history,
        }))
    })
}

fn run_history_step_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    force: bool,
    empty_err: &str,
    step: impl FnOnce(&mut Store) -> trove_store::StoreResult<UndoRedoResult>,
) -> WResult<(UndoRedoResult, Value)> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let res = step(store).map_err(map_store_err)?;
        if !res.performed {
            return Err(WriteError::NotFound(empty_err.into()));
        }
        let mut val = serde_json::to_value(&res).unwrap_or_else(|_| json!({}));
        if let Some(obj) = val.as_object_mut() {
            obj.insert("restored".into(), json!(res.touched_asset_ids.len()));
            obj.insert("ids".into(), json!(res.touched_asset_ids));
        }
        Ok((res, val))
    })
}

pub fn undo_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    force: bool,
) -> WResult<(UndoRedoResult, Value)> {
    run_history_step_managed(lib, loaded_lib, force, "没有可撤销的操作", Store::undo)
}

pub fn redo_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    force: bool,
) -> WResult<(UndoRedoResult, Value)> {
    run_history_step_managed(lib, loaded_lib, force, "没有可重做的操作", Store::redo)
}

// ============================================================================
// Folder Operations
// ============================================================================

pub fn folder_create_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    name: &str,
    parent_id: Option<&str>,
    force: bool,
) -> WResult<Value> {
    let nm = name.trim().to_string();
    if nm.is_empty() {
        return Err(WriteError::BadRequest("文件夹名不能为空".into()));
    }
    let pid = parent_id.map(str::trim).filter(|s| !s.is_empty());

    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        if let Some(p) = pid {
            if !meta.folders.iter().any(|f| f.id == p) {
                return Err(WriteError::BadRequest(format!("父文件夹不存在：{p}")));
            }
        }
        let used: HashSet<String> = meta.folders.iter().map(|f| f.id.clone()).collect();
        let next_ord = meta
            .folders
            .iter()
            .filter(|f| f.parent_id.as_deref() == pid)
            .map(|f| f.sort_order)
            .max()
            .map(|m| m + 1)
            .unwrap_or(0);
        let nid = new_id(&used);
        let fc = FolderCreate {
            id: nid.clone(),
            parent_id: pid.map(str::to_string),
            name: nm.clone(),
            description: String::new(),
            icon: String::new(),
            icon_color: String::new(),
            source: "virtual".to_string(),
            fs_rel_dir: None,
            sort_order: next_ord,
            order_by: "GLOBAL".to_string(),
            sort_increase: true,
            ai_indexing_allowed: true,
            mcp_visible: true,
            cloud_ai_allowed: false,
            blueprint_json: None,
            extra_json: None,
        };
        let rep = store
            .create_folders_batch(&[fc], &format!("新建文件夹《{nm}》"))
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": nid, "name": nm, "parent": pid}),
            rep.history,
        ))
    })
}

pub fn folder_rename_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    name: &str,
    force: bool,
) -> WResult<Value> {
    let nm = name.trim().to_string();
    if nm.is_empty() {
        return Err(WriteError::BadRequest("文件夹名不能为空".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        ensure_not_fs_folder(store, fid, "folder.rename")?;
        let (prev, rep) = store
            .update_folder(
                fid,
                &FolderPatch {
                    name: Some(nm.clone()),
                    ..Default::default()
                },
                &format!("重命名文件夹《{nm}》"),
            )
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": fid, "old": prev.name, "name": nm}),
            rep.history,
        ))
    })
}

pub fn folder_delete_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    recursive: bool,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        ensure_subtree_no_fs_folder(store, fid, recursive)?;
        let (name, stripped, rep) = store
            .delete_folder_tree(fid, recursive, "删除文件夹")
            .map_err(map_store_err)?;
        let tombs: Vec<(&str, &str)> = rep
            .touched_folder_ids
            .iter()
            .map(|id| ("folder", id.as_str()))
            .collect();
        let _ = store.record_sync_tombstones(&tombs, now_ms());
        Ok(store_op_result(
            rep.touched_asset_ids.len(),
            rep.touched_asset_ids,
            json!({"id": fid, "name": name, "items_unfiled": stripped}),
            rep.history,
        ))
    })
}

pub fn folder_move_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    parent_id: Option<&str>,
    index: Option<i64>,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        ensure_not_fs_folder(store, fid, "folder.move")?;
        let (pos, rep) = store
            .move_folder(fid, parent_id, index, "移动文件夹")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": fid, "parent": parent_id, "index": pos}),
            rep.history,
        ))
    })
}

pub fn folder_sort_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    parent_id: Option<&str>,
    order: &[String],
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let (before, after, rep) = store
            .sort_folders(parent_id, order, "排序文件夹")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"before": before, "after": after}),
            rep.history,
        ))
    })
}

pub fn folder_set_order_by_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    order_by: &str,
    sort_increase: bool,
    force: bool,
) -> WResult<Value> {
    if !FOLDER_ORDER_BY.contains(&order_by) {
        return Err(WriteError::BadRequest(format!(
            "orderBy 只能是 {:?}",
            FOLDER_ORDER_BY
        )));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let (_, rep) = store
            .update_folder(
                fid,
                &FolderPatch {
                    order_by: Some(order_by.to_string()),
                    sort_increase: Some(sort_increase),
                    ..Default::default()
                },
                "设置文件夹排序",
            )
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": fid, "orderBy": order_by, "sortIncrease": sort_increase}),
            rep.history,
        ))
    })
}

pub fn folder_set_privacy_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    ai_indexing_allowed: Option<bool>,
    mcp_visible: Option<bool>,
    cloud_ai_allowed: Option<bool>,
    force: bool,
) -> WResult<Value> {
    if fid.trim().is_empty() {
        return Err(WriteError::BadRequest("文件夹 id 不能为空".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let Some(existing) = meta.folders.into_iter().find(|f| f.id == fid) else {
            return Err(WriteError::BadRequest(format!("文件夹不存在：{fid}")));
        };
        let next = FolderPrivacyUpdate {
            ai_indexing_allowed: ai_indexing_allowed.unwrap_or(existing.ai_indexing_allowed),
            mcp_visible: mcp_visible.unwrap_or(existing.mcp_visible),
            cloud_ai_allowed: cloud_ai_allowed.unwrap_or(existing.cloud_ai_allowed),
        };
        let rep = store
            .set_folder_privacy(fid, next, &format!("更新隐私边界《{}》", existing.name))
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({
                "id": fid,
                "name": existing.name,
                "aiIndexingAllowed": next.ai_indexing_allowed,
                "mcpVisible": next.mcp_visible,
                "cloudAiAllowed": next.cloud_ai_allowed,
            }),
            rep.history,
        ))
    })
}

// ============================================================================
// Smart Folder Operations
// ============================================================================

pub fn smartfolder_create_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    name: &str,
    conditions: &Value,
    icon: &str,
    icon_color: &str,
    force: bool,
) -> WResult<Value> {
    let nm = name.trim();
    if nm.is_empty() {
        return Err(WriteError::BadRequest("智能文件夹名不能为空".into()));
    }
    if nm.chars().count() > 60 {
        return Err(WriteError::BadRequest("智能文件夹名不能超过 60 字".into()));
    }
    let empty_arr = conditions.as_array().is_some_and(|a| a.is_empty()) || conditions.is_null();
    if empty_arr {
        return Err(WriteError::BadRequest("至少要有一个条件".into()));
    }
    validate_conditions(conditions)
        .map_err(|e| WriteError::BadRequest(format!("智能文件夹条件非法：{e}")))?;
    let cond_arr = if conditions.is_object() {
        json!([conditions])
    } else {
        conditions.clone()
    };
    let count = cond_arr.as_array().map(|a| a.len()).unwrap_or(0);

    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let used: HashSet<String> = meta.smart_folders.iter().map(|s| s.id.clone()).collect();
        let sid = new_id(&used);
        let row = SmartFolderRow {
            id: sid.clone(),
            parent_id: None,
            name: nm.to_string(),
            icon: icon.to_string(),
            icon_color: icon_color.to_string(),
            description: String::new(),
            conditions_json: serde_json::to_string(&cond_arr)
                .map_err(|e| WriteError::Io(e.to_string()))?,
            sort_order: meta.smart_folders.len() as i64,
            updated_at_ms: now_ms(),
        };
        let rep = store
            .mutate_workflow(
                &WorkflowMutation::UpsertSmartFolder(row),
                &format!("新建智能文件夹《{nm}》"),
            )
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": sid, "name": nm, "count": count}),
            rep.history,
        ))
    })
}

pub fn smartfolder_update_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    sfid: &str,
    patch: &Value,
    force: bool,
) -> WResult<Value> {
    let pobj = patch.as_object().cloned().unwrap_or_default();
    if let Some(nv) = pobj.get("name").and_then(|v| v.as_str()) {
        let t = nv.trim();
        if t.is_empty() || t.chars().count() > 60 {
            return Err(WriteError::BadRequest("智能文件夹名非法".into()));
        }
    }
    if let Some(cv) = pobj.get("conditions").filter(|v| !v.is_null()) {
        validate_conditions(cv)
            .map_err(|e| WriteError::BadRequest(format!("智能文件夹条件非法：{e}")))?;
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let Some(mut row) = meta.smart_folders.into_iter().find(|s| s.id == sfid) else {
            return Err(WriteError::BadRequest(format!("智能文件夹不存在：{sfid}")));
        };
        if let Some(v) = pobj.get("name").and_then(|x| x.as_str()) {
            row.name = v.trim().to_string();
        }
        if let Some(v) = pobj.get("icon").and_then(|x| x.as_str()) {
            row.icon = v.to_string();
        }
        if let Some(v) = pobj
            .get("iconColor")
            .or_else(|| pobj.get("icon_color"))
            .and_then(|x| x.as_str())
        {
            row.icon_color = v.to_string();
        }
        if let Some(v) = pobj.get("description").and_then(|x| x.as_str()) {
            row.description = v.to_string();
        }
        if let Some(v) = pobj.get("conditions").filter(|x| !x.is_null()) {
            let arr = if v.is_object() { json!([v]) } else { v.clone() };
            row.conditions_json =
                serde_json::to_string(&arr).map_err(|e| WriteError::Io(e.to_string()))?;
        }
        row.updated_at_ms = now_ms();
        let name = row.name.clone();
        let rep = store
            .mutate_workflow(&WorkflowMutation::UpsertSmartFolder(row), "更新智能文件夹")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": sfid, "name": name}),
            rep.history,
        ))
    })
}

pub fn smartfolder_delete_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    sfid: &str,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let Some(found) = meta.smart_folders.into_iter().find(|s| s.id == sfid) else {
            return Err(WriteError::BadRequest(format!("智能文件夹不存在：{sfid}")));
        };
        let rep = store
            .mutate_workflow(
                &WorkflowMutation::DeleteSmartFolder {
                    id: sfid.to_string(),
                },
                "删除智能文件夹",
            )
            .map_err(map_store_err)?;
        let _ = store.record_sync_tombstones(&[("smart_folder", sfid)], now_ms());
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": sfid, "name": found.name}),
            rep.history,
        ))
    })
}

// ============================================================================
// Tag Operations
// ============================================================================

pub fn tag_set_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    iid: &str,
    tags: &[String],
    force: bool,
) -> WResult<Value> {
    let mut out_tags = Vec::new();
    let mut seen = HashSet::new();
    for t in tags {
        let s = t.trim();
        let k = s.to_lowercase();
        if !s.is_empty() && seen.insert(k) {
            out_tags.push(s.to_string());
        }
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .update_assets_batch(
                &[AssetPatch {
                    asset_id: iid.to_string(),
                    tags: Some(out_tags.clone()),
                    ..Default::default()
                }],
                "设置标签",
            )
            .map_err(map_store_err)?;
        Ok(store_op_result(
            rep.touched_asset_ids.len(),
            rep.touched_asset_ids,
            json!({"id": iid, "tags": out_tags}),
            rep.history,
        ))
    })
}

pub fn tag_rename_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    old: &str,
    new: &str,
    force: bool,
) -> WResult<Value> {
    let old_s = old.trim();
    let new_s = new.trim();
    if old_s.is_empty() || new_s.is_empty() {
        return Err(WriteError::BadRequest("标签名不能为空".into()));
    }
    if old_s == new_s {
        return Err(WriteError::BadRequest("新旧标签名相同".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .mutate_tags(
                &TagMutation::RenameTag {
                    from: old_s.to_string(),
                    to: new_s.to_string(),
                },
                &format!("重命名标签 #{old_s} → #{new_s}"),
            )
            .map_err(map_store_err)?;
        let cnt = rep.touched_asset_ids.len();
        Ok(store_op_result(
            cnt,
            rep.touched_asset_ids,
            json!({"old": old_s, "new": new_s, "items": cnt}),
            rep.history,
        ))
    })
}

pub fn tag_merge_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    src: &str,
    dst: &str,
    force: bool,
) -> WResult<Value> {
    tag_merge_many_managed(lib, loaded_lib, &[src.to_string()], dst, force)
}

pub fn tag_merge_many_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    sources: &[String],
    dst: &str,
    force: bool,
) -> WResult<Value> {
    let dst_s = dst.trim();
    if dst_s.is_empty() {
        return Err(WriteError::BadRequest("标签名不能为空".into()));
    }
    let dst_low = dst_s.to_lowercase();
    let mut clean_sources = Vec::new();
    let mut seen = HashSet::new();
    for raw in sources {
        let s = raw.trim();
        if s.is_empty() {
            continue;
        }
        let low = s.to_lowercase();
        if low == dst_low {
            if sources.len() == 1 {
                return Err(WriteError::BadRequest("两个标签相同".into()));
            }
            continue;
        }
        if seen.insert(low) {
            clean_sources.push(s.to_string());
        }
    }
    if clean_sources.is_empty() {
        return Err(WriteError::BadRequest("标签名不能为空".into()));
    }
    let first_src = clean_sources[0].clone();
    let label = if clean_sources.len() == 1 {
        format!("合并标签 #{} → #{dst_s}", first_src)
    } else {
        format!("合并 {} 个标签 → #{dst_s}", clean_sources.len())
    };
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .mutate_tags(
                &TagMutation::MergeTags {
                    sources: clean_sources.clone(),
                    target: dst_s.to_string(),
                },
                &label,
            )
            .map_err(map_store_err)?;
        let cnt = rep.touched_asset_ids.len();
        Ok(store_op_result(
            cnt,
            rep.touched_asset_ids,
            json!({
                "src": first_src,
                "sources": clean_sources,
                "dst": dst_s,
                "items": cnt,
            }),
            rep.history,
        ))
    })
}

pub fn tag_delete_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    name: &str,
    force: bool,
) -> WResult<Value> {
    let nm = name.trim();
    if nm.is_empty() {
        return Err(WriteError::BadRequest("标签名不能为空".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .mutate_tags(
                &TagMutation::DeleteTag {
                    name: nm.to_string(),
                },
                &format!("删除标签 #{nm}"),
            )
            .map_err(map_store_err)?;
        let low = nm.to_lowercase();
        let _ = store.record_sync_tombstones(&[("tag", low.as_str())], now_ms());
        let cnt = rep.touched_asset_ids.len();
        Ok(store_op_result(
            cnt,
            rep.touched_asset_ids,
            json!({"name": nm, "items": cnt}),
            rep.history,
        ))
    })
}

// ============================================================================
// Tag Group & Saved Filter Operations
// ============================================================================

pub fn taggroup_list_managed(lib: &Path) -> Vec<Value> {
    with_managed_store(lib, None, |store| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let lower_to_name: HashMap<&str, &str> = meta
            .tags
            .iter()
            .map(|t| (t.name_lower.as_str(), t.name.as_str()))
            .collect();
        Ok(meta
            .tag_groups
            .into_iter()
            .map(|g| {
                let mut obj = Map::new();
                obj.insert("id".into(), json!(g.id));
                obj.insert("name".into(), json!(g.name));
                let tags: Vec<Value> = g
                    .members_lower
                    .iter()
                    .map(|low| {
                        Value::String(
                            lower_to_name
                                .get(low.as_str())
                                .copied()
                                .unwrap_or(low.as_str())
                                .to_string(),
                        )
                    })
                    .collect();
                obj.insert("tags".into(), Value::Array(tags));
                if let Some(c) = g.color.filter(|s| !s.is_empty()) {
                    obj.insert("color".into(), json!(c));
                }
                if let Some(d) = g.description.filter(|s| !s.is_empty()) {
                    obj.insert("description".into(), json!(d));
                }
                Value::Object(obj)
            })
            .collect())
    })
    .unwrap_or_default()
}

pub fn taggroup_create_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    name: &str,
    tags: &[String],
    color: Option<&str>,
    description: Option<&str>,
    force: bool,
) -> WResult<Value> {
    let nm = crate::taggroup::clean_name(name)?;
    let tags_val = Value::Array(tags.iter().map(|s| Value::String(s.clone())).collect());
    let clean_tags = crate::taggroup::clean_tags(Some(&tags_val))?;
    let col_opt = color
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let desc_opt = description
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let used: HashSet<String> = meta.tag_groups.iter().map(|g| g.id.clone()).collect();
        let gid = new_id(&used);
        let row = TagGroupRow {
            id: gid.clone(),
            name: nm.clone(),
            color: col_opt.clone(),
            description: desc_opt.clone(),
            sort_order: meta.tag_groups.len() as i64,
            members_lower: clean_tags.iter().map(|t| t.trim().to_lowercase()).collect(),
        };
        let rep = store
            .mutate_workflow(&WorkflowMutation::UpsertTagGroup(row), "新建标签分组")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({
                "id": gid,
                "name": nm,
                "color": col_opt.unwrap_or_default(),
                "description": desc_opt.unwrap_or_default(),
                "tags": clean_tags.len(),
                "tagNames": clean_tags,
            }),
            rep.history,
        ))
    })
}

pub fn taggroup_update_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    gid: &str,
    new_name: Option<String>,
    new_tags: Option<Vec<String>>,
    pobj: &Map<String, Value>,
    force: bool,
) -> WResult<Value> {
    let gid = gid.trim();
    if gid.is_empty() {
        return Err(WriteError::BadRequest("缺少分组 id".into()));
    }
    let clean_new_name = match new_name {
        Some(n) => Some(crate::taggroup::clean_name(&n)?),
        None => None,
    };
    let clean_new_tags = match new_tags {
        Some(ts) => {
            let v = Value::Array(ts.into_iter().map(Value::String).collect());
            Some(crate::taggroup::clean_tags(Some(&v))?)
        }
        None => None,
    };
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let lower_to_name: HashMap<String, String> = meta
            .tags
            .iter()
            .map(|t| (t.name_lower.clone(), t.name.clone()))
            .collect();
        let Some(mut row) = meta.tag_groups.into_iter().find(|g| g.id == gid) else {
            return Err(WriteError::BadRequest(format!("分组不存在：{gid}")));
        };
        if let Some(nn) = clean_new_name {
            row.name = nn;
        }
        if let Some(ref nt) = clean_new_tags {
            row.members_lower = nt.iter().map(|t| t.trim().to_lowercase()).collect();
        }
        if let Some(cv) = pobj.get("color").filter(|v| !v.is_null()) {
            let s = cv.as_str().unwrap_or("").trim();
            row.color = if s.is_empty() { None } else { Some(s.to_string()) };
        }
        if let Some(dv) = pobj.get("description").filter(|v| !v.is_null()) {
            let s = dv.as_str().unwrap_or("").trim();
            row.description = if s.is_empty() { None } else { Some(s.to_string()) };
        }
        let nm = row.name.clone();
        let col = row.color.clone().unwrap_or_default();
        let desc = row.description.clone().unwrap_or_default();
        let tag_names: Vec<String> = match clean_new_tags {
            Some(nt) => nt,
            None => row
                .members_lower
                .iter()
                .map(|low| {
                    lower_to_name
                        .get(low.as_str())
                        .cloned()
                        .unwrap_or_else(|| low.clone())
                })
                .collect(),
        };
        let len = tag_names.len();
        let rep = store
            .mutate_workflow(&WorkflowMutation::UpsertTagGroup(row), "更新标签分组")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({
                "id": gid,
                "name": nm,
                "color": col,
                "description": desc,
                "tags": len,
                "tagNames": tag_names,
            }),
            rep.history,
        ))
    })
}

pub fn taggroup_delete_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    gid: &str,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let Some(found) = meta.tag_groups.into_iter().find(|g| g.id == gid) else {
            return Err(WriteError::BadRequest(format!("分组不存在：{gid}")));
        };
        let rep = store
            .mutate_workflow(
                &WorkflowMutation::DeleteTagGroup {
                    id: gid.to_string(),
                },
                "删除标签分组",
            )
            .map_err(map_store_err)?;
        Ok(store_op_result(
            0,
            vec![],
            json!({"id": gid, "name": found.name, "tags": found.members_lower}),
            rep.history,
        ))
    })
}

pub fn savedfilter_list_managed(lib: &Path) -> Vec<Value> {
    with_managed_store(lib, None, |store| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        Ok(meta
            .saved_filters
            .into_iter()
            .map(|f| {
                let rule: Value = serde_json::from_str(&f.rule_json).unwrap_or_else(|_| json!({}));
                json!({
                    "id": f.id,
                    "name": f.name,
                    "rule": rule,
                    "legacy": false,
                })
            })
            .collect())
    })
    .unwrap_or_default()
}

pub fn savedfilter_create_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    name: &str,
    norm_rule: &Value,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        if meta.saved_filters.len() >= crate::savedfilter::MAX_FILTERS {
            return Err(WriteError::BadRequest(format!(
                "已存筛选最多 {} 条",
                crate::savedfilter::MAX_FILTERS
            )));
        }
        let used: HashSet<String> = meta.saved_filters.iter().map(|f| f.id.clone()).collect();
        let fid = new_id(&used);
        let row = SavedFilterRow {
            id: fid.clone(),
            name: name.to_string(),
            rule_json: serde_json::to_string(norm_rule)
                .map_err(|e| WriteError::Io(e.to_string()))?,
            sort_order: meta.saved_filters.len() as i64,
            updated_at_ms: now_ms(),
        };
        let next_count = meta.saved_filters.len() + 1;
        let rep = store
            .mutate_workflow(&WorkflowMutation::UpsertSavedFilter(row), "新建已存筛选")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            1,
            vec![fid.clone()],
            json!({"id": fid, "name": name, "count": next_count}),
            rep.history,
        ))
    })
}

pub fn savedfilter_update_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    new_name: Option<String>,
    new_rule: Option<Value>,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let Some(mut row) = meta.saved_filters.into_iter().find(|f| f.id == fid) else {
            return Err(WriteError::BadRequest(format!("已存筛选不存在：{fid}")));
        };
        let mut changed = false;
        if let Some(nn) = new_name {
            if nn != row.name {
                row.name = nn;
                changed = true;
            }
        }
        if let Some(nr) = new_rule {
            let next_json =
                serde_json::to_string(&nr).map_err(|e| WriteError::Io(e.to_string()))?;
            if next_json != row.rule_json {
                row.rule_json = next_json;
                changed = true;
            }
        }
        let nm = row.name.clone();
        if !changed {
            return Ok(op_result(
                0,
                None,
                vec![],
                vec!["没有字段变化，未写盘".into()],
                vec![fid.to_string()],
                json!({"id": fid, "name": nm}),
            ));
        }
        row.updated_at_ms = now_ms();
        let rep = store
            .mutate_workflow(&WorkflowMutation::UpsertSavedFilter(row), "更新已存筛选")
            .map_err(map_store_err)?;
        Ok(store_op_result(
            1,
            vec![fid.to_string()],
            json!({"id": fid, "name": nm}),
            rep.history,
        ))
    })
}

pub fn savedfilter_delete_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    fid: &str,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let meta = store.load_meta_snapshot().map_err(map_store_err)?;
        let Some(found) = meta.saved_filters.into_iter().find(|f| f.id == fid) else {
            return Err(WriteError::BadRequest(format!("已存筛选不存在：{fid}")));
        };
        let rep = store
            .mutate_workflow(
                &WorkflowMutation::DeleteSavedFilter {
                    id: fid.to_string(),
                },
                "删除已存筛选",
            )
            .map_err(map_store_err)?;
        let _ = store.record_sync_tombstones(&[("saved_filter", fid)], now_ms());
        Ok(store_op_result(
            1,
            vec![fid.to_string()],
            json!({"id": fid, "name": found.name}),
            rep.history,
        ))
    })
}

// ============================================================================
// Rename, Trash, Import & Dup Merge
// ============================================================================

pub fn rename_item_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    iid: &str,
    new_name: &str,
    force: bool,
) -> WResult<Value> {
    rename_item_store(lib, loaded_lib, iid, new_name, false, force)
}

fn compute_inplace_sibling_rel(
    store: &Store,
    row: &AssetRow,
    new_stem: &str,
) -> WResult<(String, PathBuf, PathBuf)> {
    let old_abs = store
        .resolve_asset_abs_path(&row.root_id, &row.rel_path)
        .map_err(map_store_err)?;
    let root_abs = store
        .in_place_roots()
        .map_err(map_store_err)?
        .into_iter()
        .find(|r| r.root_id == row.root_id)
        .map(|r| PathBuf::from(r.abs_path))
        .unwrap_or_else(|| store.root_dir().to_path_buf());
    let disk_ext = old_abs
        .extension()
        .and_then(|s| s.to_str())
        .filter(|s| !s.is_empty())
        .map(str::to_string)
        .unwrap_or_else(|| row.ext.clone());
    let new_fname = if disk_ext.is_empty() {
        new_stem.to_string()
    } else {
        format!("{new_stem}.{disk_ext}")
    };
    let old_rel = row.rel_path.trim_start_matches('/');
    let new_rel = match Path::new(old_rel)
        .parent()
        .filter(|p| !p.as_os_str().is_empty())
    {
        Some(parent) => format!(
            "{}/{new_fname}",
            parent.to_string_lossy().replace('\\', "/")
        ),
        None => new_fname,
    };
    let new_abs = store
        .resolve_asset_abs_path(&row.root_id, &new_rel)
        .map_err(map_store_err)?;
    if !path_is_inside(&new_abs, &root_abs) {
        return Err(WriteError::BadRequest(format!(
            "重命名目标越出原位库根目录：{new_rel}"
        )));
    }
    Ok((new_rel, old_abs, new_abs))
}

pub fn rename_item_store(
    lib: &Path,
    loaded_lib: Option<&Library>,
    iid: &str,
    new_name: &str,
    rename_disk: bool,
    force: bool,
) -> WResult<Value> {
    let nn = clean_name(new_name).map_err(WriteError::BadRequest)?;
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable_for_lib(&lib, loaded_lib, force)?;
    let _write_lock = acquire_write_lock_for_lib(&lib, loaded_lib)?;

    with_managed_store(&lib, loaded_lib, |store| {
        let rows = store
            .load_assets_by_ids(&[iid.to_string()])
            .map_err(map_store_err)?;
        let Some(row) = rows.into_iter().next() else {
            return Err(WriteError::BadRequest(format!("条目不存在：{iid}")));
        };
        let is_inplace = store.mode() == StoreMode::InPlace;
        if row.name == nn && !(is_inplace && rename_disk) {
            return Err(WriteError::BadRequest("新旧名字相同，不需要改名".into()));
        }
        let old = row.name.clone();
        if is_inplace && !rename_disk {
            let rep = store
                .update_assets_batch(
                    &[AssetPatch {
                        asset_id: iid.to_string(),
                        name: Some(nn.clone()),
                        ..Default::default()
                    }],
                    &format!("重命名标题《{nn}》"),
                )
                .map_err(map_store_err)?;
            return Ok(json!({
                "id": iid,
                "old": old,
                "new": nn,
                "renameDisk": false,
                "diskRenamed": false,
                "journal": Value::Null,
                "touched": [],
                "history": rep.history,
            }));
        }
        let new_rel = if is_inplace {
            let (nr, old_abs, new_abs) = compute_inplace_sibling_rel(store, &row, &nn)?;
            let same_ci = old_abs.to_string_lossy().to_lowercase()
                == new_abs.to_string_lossy().to_lowercase();
            if old_abs == new_abs && row.name == nn {
                return Err(WriteError::BadRequest("新旧名字相同，不需要改名".into()));
            }
            if !same_ci && new_abs.exists() {
                return Err(WriteError::BadRequest(format!(
                    "目标磁盘文件已存在，取消重命名：{}",
                    new_abs.display()
                )));
            }
            nr
        } else {
            managed_media_rel_path(iid, &nn, &row.ext)
        };
        let rep = store
            .move_assets_batch(
                &[(iid.to_string(), new_rel.clone(), nn.clone())],
                &format!("重命名《{nn}》"),
            )
            .map_err(map_store_err)?;
        Ok(json!({
            "id": iid,
            "old": old,
            "new": nn,
            "renameDisk": is_inplace && rename_disk,
            "diskRenamed": true,
            "relPath": new_rel,
            "journal": Value::Null,
            "touched": [],
            "history": rep.history,
        }))
    })
}

pub fn rename_batch_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    pairs: &[(String, String)],
    force: bool,
) -> WResult<Value> {
    rename_batch_store(lib, loaded_lib, pairs, false, force)
}

/// Compute per-item `rename.batch` preview (before/after + conflict/validation status) on a
/// `ManagedV1` or `InPlace` library without mutating disk or SQLite.
pub fn preview_rename_batch_store(
    lib: &Path,
    loaded_lib: Option<&Library>,
    pairs: &[(String, String)],
    rename_disk: bool,
) -> WResult<(Vec<String>, Value)> {
    with_managed_store(lib, loaded_lib, |store| {
        let is_inplace = store.mode() == StoreMode::InPlace;
        let eff_rename_disk = is_inplace && rename_disk;
        let ids: Vec<String> = pairs.iter().map(|(id, _)| id.clone()).collect();
        let rows = if ids.is_empty() {
            Vec::new()
        } else {
            store.load_assets_by_ids(&ids).map_err(map_store_err)?
        };
        let by_id: HashMap<String, AssetRow> =
            rows.into_iter().map(|r| (r.id.clone(), r)).collect();

        let mut items_out: Vec<Value> = Vec::with_capacity(pairs.len());
        let mut failed: Vec<Value> = Vec::new();
        let mut lines: Vec<String> = Vec::new();
        let mut seen_iids: HashSet<String> = HashSet::with_capacity(pairs.len());
        let mut seen_targets: HashSet<String> = HashSet::new();
        let mut valid_cnt = 0usize;

        for (iid, raw_nn) in pairs {
            let old_name = by_id.get(iid).map(|r| r.name.clone()).unwrap_or_default();
            let ext = by_id.get(iid).map(|r| r.ext.clone()).unwrap_or_default();
            if !seen_iids.insert(iid.clone()) {
                let reason = "重复的条目 id".to_string();
                failed.push(json!({"id": iid, "reason": reason}));
                items_out.push(json!({
                    "id": iid,
                    "old": old_name,
                    "new": raw_nn,
                    "ext": ext,
                    "ok": false,
                    "changed": false,
                    "reason": reason,
                }));
                continue;
            }
            let nn = match clean_name(raw_nn) {
                Ok(n) => n,
                Err(e) => {
                    failed.push(json!({"id": iid, "reason": e}));
                    items_out.push(json!({
                        "id": iid,
                        "old": old_name,
                        "new": raw_nn,
                        "ext": ext,
                        "ok": false,
                        "changed": false,
                        "reason": e,
                    }));
                    continue;
                }
            };
            let Some(row) = by_id.get(iid) else {
                let reason = format!("条目不存在：{iid}");
                failed.push(json!({"id": iid, "reason": reason}));
                items_out.push(json!({
                    "id": iid,
                    "old": "",
                    "new": nn,
                    "ext": "",
                    "ok": false,
                    "changed": false,
                    "reason": reason,
                }));
                continue;
            };
            if row.name == nn && !eff_rename_disk {
                let reason = "新旧名字相同，不需要改名".to_string();
                failed.push(json!({"id": iid, "reason": reason}));
                items_out.push(json!({
                    "id": iid,
                    "old": row.name,
                    "new": nn,
                    "ext": row.ext,
                    "ok": false,
                    "changed": false,
                    "reason": reason,
                }));
                continue;
            }
            if eff_rename_disk {
                match compute_inplace_sibling_rel(store, row, &nn) {
                    Ok((nr, old_abs, new_abs)) => {
                        let norm_new = new_abs.to_string_lossy().to_lowercase();
                        let same_ci = old_abs.to_string_lossy().to_lowercase() == norm_new;
                        if old_abs == new_abs && row.name == nn {
                            let reason = "新旧名字相同，不需要改名".to_string();
                            failed.push(json!({"id": iid, "reason": reason}));
                            items_out.push(json!({
                                "id": iid,
                                "old": row.name,
                                "new": nn,
                                "ext": row.ext,
                                "ok": false,
                                "changed": false,
                                "reason": reason,
                            }));
                            continue;
                        }
                        if (!same_ci && new_abs.exists()) || !seen_targets.insert(norm_new) {
                            let reason = format!("目标磁盘文件已存在或冲突：{nr}");
                            failed.push(json!({"id": iid, "reason": reason}));
                            items_out.push(json!({
                                "id": iid,
                                "old": row.name,
                                "new": nn,
                                "ext": row.ext,
                                "ok": false,
                                "changed": true,
                                "reason": reason,
                            }));
                            continue;
                        }
                    }
                    Err(e) => {
                        let reason = e.to_string();
                        failed.push(json!({"id": iid, "reason": reason}));
                        items_out.push(json!({
                            "id": iid,
                            "old": row.name,
                            "new": nn,
                            "ext": row.ext,
                            "ok": false,
                            "changed": row.name != nn,
                            "reason": reason,
                        }));
                        continue;
                    }
                }
            }
            valid_cnt += 1;
            if lines.len() < 20 {
                lines.push(format!("{iid}: 《{}》→《{nn}》", row.name));
            }
            items_out.push(json!({
                "id": iid,
                "old": row.name,
                "new": nn,
                "ext": row.ext,
                "ok": true,
                "changed": true,
                "reason": Value::Null,
            }));
        }

        let mode_note = if is_inplace && !rename_disk {
            "（仅改显示标题，不改磁盘文件名）"
        } else if eff_rename_disk {
            "（同步重命名磁盘文件）"
        } else {
            ""
        };
        lines.insert(
            0,
            format!(
                "批量重命名预览{mode_note}：有效 {valid_cnt} 条，跳过/冲突 {} 条",
                failed.len()
            ),
        );
        let extra = json!({
            "renamed": valid_cnt,
            "valid": valid_cnt,
            "renameDisk": eff_rename_disk,
            "items": items_out,
            "failed": failed,
        });
        Ok((lines, extra))
    })
}

pub fn rename_batch_store(
    lib: &Path,
    loaded_lib: Option<&Library>,
    pairs: &[(String, String)],
    rename_disk: bool,
    force: bool,
) -> WResult<Value> {
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable_for_lib(&lib, loaded_lib, force)?;
    let _write_lock = acquire_write_lock_for_lib(&lib, loaded_lib)?;
    if pairs.is_empty() {
        return Ok(json!({
            "renamed": 0,
            "failed": [],
            "touched": [],
            "items": [],
            "journal": Value::Null,
        }));
    }

    with_managed_store(&lib, loaded_lib, |store| {
        let is_inplace = store.mode() == StoreMode::InPlace;
        let ids: Vec<String> = pairs.iter().map(|(id, _)| id.clone()).collect();
        let rows = store.load_assets_by_ids(&ids).map_err(map_store_err)?;
        let by_id: HashMap<String, AssetRow> =
            rows.into_iter().map(|r| (r.id.clone(), r)).collect();

        if is_inplace && !rename_disk {
            let mut patches: Vec<AssetPatch> = Vec::new();
            let mut items_out: Vec<Value> = Vec::new();
            let mut failed: Vec<Value> = Vec::new();
            let mut seen_iids: HashSet<String> = HashSet::with_capacity(pairs.len());
            for (iid, raw_nn) in pairs {
                if !seen_iids.insert(iid.clone()) {
                    failed.push(json!({"id": iid, "reason": "重复的条目 id"}));
                    continue;
                }
                let nn = match clean_name(raw_nn) {
                    Ok(n) => n,
                    Err(e) => {
                        failed.push(json!({"id": iid, "reason": e}));
                        continue;
                    }
                };
                let Some(row) = by_id.get(iid) else {
                    failed.push(json!({"id": iid, "reason": format!("条目不存在：{iid}")}));
                    continue;
                };
                if row.name == nn {
                    failed.push(json!({"id": iid, "reason": "新旧名字相同，不需要改名"}));
                    continue;
                }
                patches.push(AssetPatch {
                    asset_id: iid.clone(),
                    name: Some(nn.clone()),
                    ..Default::default()
                });
                items_out.push(json!({"id": iid, "old": row.name, "new": nn, "ext": row.ext}));
            }
            if patches.is_empty() {
                return Ok(json!({
                    "renamed": 0,
                    "renameDisk": false,
                    "diskRenamed": false,
                    "failed": failed,
                    "touched": [],
                    "items": [],
                    "journal": Value::Null,
                }));
            }
            let rep = store
                .update_assets_batch(&patches, &format!("批量重命名标题 ({})", patches.len()))
                .map_err(map_store_err)?;
            return Ok(json!({
                "renamed": items_out.len(),
                "renameDisk": false,
                "diskRenamed": false,
                "failed": failed,
                "touched": [],
                "items": items_out,
                "journal": Value::Null,
                "history": rep.history,
            }));
        }

        let mut moves: Vec<(String, String, String)> = Vec::new();
        let mut items_out: Vec<Value> = Vec::new();
        let mut failed: Vec<Value> = Vec::new();
        let mut seen_iids: HashSet<String> = HashSet::with_capacity(pairs.len());
        let mut seen_targets: HashSet<String> = HashSet::new();

        for (iid, raw_nn) in pairs {
            if !seen_iids.insert(iid.clone()) {
                failed.push(json!({"id": iid, "reason": "重复的条目 id"}));
                continue;
            }
            let nn = match clean_name(raw_nn) {
                Ok(n) => n,
                Err(e) => {
                    failed.push(json!({"id": iid, "reason": e}));
                    continue;
                }
            };
            let Some(row) = by_id.get(iid) else {
                failed.push(json!({"id": iid, "reason": format!("条目不存在：{iid}")}));
                continue;
            };
            if row.name == nn && !(is_inplace && rename_disk) {
                failed.push(json!({"id": iid, "reason": "新旧名字相同，不需要改名"}));
                continue;
            }
            let new_rel = if is_inplace {
                match compute_inplace_sibling_rel(store, row, &nn) {
                    Ok((nr, old_abs, new_abs)) => {
                        let norm_new = new_abs.to_string_lossy().to_lowercase();
                        let same_ci = old_abs.to_string_lossy().to_lowercase() == norm_new;
                        if old_abs == new_abs && row.name == nn {
                            failed.push(json!({"id": iid, "reason": "新旧名字相同，不需要改名"}));
                            continue;
                        }
                        if (!same_ci && new_abs.exists()) || !seen_targets.insert(norm_new) {
                            failed.push(json!({"id": iid, "reason": format!("目标磁盘文件已存在或冲突：{nr}")}));
                            continue;
                        }
                        nr
                    }
                    Err(e) => {
                        failed.push(json!({"id": iid, "reason": e.to_string()}));
                        continue;
                    }
                }
            } else {
                managed_media_rel_path(iid, &nn, &row.ext)
            };
            moves.push((iid.clone(), new_rel, nn.clone()));
            items_out.push(json!({"id": iid, "old": row.name, "new": nn, "ext": row.ext}));
        }

        if moves.is_empty() {
            return Ok(json!({
                "renamed": 0,
                "renameDisk": is_inplace && rename_disk,
                "diskRenamed": false,
                "failed": failed,
                "touched": [],
                "items": [],
                "journal": Value::Null,
            }));
        }

        let rep = store
            .move_assets_batch(&moves, &format!("批量重命名 ({})", moves.len()))
            .map_err(map_store_err)?;
        Ok(json!({
            "renamed": items_out.len(),
            "renameDisk": is_inplace && rename_disk,
            "diskRenamed": true,
            "failed": failed,
            "touched": [],
            "items": items_out,
            "journal": Value::Null,
            "history": rep.history,
        }))
    })
}

pub fn list_trash_managed(lib: &Path, loaded_lib: Option<&Library>) -> Vec<Value> {
    let res = with_managed_store(lib, loaded_lib, |store| {
        let mut stmt = store
            .conn()
            .prepare(
                "SELECT id, name, ext, size_bytes, deleted_at_ms, root_id, rel_path
                 FROM assets WHERE is_deleted != 0 ORDER BY deleted_at_ms DESC, id ASC",
            )
            .map_err(|e| WriteError::Io(e.to_string()))?;
        let mut raw_rows: Vec<(String, String, String, i64, Option<i64>, String, String)> =
            Vec::new();
        let rows = stmt
            .query_map([], |r| {
                Ok((
                    r.get::<_, String>(0)?,
                    r.get::<_, String>(1)?,
                    r.get::<_, String>(2)?,
                    r.get::<_, i64>(3)?,
                    r.get::<_, Option<i64>>(4)?,
                    r.get::<_, String>(5)?,
                    r.get::<_, String>(6)?,
                ))
            })
            .map_err(|e| WriteError::Io(e.to_string()))?;
        for item in rows.flatten() {
            raw_rows.push(item);
        }
        drop(stmt);
        let fallback_root = if store.mode() == StoreMode::InPlace {
            store.root_dir().to_path_buf()
        } else {
            store.root_dir().join("media")
        };
        let mut out = Vec::with_capacity(raw_rows.len());
        for (id, name, ext, size, del_ts, root_id, rel) in raw_rows {
            let abs = store
                .resolve_asset_abs_path(&root_id, &rel)
                .unwrap_or_else(|_| fallback_root.join(rel.trim_start_matches('/')));
            let dir = abs
                .parent()
                .map(Path::to_path_buf)
                .unwrap_or_else(|| fallback_root.clone());
            out.push(json!({
                "id": id,
                "name": name,
                "ext": ext,
                "size": size,
                "deletedTime": del_ts.unwrap_or(0),
                "dir": dir.to_string_lossy().into_owned(),
            }));
        }
        Ok(out)
    });
    res.unwrap_or_default()
}

pub fn trash_empty_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    ids: Option<&[String]>,
    force: bool,
) -> WResult<Value> {
    trash_empty_managed_with_jdir(lib, loaded_lib, ids, None, force)
}

pub fn trash_empty_managed_with_jdir(
    lib: &Path,
    loaded_lib: Option<&Library>,
    ids: Option<&[String]>,
    journal_dir: Option<&Path>,
    force: bool,
) -> WResult<Value> {
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable_for_lib(&lib, loaded_lib, force)?;
    let _write_lock = acquire_write_lock_for_lib(&lib, loaded_lib)?;

    // Red-line check: NEVER allow trash.empty in In-Place mode.
    let is_inplace = loaded_lib.is_some_and(|l| l.mode == LibraryMode::InPlace)
        || with_managed_store(&lib, loaded_lib, |s| Ok(s.mode() == StoreMode::InPlace))
            .unwrap_or(false);
    if is_inplace {
        return Err(WriteError::Refused(
            "原位模式禁止执行 trash.empty：物理文件只能由原生层调系统废纸篓（NSFileManager.trashItem）后通过 trash.remove_catalog 移除索引记录".into(),
        ));
    }

    let want_set: Option<HashSet<String>> = ids.map(|a| a.iter().cloned().collect());
    let rows = list_trash_managed(&lib, loaded_lib);
    let target_ids: Vec<String> = rows
        .into_iter()
        .filter_map(|r| r.get("id").and_then(|v| v.as_str()).map(str::to_string))
        .filter(|id| want_set.as_ref().is_none_or(|s| s.contains(id)))
        .collect();

    if target_ids.is_empty() {
        return Ok(json!({
            "removed": 0,
            "ids": [],
            "quarantine": Value::Null,
            "journal": Value::Null,
            "manifest": Value::Null,
            "notes": ["回收站里没有匹配的条目"],
        }));
    }

    with_managed_store(&lib, loaded_lib, |store| {
        if store.mode() == StoreMode::InPlace {
            return Err(WriteError::Refused(
                "原位模式禁止执行 trash.empty：物理文件只能由原生层调系统废纸篓后回调移除索引记录".into(),
            ));
        }
        let stamp = ts_name();
        let lib_id = store.library_id().to_string();
        let qbase = journal_dir
            .map(Path::to_path_buf)
            .unwrap_or_else(|| state_dir_default(None).join("m2-journal"));
        let qdir = qbase.join("trash").join(&lib_id).join(&stamp);
        let (removed, rep) = store
            .quarantine_delete_assets(&target_ids, &qdir, &format!("清空回收站 ({})", target_ids.len()))
            .map_err(map_store_err)?;
        let tombs: Vec<(&str, &str)> = removed.iter().map(|id| ("asset", id.as_str())).collect();
        let _ = store.record_sync_tombstones(&tombs, now_ms());

        let manifest_path = qdir.join("manifest.json");
        atomic_write_json(
            &json!({
                "time": stamp,
                "library": lib.to_string_lossy().into_owned(),
                "library_key": lib_id,
                "count": removed.len(),
                "ids": removed,
            }),
            &manifest_path,
        )?;
        Ok(json!({
            "removed": removed.len(),
            "ids": removed,
            "quarantine": qdir.to_string_lossy().into_owned(),
            "journal": Value::Null,
            "manifest": manifest_path.to_string_lossy().into_owned(),
            "notes": [],
            "history": rep.history,
        }))
    })
}

pub fn trash_move_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    ids: &[String],
    force: bool,
) -> WResult<Value> {
    let clean = clean_nonempty_unique_ids(ids);
    if clean.is_empty() {
        return Err(WriteError::BadRequest("trash.move：至少需要一个条目 id".into()));
    }
    let now = now_ms();
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rows = store.load_assets_by_ids(&clean).map_err(map_store_err)?;
        let existing: HashSet<String> = rows.into_iter().map(|r| r.id).collect();
        let mut patches = Vec::new();
        let mut notes = Vec::new();
        for id in &clean {
            if !existing.contains(id) {
                notes.push(format!("条目不存在，跳过：{id}"));
                continue;
            }
            patches.push(AssetPatch {
                asset_id: id.clone(),
                is_deleted: Some(true),
                deleted_at_ms: Some(Some(now)),
                ..Default::default()
            });
        }
        if patches.is_empty() {
            return Err(WriteError::BadRequest("未找到可移入回收站的条目".into()));
        }
        let is_inplace = store.mode() == StoreMode::InPlace;
        let label = if is_inplace {
            format!("从 Trove 索引隐藏 ({})", patches.len())
        } else {
            format!("移至回收站 ({})", patches.len())
        };
        let rep = store
            .update_assets_batch(&patches, &label)
            .map_err(map_store_err)?;
        Ok(json!({
            "updated": rep.touched_asset_ids.len(),
            "ids": rep.touched_asset_ids,
            "hiddenOnly": is_inplace,
            "mode": store.mode().as_str(),
            "notes": notes,
            "journal": Value::Null,
            "history": rep.history,
        }))
    })
}

pub fn trash_restore_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    ids: &[String],
    force: bool,
) -> WResult<Value> {
    let clean = clean_nonempty_unique_ids(ids);
    if clean.is_empty() {
        return Err(WriteError::BadRequest("trash.restore：至少需要一个条目 id".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rows = store.load_assets_by_ids(&clean).map_err(map_store_err)?;
        let existing: HashSet<String> = rows.into_iter().map(|r| r.id).collect();
        let mut patches = Vec::new();
        let mut notes = Vec::new();
        for id in &clean {
            if !existing.contains(id) {
                notes.push(format!("条目不存在，跳过：{id}"));
                continue;
            }
            patches.push(AssetPatch {
                asset_id: id.clone(),
                is_deleted: Some(false),
                deleted_at_ms: Some(None),
                ..Default::default()
            });
        }
        if patches.is_empty() {
            return Err(WriteError::BadRequest("未找到可恢复的条目".into()));
        }
        let is_inplace = store.mode() == StoreMode::InPlace;
        let label = if is_inplace {
            format!("从隐藏列表恢复 ({})", patches.len())
        } else {
            format!("从回收站恢复 ({})", patches.len())
        };
        let rep = store
            .update_assets_batch(&patches, &label)
            .map_err(map_store_err)?;
        Ok(json!({
            "updated": rep.touched_asset_ids.len(),
            "ids": rep.touched_asset_ids,
            "mode": store.mode().as_str(),
            "notes": notes,
            "journal": Value::Null,
            "history": rep.history,
        }))
    })
}

pub fn trash_remove_catalog_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    ids: &[String],
    force: bool,
) -> WResult<Value> {
    let clean = clean_nonempty_unique_ids(ids);
    if clean.is_empty() {
        return Err(WriteError::BadRequest("trash.remove_catalog：至少需要一个条目 id".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .remove_assets_from_catalog(&clean, &format!("移除索引记录 ({})", clean.len()))
            .map_err(map_store_err)?;
        let tombs: Vec<(&str, &str)> = rep
            .touched_asset_ids
            .iter()
            .map(|id| ("asset", id.as_str()))
            .collect();
        let _ = store.record_sync_tombstones(&tombs, now_ms());
        Ok(json!({
            "removed": rep.touched_asset_ids.len(),
            "ids": rep.touched_asset_ids,
            "journal": Value::Null,
            "history": rep.history,
        }))
    })
}

pub fn missing_relink_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    iid: &str,
    new_path: &str,
    force: bool,
) -> WResult<Value> {
    let id = iid.trim();
    let p = new_path.trim();
    if id.is_empty() {
        return Err(WriteError::BadRequest("missing.relink：条目 id 不能为空".into()));
    }
    if p.is_empty() {
        return Err(WriteError::BadRequest("missing.relink：新文件路径不能为空".into()));
    }
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        if store.mode() == StoreMode::Managed {
            let cand = Path::new(p);
            if cand.is_absolute() {
                let media_root = fs::canonicalize(store.root_dir().join("media"))
                    .unwrap_or_else(|_| store.root_dir().join("media"));
                let cand_canon = fs::canonicalize(cand).map_err(|_| {
                    WriteError::BadRequest(format!("重定位目标文件不存在：{p}"))
                })?;
                if !path_is_inside(&cand_canon, &media_root) {
                    if !cand_canon.is_file() {
                        return Err(WriteError::BadRequest(format!(
                            "重定位目标不是普通文件：{}",
                            cand_canon.display()
                        )));
                    }
                    let rows = store
                        .load_assets_by_ids(&[id.to_string()])
                        .map_err(map_store_err)?;
                    let Some(row) = rows.into_iter().next() else {
                        return Err(WriteError::BadRequest(format!("条目不存在：{id}")));
                    };
                    let target_ext = cand_canon
                        .extension()
                        .and_then(|s| s.to_str())
                        .map(trove_types::norm_ext)
                        .filter(|s| !s.is_empty())
                        .unwrap_or_else(|| row.ext.clone());
                    let base_name = if row.name.trim().is_empty() {
                        cand_canon
                            .file_stem()
                            .and_then(|s| s.to_str())
                            .filter(|s| !s.is_empty())
                            .unwrap_or(id)
                            .to_string()
                    } else {
                        row.name.clone()
                    };
                    let mut chosen_rel = managed_media_rel_path(id, &base_name, &target_ext);
                    let mut dst_abs = media_root.join(&chosen_rel);
                    if dst_abs.exists() {
                        for n in 1usize..=999 {
                            let alt_rel = managed_media_rel_path(
                                id,
                                &format!("{base_name}_relink_{n}"),
                                &target_ext,
                            );
                            let alt_abs = media_root.join(&alt_rel);
                            if !alt_abs.exists() {
                                chosen_rel = alt_rel;
                                dst_abs = alt_abs;
                                break;
                            }
                        }
                    }
                    if !path_is_inside(&dst_abs, &media_root) {
                        return Err(WriteError::BadRequest(
                            "missing.relink：目标路径越出托管库 media 目录".into(),
                        ));
                    }
                    if let Some(parent) = dst_abs.parent() {
                        fs::create_dir_all(parent).map_err(|e| WriteError::Io(e.to_string()))?;
                    }
                    copy_entry_fast(&cand_canon, &dst_abs)?;
                    let relink_cas = trove_store::compute_cas_hashes_streaming(&dst_abs)
                        .ok()
                        .flatten();
                    match store.relink_missing_asset(
                        id,
                        &chosen_rel,
                        &format!("重定位缺失文件 {id}"),
                    ) {
                        Ok(rep) => {
                            if let Some((ref pref, ref sha)) = relink_cas {
                                let _ = store.update_asset_cas_hashes(
                                    id,
                                    Some(pref.as_slice()),
                                    Some(sha.as_slice()),
                                );
                            }
                            return Ok(json!({
                                "id": id,
                                "path": dst_abs.to_string_lossy().into_owned(),
                                "sourcePath": p,
                                "relPath": chosen_rel,
                                "copied": true,
                                "updated": rep.touched_asset_ids.len(),
                                "ids": rep.touched_asset_ids,
                                "touchedAssetIds": rep.touched_asset_ids,
                                "journal": Value::Null,
                                "history": rep.history,
                            }));
                        }
                        Err(e) => {
                            let _ = fs::remove_file(&dst_abs);
                            return Err(map_store_err(e));
                        }
                    }
                }
            }
        }
        let rep = store
            .relink_missing_asset(id, p, &format!("重定位缺失文件 {id}"))
            .map_err(map_store_err)?;
        if let Ok(rows) = store.load_assets_by_ids(&[id.to_string()]) {
            if let Some(row) = rows.first() {
                if let Ok(abs) = store.resolve_asset_abs_path(&row.root_id, &row.rel_path) {
                    if let Ok(Some((pref, sha))) = trove_store::compute_cas_hashes_streaming(&abs) {
                        let _ = store.update_asset_cas_hashes(
                            id,
                            Some(pref.as_slice()),
                            Some(sha.as_slice()),
                        );
                    }
                }
            }
        }
        Ok(json!({
            "id": id,
            "path": p,
            "copied": false,
            "updated": rep.touched_asset_ids.len(),
            "ids": rep.touched_asset_ids,
            "touchedAssetIds": rep.touched_asset_ids,
            "journal": Value::Null,
            "history": rep.history,
        }))
    })
}

fn snapshots_dir_for_store(store: &Store, loaded_lib: Option<&Library>) -> PathBuf {
    let sdir = loaded_lib
        .and_then(|l| l.state_dir.clone())
        .unwrap_or_else(|| state_dir_default(None));
    sdir.join("snapshots").join(store.library_id())
}

pub fn snapshot_create_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    dst_path: &str,
    _force: bool,
) -> WResult<Value> {
    let raw = dst_path.trim();
    let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    with_managed_store(&lib_canon, loaded_lib, |store| {
        let dst = if raw.is_empty() {
            let sdir = snapshots_dir_for_store(store, loaded_lib);
            fs::create_dir_all(&sdir).map_err(|e| WriteError::Io(e.to_string()))?;
            sdir.join(format!("snapshot-{}.sqlite", ts_name()))
        } else {
            let p = PathBuf::from(raw);
            if !p.is_absolute() {
                return Err(WriteError::BadRequest(format!(
                    "snapshot.create：path 必须是库外绝对路径（收到 {raw:?}）"
                )));
            }
            if path_is_inside(&p, &lib_canon) {
                return Err(WriteError::BadRequest(
                    "snapshot.create：快照文件不能写入库目录内".into(),
                ));
            }
            if p.exists() {
                return Err(WriteError::BadRequest(format!(
                    "snapshot.create：目标快照文件已存在：{}",
                    p.display()
                )));
            }
            if let Some(parent) = p.parent() {
                fs::create_dir_all(parent).map_err(|e| WriteError::Io(e.to_string()))?;
            }
            p
        };
        store
            .create_snapshot_vacuum_into(&dst)
            .map_err(map_store_err)?;
        let bytes = fs::metadata(&dst).map(|m| m.len()).unwrap_or(0);
        Ok(json!({
            "path": dst.to_string_lossy().into_owned(),
            "name": dst.file_name().and_then(|s| s.to_str()).unwrap_or(""),
            "bytes": bytes,
            "libraryId": store.library_id(),
            "mode": store.mode().as_str(),
        }))
    })
}

pub fn snapshot_list_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    dir_override: Option<&str>,
) -> WResult<Value> {
    let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    with_managed_store(&lib_canon, loaded_lib, |store| {
        let dir = match dir_override.map(str::trim).filter(|s| !s.is_empty()) {
            Some(d) => PathBuf::from(d),
            None => snapshots_dir_for_store(store, loaded_lib),
        };
        let mut items: Vec<(i64, Value)> = Vec::new();
        if dir.is_dir() {
            if let Ok(rd) = fs::read_dir(&dir) {
                for entry in rd.flatten() {
                    let p = entry.path();
                    if !p.is_file() {
                        continue;
                    }
                    let ext = p
                        .extension()
                        .and_then(|s| s.to_str())
                        .map(|s| s.to_ascii_lowercase())
                        .unwrap_or_default();
                    if ext != "sqlite" && ext != "db" {
                        continue;
                    }
                    let md = fs::metadata(&p).ok();
                    let bytes = md.as_ref().map(|m| m.len()).unwrap_or(0);
                    let mtime_ms = md
                        .as_ref()
                        .and_then(|m| m.modified().ok())
                        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                        .map(|d| d.as_millis() as i64)
                        .unwrap_or(0);
                    items.push((
                        mtime_ms,
                        json!({
                            "name": p.file_name().and_then(|s| s.to_str()).unwrap_or(""),
                            "path": p.to_string_lossy().into_owned(),
                            "bytes": bytes,
                            "mtimeMs": mtime_ms,
                        }),
                    ));
                }
            }
        }
        items.sort_by(|a, b| b.0.cmp(&a.0));
        let snaps: Vec<Value> = items.into_iter().map(|(_, v)| v).collect();
        Ok(json!({
            "dir": dir.to_string_lossy().into_owned(),
            "libraryId": store.library_id(),
            "snapshots": snaps,
            "count": snaps.len(),
        }))
    })
}

pub fn snapshot_restore_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    src_path: &str,
    force: bool,
) -> WResult<Value> {
    let raw = src_path.trim();
    if raw.is_empty() {
        return Err(WriteError::BadRequest("snapshot.restore：path 不能为空".into()));
    }
    let src = PathBuf::from(raw);
    if !src.is_absolute() || !src.is_file() {
        return Err(WriteError::BadRequest(format!(
            "snapshot.restore：快照文件不存在或不是绝对路径：{}",
            src.display()
        )));
    }
    let backup_dir = loaded_lib
        .and_then(|l| l.state_dir.clone())
        .unwrap_or_else(|| state_dir_default(None))
        .join("backups");
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .restore_from_snapshot(&src, Some(&backup_dir))
            .map_err(map_store_err)?;
        serde_json::to_value(rep).map_err(|e| WriteError::Io(e.to_string()))
    })
}

pub fn library_health_check_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
) -> WResult<Value> {
    library_health_check_managed_ex(lib, loaded_lib, None)
}

pub fn library_health_check_managed_ex(
    lib: &Path,
    loaded_lib: Option<&Library>,
    bit_rot: Option<&trove_store::BitRotCheckOptions>,
) -> WResult<Value> {
    let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    with_managed_store(&lib_canon, loaded_lib, |store| {
        let rep = store.health_check_ex(bit_rot).map_err(map_store_err)?;
        serde_json::to_value(rep).map_err(|e| WriteError::Io(e.to_string()))
    })
}

pub fn library_compact_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store.compact().map_err(map_store_err)?;
        serde_json::to_value(rep).map_err(|e| WriteError::Io(e.to_string()))
    })
}

pub fn xmp_sync_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    direction: &str,
    ids: Option<&[String]>,
    force: bool,
) -> WResult<Value> {
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store.sync_xmp_batch(direction, ids).map_err(map_store_err)?;
        serde_json::to_value(rep).map_err(|e| WriteError::Io(e.to_string()))
    })
}

fn resolve_conflict_scan_targets(
    lib_canon: &Path,
    loaded_lib: Option<&Library>,
) -> (Vec<PathBuf>, PathBuf) {
    let mut dirs: Vec<PathBuf> = Vec::with_capacity(2);
    let mut primary_db = lib_canon.join("catalog.sqlite");
    if let Some(l) = loaded_lib {
        if let Some(ref mtx) = l.store {
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            let root_dir = guard.root_dir().to_path_buf();
            primary_db = guard.db_path().to_path_buf();
            if guard.mode() == trove_store::StoreMode::InPlace {
                // In-Place iron law: ONLY scan/resolve inside `STATE_DIR/inplace/<id>/`,
                // NEVER touch the user's mounted original directory (`root_dir`).
                if let Some(db_parent) = primary_db.parent() {
                    dirs.push(db_parent.to_path_buf());
                }
            } else {
                dirs.push(root_dir.clone());
                if let Some(db_parent) = primary_db.parent() {
                    if db_parent != root_dir.as_path() {
                        dirs.push(db_parent.to_path_buf());
                    }
                }
            }
            return (dirs, primary_db);
        }
        if l.mode == LibraryMode::InPlace {
            if let Some(ref cat) = l.catalog_path {
                primary_db = cat.clone();
                if let Some(cp) = cat.parent() {
                    dirs.push(cp.to_path_buf());
                }
            }
            return (dirs, primary_db);
        }
    }
    if primary_db.is_file() || lib_canon.join("metadata.json").is_file() {
        dirs.push(lib_canon.to_path_buf());
        return (dirs, primary_db);
    }
    let sdir = loaded_lib
        .and_then(|l| l.state_dir.clone())
        .unwrap_or_else(|| state_dir_default(None));
    let reg = trove_store::load_inplace_registry(&sdir);
    if let Some(entry) = trove_store::find_inplace_registry_entry(&reg, lib_canon) {
        let cat = trove_store::inplace_catalog_path(&sdir, &entry.library_id);
        if let Some(cp) = cat.parent() {
            dirs.push(cp.to_path_buf());
        }
        primary_db = cat;
    }
    (dirs, primary_db)
}

pub fn conflict_inspect_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
) -> WResult<Value> {
    conflict_inspect_managed_ex(lib, loaded_lib, &[])
}

pub fn conflict_inspect_managed_ex(
    lib: &Path,
    loaded_lib: Option<&Library>,
    extra_conflict_paths: &[PathBuf],
) -> WResult<Value> {
    let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    let (dirs, primary_db) = resolve_conflict_scan_targets(&lib_canon, loaded_lib);
    let dir_refs: Vec<&Path> = dirs.iter().map(PathBuf::as_path).collect();
    let rep = Store::inspect_sync_conflicts_ex(&dir_refs, &primary_db, extra_conflict_paths)
        .map_err(map_store_err)?;
    serde_json::to_value(rep).map_err(|e| WriteError::Io(e.to_string()))
}

pub fn conflict_resolve_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    strategy: &str,
    conflict_file: Option<&str>,
) -> WResult<Value> {
    conflict_resolve_managed_ex(lib, loaded_lib, strategy, conflict_file, &[])
}

pub fn conflict_resolve_managed_ex(
    lib: &Path,
    loaded_lib: Option<&Library>,
    strategy: &str,
    conflict_file: Option<&str>,
    extra_conflict_paths: &[PathBuf],
) -> WResult<Value> {
    let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    let _write_lock = acquire_write_lock_for_lib(&lib_canon, loaded_lib)?;
    let (dirs, primary_db) = resolve_conflict_scan_targets(&lib_canon, loaded_lib);
    let dir_refs: Vec<&Path> = dirs.iter().map(PathBuf::as_path).collect();
    let archive_dir = loaded_lib
        .and_then(|l| l.state_dir.clone())
        .unwrap_or_else(|| state_dir_default(None))
        .join("backups")
        .join("conflict-archive");

    // Suspend the live SQLite Store handle BEFORE replacing/merging `catalog.sqlite` on disk!
    let mut suspended_live = false;
    if let Some(l) = loaded_lib {
        if let Some(ref mtx) = l.store {
            let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            if !guard.is_suspended() {
                guard.suspend().map_err(map_store_err)?;
                suspended_live = true;
            }
        }
    }

    let resolve_res = Store::resolve_sync_conflicts_ex(
        &dir_refs,
        &primary_db,
        strategy,
        conflict_file,
        extra_conflict_paths,
        Some(&archive_dir),
    );

    // Always resume the live Store handle (even if resolve failed) so handle is never left stranded.
    if suspended_live {
        if let Some(l) = loaded_lib {
            if let Some(ref mtx) = l.store {
                let mut guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
                let _ = guard.resume();
            }
        }
    }

    let rep = resolve_res.map_err(map_store_err)?;
    serde_json::to_value(rep).map_err(|e| WriteError::Io(e.to_string()))
}

fn collect_existing_asset_ids(
    store: &Store,
    loaded_lib: Option<&Library>,
) -> WResult<HashSet<String>> {
    if let Some(l) = loaded_lib {
        return Ok(l.id_to_idx.keys().cloned().collect());
    }
    let mut stmt = store
        .conn()
        .prepare_cached("SELECT id FROM assets")
        .map_err(|e| WriteError::Io(e.to_string()))?;
    let rows = stmt
        .query_map([], |r| r.get::<_, String>(0))
        .map_err(|e| WriteError::Io(e.to_string()))?;
    Ok(rows.filter_map(Result::ok).collect())
}

fn should_probe_v3_on_import(ext: &str) -> bool {
    let e = trove_types::norm_ext(ext);
    trove_core::nfo_probe::is_nfo_eligible_video_ext(&e)
        || matches!(
            e.as_str(),
            "ttf"
                | "otf"
                | "ttc"
                | "otc"
                | "woff"
                | "woff2"
                | "gltf"
                | "glb"
                | "obj"
                | "mtl"
                | "mtlx"
                | "usd"
                | "usda"
                | "usdc"
                | "usdz"
                | "fbx"
                | "json"
                | "plist"
                | "mp3"
                | "wav"
                | "flac"
                | "aiff"
                | "aif"
                | "m4a"
                | "ogg"
                | "opus"
        )
}

fn probe_v3_and_collect_enrichment(
    iid: &str,
    src: &Path,
    dst: &Path,
    ext: &str,
    v3_enrichments: &mut Vec<trove_store::compound_reconcile::V3ProbeEnrichment>,
) -> Option<trove_core::meta_probe::MediaMetaProbeV3> {
    if !should_probe_v3_on_import(ext) {
        return None;
    }
    let orig_fname = src.file_name().and_then(|s| s.to_str());
    let mut v3 = trove_core::meta_probe::probe_file_v3_with_name(dst, orig_fname);
    if trove_core::nfo_probe::is_nfo_eligible_video_ext(ext) {
        trove_core::meta_probe::attach_nfo_from_source_path(src, &mut v3);
    }
    if v3.domain_meta.is_some() || v3.extracted_text.is_some() || !v3.text_segments.is_empty() {
        let mut dm = v3.domain_meta.clone();
        if let Some(ref mut row) = dm {
            row.asset_id = iid.to_string();
        }
        v3_enrichments.push(trove_store::compound_reconcile::V3ProbeEnrichment {
            asset_id: iid.to_string(),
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
            domain_meta: dm,
            audio_waveform: None,
            extracted_text: v3.extracted_text.clone(),
            text_source_kind: v3.text_source_kind.clone(),
            text_segments: v3.text_segments.clone(),
        });
    }
    Some(v3)
}

fn apply_post_import_v2_v3(
    store: &mut Store,
    root_id: &str,
    v2_exts: &[ProbedV2MediaExt],
    v3_enrichments: &[trove_store::compound_reconcile::V3ProbeEnrichment],
) {
    for ext_row in v2_exts {
        let _ = store.set_asset_v2_media_ext(
            &ext_row.asset_id,
            ext_row.media_flags,
            ext_row.frame_count,
            ext_row.raw_preview_offset,
            ext_row.raw_preview_len,
            ext_row.color_profile.as_deref(),
        );
    }
    if !v3_enrichments.is_empty() {
        let _ = store.apply_v3_import_enrichments(root_id, v3_enrichments, &[]);
    }
}

#[allow(clippy::too_many_arguments)]
pub fn import_files_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    paths: &[String],
    folder_id: Option<&str>,
    tags: Option<&[String]>,
    force: bool,
    move_src: bool,
    overrides: Option<&HashMap<String, Value>>,
) -> WResult<Value> {
    let clean_tags: Vec<String> = tags
        .unwrap_or(&[])
        .iter()
        .map(|t| t.trim().to_string())
        .filter(|t| !t.is_empty())
        .collect();
    let folders_vec: Vec<String> = folder_id
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| vec![s.to_string()])
        .unwrap_or_default();

    with_locked_writable_store(lib, loaded_lib, force, |store, lib| {
        let is_inplace = store.mode() == StoreMode::InPlace;
        let mut target_fs_rel_dir: Option<String> = None;
        if let Some(fid) = folders_vec.first() {
            let meta = store.load_meta_snapshot().map_err(map_store_err)?;
            let Some(folder_row) = meta.folders.iter().find(|f| f.id == *fid) else {
                return Err(WriteError::BadRequest(format!("文件夹不存在：{fid}")));
            };
            if is_inplace && folder_row.source == "fs" {
                target_fs_rel_dir = folder_row.fs_rel_dir.clone();
            }
        }
        let primary_root_id = if is_inplace {
            store.primary_root_id().map_err(map_store_err)?
        } else {
            "managed".to_string()
        };
        let mut used = collect_existing_asset_ids(store, loaded_lib)?;

        let t = now_ms();
        let media_root = lib.join("media");
        let inplace_target_dir = match target_fs_rel_dir.as_deref().filter(|s| !s.is_empty()) {
            Some(rel) => lib.join(rel.trim_start_matches('/')),
            None => lib.to_path_buf(),
        };
        let mut upserts: Vec<AssetUpsert> = Vec::new();
        let mut v2_exts: Vec<ProbedV2MediaExt> = Vec::new();
        let mut v3_enrichments: Vec<trove_store::compound_reconcile::V3ProbeEnrichment> = Vec::new();
        let mut imported_ids: Vec<String> = Vec::new();
        let mut skipped: Vec<Value> = Vec::new();
        let mut notes: Vec<String> = Vec::new();
        let mut copied_paths: Vec<PathBuf> = Vec::new();
        let mut pending_move_removals: Vec<(PathBuf, PathBuf)> = Vec::new();

        for raw_src in paths {
            let src = PathBuf::from(raw_src);
            if !src.is_file() {
                skipped.push(json!({"path": raw_src, "reason": "文件不存在或不是文件"}));
                continue;
            }
            if is_inplace && path_is_inside(&src, lib) {
                skipped.push(json!({"path": raw_src, "reason": "源文件已在原位挂载目录内，请直接触发对账"}));
                continue;
            }
            let iid = new_id(&used);
            used.insert(iid.clone());
            let ext = src
                .extension()
                .and_then(|s| s.to_str())
                .map(str::to_lowercase)
                .unwrap_or_default();
            let name = src
                .file_stem()
                .and_then(|s| s.to_str())
                .filter(|s| !s.is_empty())
                .unwrap_or(&iid)
                .to_string();
            let (rel_path, dst) = if is_inplace {
                let safe_stem = clean_name(&name).unwrap_or_else(|_| iid.clone());
                let disk_ext = src
                    .extension()
                    .and_then(|s| s.to_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(ext.as_str());
                let mut cand = if disk_ext.is_empty() {
                    safe_stem.clone()
                } else {
                    format!("{safe_stem}.{disk_ext}")
                };
                let mut idx_n = 0usize;
                let picked = loop {
                    let p = inplace_target_dir.join(&cand);
                    if !path_is_inside(&p, lib) {
                        break None;
                    }
                    if !p.exists() {
                        break Some(p);
                    }
                    idx_n += 1;
                    if idx_n > 200 {
                        break None;
                    }
                    cand = if disk_ext.is_empty() {
                        format!("{safe_stem}-{idx_n}")
                    } else {
                        format!("{safe_stem}-{idx_n}.{disk_ext}")
                    };
                };
                let Some(p) = picked else {
                    skipped.push(json!({"path": raw_src, "reason": "无法生成安全的原位目标文件名"}));
                    continue;
                };
                let rp = rel_in_root(&p, lib).map_err(|e| WriteError::BadRequest(e.to_string()))?;
                (rp, p)
            } else {
                let rp = managed_media_rel_path(&iid, &name, &ext);
                let p = media_root.join(&rp);
                (rp, p)
            };
            if let Some(parent) = dst.parent() {
                if let Err(e) = fs::create_dir_all(parent) {
                    skipped.push(json!({"path": raw_src, "reason": e.to_string()}));
                    continue;
                }
            }
            if let Err(e) = copy_entry_fast(&src, &dst) {
                skipped.push(json!({"path": raw_src, "reason": e.to_string()}));
                continue;
            }
            copied_paths.push(dst.clone());
            let size = fs::metadata(&dst).map(|m| m.len()).unwrap_or(0);
            let ov = overrides.and_then(|m| m.get(raw_src)).and_then(|v| v.as_object());
            let v3_opt =
                probe_v3_and_collect_enrichment(&iid, &src, &dst, &ext, &mut v3_enrichments);
            let (mut up, v2_ext) = build_managed_asset_upsert_from_v3(
                &iid,
                &dst,
                &rel_path,
                &name,
                &ext,
                size,
                false,
                &clean_tags,
                &folders_vec,
                t,
                ov,
                v3_opt.as_ref(),
            );
            up.asset.root_id = primary_root_id.clone();
            if !is_inplace {
                let src_ctx = src
                    .parent()
                    .map(trove_store::managed_source_context_for_dir);
                up.asset.extra_json = trove_store::merge_source_context_into_extra_json(
                    up.asset.extra_json.as_deref(),
                    src_ctx.as_deref(),
                    Some(&name),
                );
            }
            upserts.push(up);
            if let Some(ext_row) = v2_ext {
                v2_exts.push(ext_row);
            }
            imported_ids.push(iid);
            if move_src && !path_is_inside(&src, lib) {
                pending_move_removals.push((src.clone(), dst.clone()));
                notes.push(format!(
                    "{} 已移入（原文件从原位置移走）",
                    src.file_name().unwrap_or_default().to_string_lossy()
                ));
            }
        }

        if upserts.is_empty() {
            return Ok(json!({
                "imported": 0,
                "ids": [],
                "skipped": skipped,
                "journal": Value::Null,
                "folder": folder_id,
                "notes": notes,
            }));
        }

        let label = format!("导入 {} 个素材", upserts.len());
        let history = if pending_move_removals.is_empty() {
            let rep = match store.upsert_assets_batch(&upserts, &label) {
                Ok(r) => r,
                Err(e) => {
                    for p in copied_paths {
                        let _ = fs::remove_file(p);
                    }
                    return Err(map_store_err(e));
                }
            };
            apply_post_import_v2_v3(store, &primary_root_id, &v2_exts, &v3_enrichments);
            rep.history
        } else {
            let (mut asset_undo, mut asset_redo, touched_assets) =
                match store.upsert_assets_batch_without_undo(&upserts) {
                    Ok(r) => r,
                    Err(e) => {
                        for p in copied_paths {
                            let _ = fs::remove_file(p);
                        }
                        return Err(map_store_err(e));
                    }
                };
            apply_post_import_v2_v3(store, &primary_root_id, &v2_exts, &v3_enrichments);
            asset_undo.reverse();
            for (src, dst) in pending_move_removals {
                match fs::remove_file(&src) {
                    Ok(()) => {
                        let src_s = src.to_string_lossy().into_owned();
                        let dst_s = dst.to_string_lossy().into_owned();
                        asset_undo.push(trove_store::UndoOp::FsMove {
                            from_path: dst_s.clone(),
                            to_path: src_s.clone(),
                        });
                        asset_redo.push(trove_store::UndoOp::FsMove {
                            from_path: src_s,
                            to_path: dst_s,
                        });
                    }
                    Err(e) => {
                        notes.push(format!(
                            "移除源文件失败（已保留副本）：{} ({e})",
                            src.display()
                        ));
                    }
                }
            }
            let rep = store
                .commit_custom_undo_entry(
                    "import.files",
                    &label,
                    &asset_undo,
                    &asset_redo,
                    touched_assets,
                    Vec::new(),
                )
                .map_err(map_store_err)?;
            rep.history
        };

        Ok(json!({
            "imported": imported_ids.len(),
            "ids": imported_ids,
            "skipped": skipped,
            "journal": Value::Null,
            "folder": folder_id,
            "notes": notes,
            "history": history,
        }))
    })
}

#[allow(clippy::too_many_arguments)]
pub fn import_tree_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    root: &Path,
    folder_id: Option<&str>,
    tags: Option<&[String]>,
    force: bool,
    move_src: bool,
) -> WResult<Value> {
    let lib_canon = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    if !root.is_dir() {
        return Err(WriteError::BadRequest(format!("不是目录：{}", root.display())));
    }
    if path_is_inside(root, &lib_canon) || path_is_inside(&lib_canon, root) {
        return Err(WriteError::BadRequest(format!(
            "不能导入当前库自身或其祖先/子目录：{}",
            root.display()
        )));
    }

    let clean_tags: Vec<String> = tags
        .unwrap_or(&[])
        .iter()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect();

    with_locked_writable_store(&lib_canon, loaded_lib, force, |store, lib| {
        if store.mode() == StoreMode::InPlace {
            return Err(WriteError::Refused(
                "原位模式不支持 import.tree 托管复制：请直接将文件夹放入挂载目录并触发对账（reconcile）".into(),
            ));
        }
        let mut buckets: BTreeMap<Vec<String>, Vec<String>> = BTreeMap::new();
        fn walk_src(
            base: &Path,
            lib: &Path,
            rel: Vec<String>,
            out: &mut BTreeMap<Vec<String>, Vec<String>>,
        ) {
            let mut dirs = Vec::new();
            let mut files = Vec::new();
            if let Ok(rd) = fs::read_dir(base) {
                for e in rd.flatten() {
                    let nm = e.file_name().to_string_lossy().into_owned();
                    if is_junk_name(&nm) {
                        continue;
                    }
                    let p = e.path();
                    if path_is_inside(&p, lib) {
                        continue;
                    }
                    let Ok(ft) = e.file_type() else { continue };
                    if ft.is_dir() {
                        dirs.push((nm, p));
                    } else if ft.is_file() || (ft.is_symlink() && p.is_file()) {
                        files.push(p.to_string_lossy().into_owned());
                    }
                }
            }
            dirs.sort_by(|a, b| a.0.cmp(&b.0));
            files.sort();
            out.insert(rel.clone(), files);
            for (nm, p) in dirs {
                let mut next = rel.clone();
                next.push(nm);
                walk_src(&p, lib, next, out);
            }
        }
        walk_src(root, lib, Vec::new(), &mut buckets);

        let mut rels: Vec<Vec<String>> = buckets.keys().cloned().collect();
        rels.sort_by(|a, b| a.len().cmp(&b.len()).then_with(|| a.cmp(b)));

        let root_name = root
            .file_name()
            .and_then(|s| s.to_str())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .unwrap_or("import")
            .to_string();
        let prefixed_rels: Vec<Vec<String>> = rels
            .iter()
            .map(|rel| {
                let mut v = Vec::with_capacity(rel.len() + 1);
                v.push(root_name.clone());
                v.extend(rel.iter().cloned());
                v
            })
            .collect();

        // Ensure folders WITHOUT writing an undo entry yet so folders + items share ONE undo step.
        let (made_prefixed, created_rows, created_summary) = store
            .ensure_folder_paths(folder_id, &prefixed_rels, false, "导入目录树")
            .map_err(map_store_err)?;

        let mut used = collect_existing_asset_ids(store, loaded_lib)?;

        let t = now_ms();
        let media_root = lib.join("media");
        let mut upserts: Vec<AssetUpsert> = Vec::new();
        let mut v2_exts: Vec<ProbedV2MediaExt> = Vec::new();
        let mut v3_enrichments: Vec<trove_store::compound_reconcile::V3ProbeEnrichment> = Vec::new();
        let mut imported_ids: Vec<String> = Vec::new();
        let mut skipped: Vec<Value> = Vec::new();
        let mut notes: Vec<String> = Vec::new();
        let mut pending_move_removals: Vec<PathBuf> = Vec::new();

        for (rel, pref) in rels.iter().zip(prefixed_rels.iter()) {
            let Some(files) = buckets.get(rel).filter(|f| !f.is_empty()) else {
                continue;
            };
            let folders_vec: Vec<String> = made_prefixed.get(pref).cloned().into_iter().collect();
            for raw_src in files {
                let src = PathBuf::from(raw_src);
                if !src.is_file() {
                    skipped.push(json!({"path": raw_src, "reason": "文件不存在或不是文件"}));
                    continue;
                }
                let iid = new_id(&used);
                used.insert(iid.clone());
                let ext = src
                    .extension()
                    .and_then(|s| s.to_str())
                    .map(str::to_lowercase)
                    .unwrap_or_default();
                let name = src
                    .file_stem()
                    .and_then(|s| s.to_str())
                    .filter(|s| !s.is_empty())
                    .unwrap_or(&iid)
                    .to_string();
                let rel_path = managed_media_rel_path(&iid, &name, &ext);
                let dst = media_root.join(&rel_path);
                if let Some(parent) = dst.parent() {
                    if let Err(e) = fs::create_dir_all(parent) {
                        skipped.push(json!({"path": raw_src, "reason": e.to_string()}));
                        continue;
                    }
                }
                if let Err(e) = copy_entry_fast(&src, &dst) {
                    skipped.push(json!({"path": raw_src, "reason": e.to_string()}));
                    continue;
                }
                let size = fs::metadata(&dst).map(|m| m.len()).unwrap_or(0);
                let v3_opt = probe_v3_and_collect_enrichment(
                    &iid,
                    &src,
                    &dst,
                    &ext,
                    &mut v3_enrichments,
                );
                let (mut up, v2_ext) = build_managed_asset_upsert_from_v3(
                    &iid,
                    &dst,
                    &rel_path,
                    &name,
                    &ext,
                    size,
                    false,
                    &clean_tags,
                    &folders_vec,
                    t,
                    None,
                    v3_opt.as_ref(),
                );
                let src_ctx = src
                    .parent()
                    .map(trove_store::managed_source_context_for_dir);
                up.asset.extra_json = trove_store::merge_source_context_into_extra_json(
                    up.asset.extra_json.as_deref(),
                    src_ctx.as_deref(),
                    Some(&name),
                );
                upserts.push(up);
                if let Some(ext_row) = v2_ext {
                    v2_exts.push(ext_row);
                }
                imported_ids.push(iid);
                if move_src && !path_is_inside(&src, lib) {
                    pending_move_removals.push(src);
                }
            }
        }

        let (asset_undo, asset_redo, touched_assets) = if !upserts.is_empty() {
            let res = store
                .upsert_assets_batch_without_undo(&upserts)
                .map_err(map_store_err)?;
            apply_post_import_v2_v3(store, "managed", &v2_exts, &v3_enrichments);
            res
        } else {
            (Vec::new(), Vec::new(), Vec::new())
        };

        let mut history_val = Value::Null;
        if !touched_assets.is_empty() || !created_rows.is_empty() {
            let mut undo_ops = asset_undo;
            undo_ops.reverse();
            for fr in created_rows.iter().rev() {
                undo_ops.push(trove_store::UndoOp::DeleteFolder {
                    folder_id: fr.id.clone(),
                });
            }
            let mut redo_ops: Vec<trove_store::UndoOp> = created_rows
                .iter()
                .map(|fr| trove_store::UndoOp::UpsertFolder { folder: fr.clone() })
                .collect();
            redo_ops.extend(asset_redo);
            let touched_folders: Vec<String> = created_rows.iter().map(|f| f.id.clone()).collect();
            let rep = store
                .commit_custom_undo_entry(
                    "import.tree",
                    &format!("导入目录树《{root_name}》({})", imported_ids.len()),
                    &undo_ops,
                    &redo_ops,
                    touched_assets,
                    touched_folders,
                )
                .map_err(map_store_err)?;
            history_val = json!(rep.history);
        }

        for src in pending_move_removals {
            if let Err(e) = fs::remove_file(&src) {
                notes.push(format!(
                    "移除源文件失败（已保留副本）：{} ({e})",
                    src.display()
                ));
            }
        }

        Ok(json!({
            "imported": imported_ids.len(),
            "ids": imported_ids,
            "skipped": skipped,
            "folders": created_summary,
            "dirs": rels.len(),
            "tree": true,
            "folder": folder_id,
            "journal": Value::Null,
            "notes": notes,
            "history": history_val,
        }))
    })
}

pub fn merge_plan_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    keep: &str,
    ids: &[String],
) -> WResult<Value> {
    merge_plan_managed_ex(lib, loaded_lib, keep, ids, true, true)
}

pub fn merge_plan_managed_ex(
    lib: &Path,
    loaded_lib: Option<&Library>,
    keep: &str,
    ids: &[String],
    merge_tags: bool,
    merge_folders: bool,
) -> WResult<Value> {
    with_managed_store(lib, loaded_lib, |store| {
        let mut want: Vec<String> = vec![keep.to_string()];
        for id in ids {
            if id != keep && !want.contains(id) {
                want.push(id.clone());
            }
        }
        let (present, _) = store
            .load_asset_deltas_by_ids(&want)
            .map_err(map_store_err)?;
        let by_id: HashMap<String, trove_store::AssetDeltaProjection> =
            present.into_iter().map(|d| (d.asset.id.clone(), d)).collect();
        let Some(keep_d) = by_id.get(keep) else {
            return Err(WriteError::BadRequest(format!("保留条目不存在：{keep}")));
        };

        let mut extra_ids = Vec::new();
        let mut notes = Vec::new();
        let mut merged_tags = keep_d.tags.clone();
        let mut merged_folders = keep_d.folder_ids.clone();
        let mut best_star = keep_d.asset.star;
        let mut best_ann = keep_d.asset.annotation.clone();
        let mut best_url = keep_d.asset.url.clone();
        let mut extras_summary = Vec::new();
        let mut specs = Vec::new();

        let fs_folder_ids: HashSet<String> = if store.mode() == StoreMode::InPlace {
            store
                .load_meta_snapshot()
                .map_err(map_store_err)?
                .folders
                .into_iter()
                .filter(|f| f.source == "fs")
                .map(|f| f.id)
                .collect()
        } else {
            HashSet::new()
        };

        let mut seen = HashSet::new();
        seen.insert(keep.to_string());
        for eid in ids {
            if !seen.insert(eid.clone()) {
                continue;
            }
            let Some(ed) = by_id.get(eid) else {
                notes.push(format!("条目不存在，跳过：{eid}"));
                continue;
            };
            extra_ids.push(eid.clone());
            let mut add_tags = Vec::new();
            if merge_tags {
                for t in &ed.tags {
                    let tl = t.trim().to_lowercase();
                    if !tl.is_empty() && !merged_tags.iter().any(|x| x.trim().to_lowercase() == tl) {
                        merged_tags.push(t.clone());
                        add_tags.push(t.clone());
                    }
                }
            }
            let mut add_folders = Vec::new();
            if merge_folders {
                for f in &ed.folder_ids {
                    if !fs_folder_ids.contains(f) && !merged_folders.contains(f) {
                        merged_folders.push(f.clone());
                        add_folders.push(f.clone());
                    }
                }
            }
            if ed.asset.star > best_star {
                best_star = ed.asset.star;
            }
            if best_ann.is_empty() && !ed.asset.annotation.is_empty() {
                best_ann = ed.asset.annotation.clone();
            }
            if best_url.is_empty() && !ed.asset.url.is_empty() {
                best_url = ed.asset.url.clone();
            }
            extras_summary.push(json!({
                "id": eid,
                "name": ed.asset.name,
                "addTags": add_tags,
                "addFolders": add_folders,
                "star": ed.asset.star,
                "alreadyDeleted": ed.asset.is_deleted,
            }));
            if !ed.asset.is_deleted {
                specs.push(json!([eid, {"isDeleted": true}]));
            }
        }
        if extra_ids.is_empty() {
            return Err(WriteError::BadRequest(
                "至少需要一条与保留项不同的有效重复条目".into(),
            ));
        }

        let mut keep_spec = Map::new();
        if merge_tags && merged_tags != keep_d.tags {
            keep_spec.insert("tags".into(), json!(merged_tags));
        }
        if merge_folders {
            let add_f: Vec<String> = merged_folders
                .iter()
                .filter(|f| !keep_d.folder_ids.contains(f))
                .cloned()
                .collect();
            if !add_f.is_empty() {
                keep_spec.insert("addFolders".into(), json!(add_f));
            }
        }
        if best_star > keep_d.asset.star {
            keep_spec.insert("star".into(), json!(best_star));
        }
        if !best_ann.is_empty() && keep_d.asset.annotation.is_empty() {
            keep_spec.insert("annotation".into(), json!(best_ann));
        }
        if !best_url.is_empty() && keep_d.asset.url.is_empty() {
            keep_spec.insert("url".into(), json!(best_url));
        }
        if !keep_spec.is_empty() {
            specs.insert(0, json!([keep, keep_spec]));
        }

        Ok(json!({
            "keep": keep,
            "keepName": keep_d.asset.name,
            "ids": extra_ids,
            "extras": extras_summary,
            "tags": merged_tags,
            "folders": merged_folders,
            "specs": specs,
            "notes": notes,
        }))
    })
}

pub fn merge_duplicates_managed(
    lib: &Path,
    loaded_lib: Option<&Library>,
    keep: &str,
    ids: &[String],
    force: bool,
) -> WResult<Value> {
    merge_duplicates_managed_ex(lib, loaded_lib, keep, ids, true, true, force)
}

#[allow(clippy::too_many_arguments)]
pub fn merge_duplicates_managed_ex(
    lib: &Path,
    loaded_lib: Option<&Library>,
    keep: &str,
    ids: &[String],
    merge_tags: bool,
    merge_folders: bool,
    force: bool,
) -> WResult<Value> {
    let lib = fs::canonicalize(lib).unwrap_or_else(|_| lib.to_path_buf());
    ensure_writable_for_lib(&lib, loaded_lib, force)?;
    let _write_lock = acquire_write_lock_for_lib(&lib, loaded_lib)?;
    let plan = merge_plan_managed_ex(&lib, loaded_lib, keep, ids, merge_tags, merge_folders)?;
    let extras = plan["extras"].as_array().cloned().unwrap_or_default();
    let result = json!({
        "keep": plan["keep"],
        "keepName": plan["keepName"],
        "merged": extras.iter().filter_map(|r| r.get("id").cloned()).collect::<Vec<_>>(),
        "tags": plan["tags"],
        "folders": plan["folders"],
        "trashed": extras
            .iter()
            .filter(|r| !r["alreadyDeleted"].as_bool().unwrap_or(false))
            .filter_map(|r| r.get("id").cloned())
            .collect::<Vec<_>>(),
    });
    let mut notes: Vec<String> = plan["notes"]
        .as_array()
        .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect())
        .unwrap_or_default();

    let mut patches: Vec<AssetPatch> = Vec::new();
    let now = now_ms();
    if let Some(specs) = plan.get("specs").and_then(|v| v.as_array()) {
        for pair in specs {
            let Some(arr) = pair.as_array() else { continue };
            let Some(iid) = arr.first().and_then(|v| v.as_str()) else { continue };
            let Some(spec) = arr.get(1).and_then(|v| v.as_object()) else { continue };
            let mut p = AssetPatch {
                asset_id: iid.to_string(),
                ..Default::default()
            };
            if let Some(t) = spec.get("tags") {
                p.tags = Some(as_str_list(Some(t)));
            }
            if let Some(af) = spec.get("addFolders") {
                let mut f = plan["folders"]
                    .as_array()
                    .map(|a| a.iter().filter_map(|v| v.as_str().map(str::to_string)).collect::<Vec<_>>())
                    .unwrap_or_default();
                for x in as_str_list(Some(af)) {
                    if !f.contains(&x) {
                        f.push(x);
                    }
                }
                p.folder_ids = Some(f);
            }
            if let Some(s) = spec.get("star").and_then(|v| v.as_i64()) {
                p.star = Some(s);
            }
            if let Some(a) = spec.get("annotation").and_then(|v| v.as_str()) {
                p.annotation = Some(a.to_string());
            }
            if let Some(u) = spec.get("url").and_then(|v| v.as_str()) {
                p.url = Some(u.to_string());
            }
            if let Some(d) = spec.get("isDeleted") {
                let del = want_bool(d);
                p.is_deleted = Some(del);
                p.deleted_at_ms = Some(if del { Some(now) } else { None });
            }
            patches.push(p);
        }
    }

    if patches.is_empty() {
        notes.push("没有需要写盘的改动".into());
        return Ok(json!({
            "updated": 0,
            "journal": Value::Null,
            "touched": [],
            "skipped": 0,
            "ids": [],
            "notes": notes,
            "result": result,
        }));
    }

    with_managed_store(&lib, loaded_lib, |store| {
        let rep = store
            .update_assets_batch(&patches, "合并重复项")
            .map_err(map_store_err)?;
        Ok(json!({
            "updated": rep.touched_asset_ids.len(),
            "journal": Value::Null,
            "touched": [],
            "skipped": 0,
            "ids": rep.touched_asset_ids,
            "notes": notes,
            "result": result,
            "history": rep.history,
        }))
    })
}

#[cfg(test)]
mod icloud_conflict_store_ops_tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn inplace_conflict_inspect_and_resolve_never_scan_or_mutate_user_root() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let base = std::env::temp_dir().join(format!(
            "trove_inplace_conflict_ops_{}_{nanos}",
            std::process::id()
        ));
        let root = base.join("MountedPhotos");
        let state = base.join("state");
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("a.jpg"), b"\xFF\xD8\xFF\xD9").unwrap();

        let opts = trove_store::InPlaceOpenOptions::default();
        let mut st = trove_store::Store::open_inplace_in_state_dir(&root, &state, &opts).unwrap();
        st.reconcile_paths(&[], true).unwrap();
        let db_parent = st.db_path().parent().unwrap().to_path_buf();
        drop(st);

        // 1. User files with conflict-like names inside `root` MUST NOT lock In-Place read-only!
        let user_sync_file = root.join("a.sync-conflict-20261201.jpg");
        let user_conflicted_copy = root.join("design (Mac's conflicted copy).psd");
        fs::write(&user_sync_file, b"user-bytes-1").unwrap();
        fs::write(&user_conflicted_copy, b"user-bytes-2").unwrap();

        let lib_clean = Library::open_inplace(&root, &state, &opts).unwrap();
        assert!(!lib_clean.has_sync_conflict, "In-Place must ignore conflict-like files in user root");
        assert!(lib_clean.is_writable_state());
        let inspected_clean = conflict_inspect_managed_ex(&root, Some(&lib_clean), &[]).unwrap();
        assert_eq!(inspected_clean["hasConflict"], json!(false));
        drop(lib_clean);

        // 2. An actual conflict DB inside `STATE_DIR/inplace/<id>/` IS detected and resolved
        //    without EVER touching or moving user files inside `root`!
        fs::copy(db_parent.join("catalog.sqlite"), db_parent.join("catalog 2.sqlite")).unwrap();

        let lib = Library::open_inplace(&root, &state, &opts).unwrap();
        assert!(lib.has_sync_conflict);

        let inspected = conflict_inspect_managed_ex(&root, Some(&lib), &[]).unwrap();
        assert_eq!(inspected["hasConflict"], json!(true));
        let files: Vec<String> = inspected["conflictFiles"]
            .as_array()
            .unwrap()
            .iter()
            .filter_map(|v| v.as_str().map(str::to_string))
            .collect();
        assert_eq!(files, vec!["catalog 2.sqlite"]);

        // Resolving via live Library handle suspends Store, resolves ONLY catalog dir, and resumes cleanly!
        let resolved =
            conflict_resolve_managed_ex(&root, Some(&lib), "keep_primary", None, &[]).unwrap();
        assert!(resolved["remainingConflicts"].as_array().unwrap().is_empty());
        assert!(!db_parent.join("catalog 2.sqlite").exists());
        // Iron Law: user files in In-Place `root` MUST remain 100% untouched on disk!
        assert_eq!(fs::read(&user_sync_file).unwrap(), b"user-bytes-1");
        assert_eq!(fs::read(&user_conflicted_copy).unwrap(), b"user-bytes-2");
        // Live store resumed cleanly & is writable again!
        if let Some(ref mtx) = lib.store {
            let guard = mtx.lock().unwrap();
            assert!(!guard.is_suspended());
            assert!(guard.is_writable());
        }

        let _ = fs::remove_dir_all(&base);
    }
}
