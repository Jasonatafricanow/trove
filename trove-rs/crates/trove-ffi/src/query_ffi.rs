//! Query execution and faceted aggregation C-ABI exports.

use serde_json::{json, Value};
use std::collections::{HashMap, HashSet};
use std::os::raw::c_char;
use std::sync::OnceLock;
use trove_core::{query_v2_ranked, Library, QueryParams};
use trove_types::{
    color_bucket_idx, color_bucket_label, format_idx_lower, shape_idx, ASSET_DOMAIN_COUNT,
    ASSET_REPRESENTATION_COUNT, COLOR_BUCKETS, FORMAT_ORDER, FORMAT_ORDER_LEN, SHAPE_VALUES,
};

use crate::{cstr_opt, ffi_guard, into_c_string, TroveLib, TroveQuery};

#[no_mangle]
pub extern "C" fn trove_query_run_v2(
    lib: *const TroveLib,
    q_utf8: *const c_char,
    folder_utf8: *const c_char,
    tag_utf8: *const c_char,
    ext_utf8: *const c_char,
    sort_utf8: *const c_char,
    id_whitelist_json_utf8: *const c_char,
    conditions_json_utf8: *const c_char,
    include_deleted: bool,
    deleted_only: bool,
    unfiled: bool,
    untagged: bool,
    missing: bool,
    rand_seed: u64,
) -> *mut TroveQuery {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let conds: Option<Value> = cstr_opt(conditions_json_utf8)
            .and_then(|s| serde_json::from_str::<Value>(s).ok());
        let whitelist_vec: Option<Vec<String>> = cstr_opt(id_whitelist_json_utf8)
            .and_then(|s| serde_json::from_str::<Vec<String>>(s).ok());
        let whitelist: Option<HashSet<String>> = whitelist_vec
            .as_ref()
            .map(|v| v.iter().cloned().collect());
        let sort_str = cstr_opt(sort_utf8).unwrap_or("btime_desc");
        let count_only = sort_str == "__count_only__";
        let effective_sort = if count_only { "btime_desc" } else { sort_str };
        let rank_map: Option<HashMap<String, usize>> = if !count_only && effective_sort.starts_with("relevance") {
            whitelist_vec.as_ref().map(|v| {
                let mut m = HashMap::with_capacity(v.len());
                for (i, id) in v.iter().enumerate() {
                    m.entry(id.clone()).or_insert(i);
                }
                m
            })
        } else {
            None
        };

        let mut folder = cstr_opt(folder_utf8);
        let mut tag = cstr_opt(tag_utf8);
        let mut is_unfiled = unfiled;
        let mut is_untagged = untagged;
        let mut is_missing = missing;

        if folder == Some("__unfiled__") {
            folder = None;
            is_unfiled = true;
        } else if folder == Some("__missing__") {
            folder = None;
            is_missing = true;
        }
        if tag == Some("__untagged__") {
            tag = None;
            is_untagged = true;
        }

        let l = handle.read_lib();
        let qp = QueryParams {
            folder,
            tag,
            ext: cstr_opt(ext_utf8),
            q: cstr_opt(q_utf8),
            sort: effective_sort,
            offset: 0,
            limit: None,
            include_deleted,
            deleted_only,
            untagged: is_untagged,
            unfiled: is_unfiled,
            missing: is_missing,
            conditions: conds.as_ref(),
            need_bytes: !count_only,
            count_only,
            ..Default::default()
        };
        let (rows, total, total_bytes) =
            query_v2_ranked(&l, &qp, whitelist.as_ref(), rank_map.as_ref(), rand_seed);
        let mut max_idx = 0usize;
        let mut indices = Vec::with_capacity(rows.len());
        for r in rows {
            let p = r.order_pos;
            if p > max_idx {
                max_idx = p;
            }
            indices.push(p);
        }
        Box::into_raw(Box::new(TroveQuery {
            indices,
            max_idx,
            total,
            total_bytes,
            pos_map: OnceLock::new(),
        }))
    })
}

#[no_mangle]
pub extern "C" fn trove_query_free(q: *mut TroveQuery) {
    ffi_guard((), || {
        if !q.is_null() {
            unsafe {
                drop(Box::from_raw(q));
            }
        }
    });
}

#[no_mangle]
pub extern "C" fn trove_query_total(q: *const TroveQuery) -> usize {
    ffi_guard(0, || {
        if q.is_null() {
            0
        } else {
            unsafe { (*q).total }
        }
    })
}

#[no_mangle]
pub extern "C" fn trove_query_total_bytes(q: *const TroveQuery) -> u64 {
    ffi_guard(0, || {
        if q.is_null() {
            0
        } else {
            unsafe { (*q).total_bytes }
        }
    })
}

#[no_mangle]
pub extern "C" fn trove_query_item_idx(q: *const TroveQuery, pos: usize) -> u32 {
    ffi_guard(u32::MAX, || {
        if q.is_null() {
            return u32::MAX;
        }
        let qry = unsafe { &*q };
        qry.indices.get(pos).map(|&idx| idx as u32).unwrap_or(u32::MAX)
    })
}

#[no_mangle]
pub extern "C" fn trove_query_pos_for_item(q: *const TroveQuery, item_idx: u32) -> u32 {
    ffi_guard(u32::MAX, || {
        if q.is_null() {
            return u32::MAX;
        }
        let qry = unsafe { &*q };
        let map = qry.pos_map.get_or_init(|| {
            let mut m = HashMap::with_capacity(qry.indices.len());
            for (pos, &idx) in qry.indices.iter().enumerate() {
                m.insert(idx as u32, pos as u32);
            }
            m
        });
        map.get(&item_idx).copied().unwrap_or(u32::MAX)
    })
}

#[no_mangle]
pub extern "C" fn trove_query_facets_json(lib: *const TroveLib, q: *const TroveQuery) -> *mut c_char {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() || q.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let qry = unsafe { &*q };
        let l = handle.read_lib();

        let mut star_counts = [0usize; 6];
        let mut fmt_counts = [0usize; FORMAT_ORDER_LEN];
        let mut domain_counts_arr = [0usize; ASSET_DOMAIN_COUNT];
        let mut repr_counts_arr = [0usize; ASSET_REPRESENTATION_COUNT];
        let mut shape_counts_arr = [0usize; 6];
        let mut color_counts_arr = [0usize; 12];
        let mut tag_totals: HashMap<&str, usize> = HashMap::new();
        let mut people_totals: HashMap<&str, usize> = HashMap::new();
        let mut res_uhd = 0usize;
        let mut res_hd = 0usize;
        let mut res_small = 0usize;

        for &idx in &qry.indices {
            let Some(rec) = l.records.get(idx) else {
                continue;
            };
            let st = rec.star.unwrap_or(0).clamp(0, 5) as usize;
            star_counts[st] += 1;

            fmt_counts[format_idx_lower(&rec.ext_lower)] += 1;
            let (dom, repr, _, _, _) = rec.effective_taxonomy();
            domain_counts_arr[(dom as usize).min(ASSET_DOMAIN_COUNT - 1)] += 1;
            repr_counts_arr[(repr as usize).min(ASSET_REPRESENTATION_COUNT - 1)] += 1;

            if let (Some(w), Some(h)) = (rec.width, rec.height) {
                if w > 0.0 && h > 0.0 {
                    shape_counts_arr[shape_idx(w, h)] += 1;
                    if w >= 3840.0 || h >= 2160.0 {
                        res_uhd += 1;
                    }
                    if w >= 1920.0 || h >= 1080.0 {
                        res_hd += 1;
                    }
                    if w < 1280.0 && h < 1280.0 {
                        res_small += 1;
                    }
                }
            }

            let ci = color_bucket_idx(
                rec.first_palette_color.or_else(|| rec.palettes.first().map(|p| p.0)),
            );
            // Index 11 is `"none"` (no palette color) — excluded from chromatic/neutral color facets.
            if ci < 11 {
                color_counts_arr[ci] += 1;
            }

            for t in &rec.tags {
                *tag_totals.entry(t.as_str()).or_insert(0) += 1;
            }
            for p in &rec.people {
                let trimmed = p.trim();
                if !trimmed.is_empty() {
                    *people_totals.entry(trimmed).or_insert(0) += 1;
                }
            }
        }

        let format_counts: Vec<Value> = FORMAT_ORDER
            .iter()
            .enumerate()
            .filter_map(|(i, &(key, label))| {
                let count = fmt_counts[i];
                if count > 0 {
                    Some(json!({"key": key, "label": label, "count": count}))
                } else {
                    None
                }
            })
            .collect();

        let shape_counts: Vec<Value> = SHAPE_VALUES
            .iter()
            .enumerate()
            .filter_map(|(i, &key)| {
                let count = shape_counts_arr[i];
                if count > 0 {
                    Some(json!({"key": key, "count": count}))
                } else {
                    None
                }
            })
            .collect();

        let color_counts: Vec<Value> = COLOR_BUCKETS[..11]
            .iter()
            .enumerate()
            .filter_map(|(i, &key)| {
                let count = color_counts_arr[i];
                if count > 0 {
                    Some(json!({"key": key, "label": color_bucket_label(key), "count": count}))
                } else {
                    None
                }
            })
            .collect();

        let mut top_tags_vec: Vec<(&str, usize)> = tag_totals.into_iter().collect();
        top_tags_vec.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(b.0)));
        let top_tags: Vec<Value> = top_tags_vec
            .into_iter()
            .take(36)
            .map(|(name, count)| json!({"name": name, "count": count}))
            .collect();

        let mut people_vec: Vec<(&str, usize)> = people_totals.into_iter().collect();
        people_vec.sort_by(|a, b| b.1.cmp(&a.1).then_with(|| a.0.cmp(b.0)));
        let people_counts: Vec<Value> = people_vec
            .into_iter()
            .take(64)
            .map(|(name, count)| json!({"name": name, "count": count}))
            .collect();

        let (domain_counts, representation_counts) =
            Library::domain_rep_counts_json(&domain_counts_arr, &repr_counts_arr);

        let payload = json!({
            "total": qry.total,
            "totalBytes": qry.total_bytes,
            "starCounts": star_counts,
            "formatCounts": format_counts,
            "domainCounts": domain_counts,
            "representationCounts": representation_counts,
            "shapeCounts": shape_counts,
            "colorCounts": color_counts,
            "peopleCounts": people_counts,
            "topTags": top_tags,
            "resolutionCounts": {
                "uhd": res_uhd,
                "hd": res_hd,
                "small": res_small,
            }
        });
        into_c_string(payload.to_string())
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::CString;

    #[test]
    fn query_run_v2_count_only_fast_path_zero_indices() {
        let nanos = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_ffi_count_only_{}_{nanos}.trovelib",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let mut store = trove_store::Store::create_managed(&dir, "CountOnly").unwrap();
        let upserts: Vec<trove_store::AssetUpsert> = (0..5)
            .map(|i| trove_store::AssetUpsert {
                asset: trove_store::AssetRow {
                    id: format!("C{i}"),
                    root_id: "managed".into(),
                    rel_path: trove_store::managed_media_rel_path(&format!("C{i}"), &format!("item_{i}"), "png"),
                    fs_dev: None,
                    fs_ino: None,
                    content_prefix_sha1: None,
                    content_sha256: None,
                    name: format!("item_{i}"),
                    ext: "png".into(),
                    mime: None,
                    width: Some(800.0),
                    height: Some(600.0),
                    size_bytes: 2048,
                    duration_sec: None,
                    btime_ms: 1000 + i as i64,
                    mtime_ms: 1000 + i as i64,
                    file_mtime_ns: 0,
                    star: if i < 3 { 5 } else { 2 },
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
                tags: if i < 3 { vec!["hero".into()] } else { vec!["other".into()] },
                shadow_tags: vec![],
                exif: None,
                ai_meta: None,
                ocr: None,
                person_ids: vec![],
            })
            .collect();
        store.upsert_assets_batch(&upserts, "seed").unwrap();
        drop(store);

        let c_path = CString::new(dir.to_string_lossy().as_ref()).unwrap();
        let lib = crate::trove_lib_open(c_path.as_ptr(), std::ptr::null());
        assert!(!lib.is_null());

        let c_tag = CString::new("hero").unwrap();
        let c_sort = CString::new("__count_only__").unwrap();
        let q = trove_query_run_v2(
            lib,
            std::ptr::null(),
            std::ptr::null(),
            c_tag.as_ptr(),
            std::ptr::null(),
            c_sort.as_ptr(),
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
        assert_eq!(trove_query_total(q), 3);
        assert_eq!(trove_query_total_bytes(q), 0);
        // Zero indices allocated on __count_only__ fast path
        assert_eq!(trove_query_item_idx(q, 0), u32::MAX);

        trove_query_free(q);
        crate::trove_lib_free(lib);
        let _ = std::fs::remove_dir_all(&dir);
    }
}
