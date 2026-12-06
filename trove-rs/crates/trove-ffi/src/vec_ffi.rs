//! Pure-Rust mmap Vector Engine C-ABI exports (4 functions: open, free, upsert_batch, search_scoped_rrf).

use serde::Deserialize;
use serde_json::{json, Map, Value};
use std::collections::HashSet;
use std::os::raw::c_char;
use std::path::Path;
use std::sync::RwLock;
use trove_core::vec_index::{VecIndex, VecRecipeTerm, VecSearchOptions, MAX_GET_VECTORS_BATCH};

const MAX_CLUSTER_UIDS: usize = 4096;

use crate::{cstr_opt, ffi_guard, ffi_guard_else, into_c_string, json_err_str, set_last_error};

pub struct TroveVecIndex {
    inner: RwLock<VecIndex>,
}

/// Open or create an append-only mmap `VecIndex` directory for vectors of dimension `dim`.
#[no_mangle]
pub extern "C" fn trove_vec_open(index_dir_utf8: *const c_char, dim: u32) -> *mut TroveVecIndex {
    ffi_guard(std::ptr::null_mut(), || {
        let Some(dir_s) = cstr_opt(index_dir_utf8) else {
            set_last_error("invalid_arg", "trove_vec_open: missing index_dir", None);
            return std::ptr::null_mut();
        };
        if dim == 0 || dim > 4096 {
            set_last_error(
                "invalid_arg",
                &format!("trove_vec_open: invalid dim {dim} (expected 1..=4096)"),
                None,
            );
            return std::ptr::null_mut();
        }
        match VecIndex::open(Path::new(dir_s), dim as usize) {
            Ok(idx) => Box::into_raw(Box::new(TroveVecIndex {
                inner: RwLock::new(idx),
            })),
            Err(e) => {
                set_last_error("vec_open_failed", &e, Some(dir_s));
                std::ptr::null_mut()
            }
        }
    })
}

/// Free a `TroveVecIndex` handle and unmap its backing buffers.
#[no_mangle]
pub extern "C" fn trove_vec_free(idx: *mut TroveVecIndex) {
    ffi_guard((), || {
        if !idx.is_null() {
            unsafe {
                drop(Box::from_raw(idx));
            }
        }
    });
}

/// Upsert a batch of `count` f32 vectors (`dim` floats each) keyed by `item_uids[0..count]`.
/// Special control modes:
/// - `vectors_f32 == NULL && item_uids != NULL && count > 0`: tombstone/delete `item_uids[0..count]`.
/// - `item_uids == NULL && vectors_f32 == NULL && count == 0`: compact tombstones & flush WAL to base mmap.
#[no_mangle]
pub extern "C" fn trove_vec_upsert_batch(
    idx: *mut TroveVecIndex,
    item_uids: *const u64,
    vectors_f32: *const f32,
    count: usize,
    dim: u32,
) -> i32 {
    ffi_guard(-1, || {
        if idx.is_null() {
            set_last_error("invalid_arg", "trove_vec_upsert_batch: null handle", None);
            return -1;
        }
        let handle = unsafe { &*idx };
        let mut guard = handle.inner.write().unwrap_or_else(|e| e.into_inner());

        // Control mode 1: explicit compaction
        if item_uids.is_null() && vectors_f32.is_null() && count == 0 {
            return match guard.compact() {
                Ok(()) => guard.stats().alive_count.min(i32::MAX as usize) as i32,
                Err(e) => {
                    set_last_error("vec_compact_failed", &e, None);
                    -1
                }
            };
        }

        if item_uids.is_null() {
            set_last_error("invalid_arg", "trove_vec_upsert_batch: null item_uids", None);
            return -1;
        }
        if count == 0 {
            return 0;
        }
        let uids = unsafe { std::slice::from_raw_parts(item_uids, count) };

        // Control mode 2: batch tombstone deletion
        if vectors_f32.is_null() {
            return guard.remove_batch(uids).min(i32::MAX as usize) as i32;
        }

        let d = dim as usize;
        if d == 0 || d != guard.dim() {
            set_last_error(
                "dim_mismatch",
                &format!(
                    "trove_vec_upsert_batch: dim mismatch (got {d}, index dim {})",
                    guard.dim()
                ),
                None,
            );
            return -1;
        }
        let Some(total_floats) = count.checked_mul(d) else {
            set_last_error("overflow", "trove_vec_upsert_batch: count * dim overflow", None);
            return -1;
        };
        let flat = unsafe { std::slice::from_raw_parts(vectors_f32, total_floats) };
        match guard.upsert_batch(uids, flat) {
            Ok(n) => n.min(i32::MAX as usize) as i32,
            Err(e) => {
                set_last_error("vec_upsert_failed", &e, None);
                -1
            }
        }
    })
}

fn default_recipe_weight() -> f32 {
    1.0
}

#[derive(Debug, Deserialize)]
struct RecipeTermReq {
    #[serde(rename = "itemUid", alias = "item_uid", alias = "uid")]
    item_uid: u64,
    #[serde(default = "default_recipe_weight")]
    weight: f32,
}

#[derive(Debug, Default, Deserialize)]
struct VecSearchReq {
    #[serde(default)]
    mode: Option<String>,
    #[serde(default, rename = "itemUid", alias = "item_uid", alias = "uid")]
    item_uid: Option<u64>,
    #[serde(default, rename = "itemUids", alias = "item_uids", alias = "uids")]
    item_uids: Option<Vec<u64>>,
    #[serde(default)]
    terms: Option<Vec<RecipeTermReq>>,
    #[serde(default, rename = "textWeight", alias = "text_weight")]
    text_weight: Option<f32>,
    #[serde(default, rename = "excludeTermUids", alias = "exclude_term_uids")]
    exclude_term_uids: Option<bool>,
    #[serde(default, alias = "minCosine", alias = "min_cosine")]
    threshold: Option<f32>,
    #[serde(default, rename = "maxGroups", alias = "max_groups")]
    max_groups: Option<usize>,
    #[serde(default, rename = "maxClusters", alias = "max_clusters")]
    max_clusters: Option<usize>,
    #[serde(default, rename = "topK", alias = "top_k", alias = "limit")]
    top_k: Option<usize>,
    #[serde(default, rename = "coarseK", alias = "coarseCandidates", alias = "coarse_candidates")]
    coarse_k: Option<usize>,
    #[serde(default, rename = "minScore", alias = "min_score")]
    min_score: Option<f32>,
    #[serde(default, rename = "allowedUids", alias = "scopeUids", alias = "allowed_uids")]
    allowed_uids: Option<Vec<u64>>,
    /// Ordered lexical UIDs (rank 0 = best) for Hybrid RRF fusion.
    #[serde(default, rename = "lexicalUids", alias = "ftsRankedUids", alias = "lexical_uids")]
    lexical_uids: Option<Vec<u64>>,
    #[serde(default, rename = "rrfK", alias = "rrf_k")]
    rrf_k: Option<f32>,
    #[serde(default, rename = "vecWeight", alias = "vec_weight")]
    vec_weight: Option<f32>,
    #[serde(default, rename = "lexWeight", alias = "ftsWeight", alias = "lex_weight")]
    lex_weight: Option<f32>,
}

/// Scoped two-stage vector search (1-bit Hamming coarse + mmapped INT8 cosine fine) with optional
/// Hybrid RRF fusion. Also dispatches zero-slot control/query modes via `req_json.mode`:
/// - `mode == "get_vector"` (`itemUid`): dequantize and return stored vector for an alive UID.
/// - `mode == "get_vectors_batch"` (`itemUids`, `<= 2048`): batch dequantized lookup.
/// - `mode == "recipe_search"` (`terms`, optional `query_vec_f32` + `textWeight`): weighted visual recipe / centroid search.
/// - `mode == "cluster_uids"` (`itemUids`, `threshold`, `maxClusters`): deterministic greedy semantic clustering.
/// - `mode == "near_duplicates"` (`threshold`, `maxGroups`, optional `allowedUids`): cluster near-duplicates.
/// - `mode == "stats"` or `query_vec_f32 == NULL` (default): return index statistics.
#[no_mangle]
pub extern "C" fn trove_vec_search_scoped_rrf(
    idx: *const TroveVecIndex,
    query_vec_f32: *const f32,
    dim: u32,
    req_json_utf8: *const c_char,
) -> *mut c_char {
    ffi_guard_else(
        || json_err_str("internal panic in trove_vec_search_scoped_rrf"),
        || {
            if idx.is_null() {
                return json_err_str("null vec index handle");
            }
            let req: VecSearchReq = match cstr_opt(req_json_utf8) {
                Some(s) => match serde_json::from_str::<VecSearchReq>(s) {
                    Ok(r) => r,
                    Err(e) => return json_err_str(&format!("invalid vec search json: {e}")),
                },
                None => VecSearchReq::default(),
            };
            let handle = unsafe { &*idx };
            let guard = handle.inner.read().unwrap_or_else(|e| e.into_inner());

            let mode_lower = req.mode.as_deref().map(|m| m.trim().to_ascii_lowercase());

            // Mode 1: single-item dequantized vector lookup (`query_vec_f32` may be NULL)
            if matches!(mode_lower.as_deref(), Some("get_vector") | Some("getvector")) {
                let Some(uid) = req.item_uid else {
                    return json_err_str("get_vector mode requires itemUid");
                };
                return match guard.get_vector(uid) {
                    Some(vec) => into_c_string(
                        json!({
                            "status": "success",
                            "data": {
                                "found": true,
                                "itemUid": uid,
                                "dim": vec.len(),
                                "vector": vec,
                            }
                        })
                        .to_string(),
                    ),
                    None => into_c_string(
                        json!({
                            "status": "success",
                            "data": {
                                "found": false,
                                "itemUid": uid,
                            }
                        })
                        .to_string(),
                    ),
                };
            }

            // Mode 2: visual near-duplicate clustering over mmap/WAL INT8 vectors (`query_vec_f32` may be NULL)
            if matches!(
                mode_lower.as_deref(),
                Some("near_duplicates") | Some("nearduplicates")
            ) {
                let threshold = req.threshold.unwrap_or(0.93).clamp(0.0, 1.0);
                let max_groups = req.max_groups.unwrap_or(200).clamp(1, 5000);
                let allowed_set: Option<HashSet<u64>> =
                    req.allowed_uids.map(|v| v.into_iter().collect());
                let raw_groups =
                    guard.find_near_duplicates(threshold, max_groups, allowed_set.as_ref());
                let groups_json: Vec<serde_json::Value> = raw_groups
                    .into_iter()
                    .filter(|g| g.len() >= 2)
                    .map(|g| {
                        let uids: Vec<u64> = g.iter().map(|&(u, _)| u).collect();
                        let sum: f32 = g.iter().map(|&(_, s)| s).sum();
                        let avg_score = sum / (g.len() as f32);
                        let min_score = g.iter().map(|&(_, s)| s).fold(1.0f32, f32::min);
                        json!({
                            "uids": uids,
                            "avgScore": avg_score,
                            "minScore": min_score,
                        })
                    })
                    .collect();
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "groups": groups_json,
                            "count": groups_json.len(),
                        }
                    })
                    .to_string(),
                );
            }

            // Mode 2b (v0.9.5): batch dequantized vector lookup (`query_vec_f32 == NULL`, `<= 2048` UIDs)
            if matches!(
                mode_lower.as_deref(),
                Some("get_vectors_batch") | Some("getvectorsbatch")
            ) {
                let Some(uids) = req.item_uids else {
                    return json_err_str("get_vectors_batch mode requires itemUids");
                };
                if uids.len() > MAX_GET_VECTORS_BATCH {
                    return json_err_str(&format!(
                        "get_vectors_batch: itemUids length {} exceeds max {}",
                        uids.len(),
                        MAX_GET_VECTORS_BATCH
                    ));
                }
                let batch = guard.get_vectors_batch(&uids);
                let mut vectors_map = Map::with_capacity(batch.len());
                for (uid, vec) in batch {
                    vectors_map.insert(uid.to_string(), json!(vec));
                }
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "dim": guard.dim() as u32,
                            "vectors": Value::Object(vectors_map),
                        }
                    })
                    .to_string(),
                );
            }

            // Mode 2c (v0.9.5): positive/negative visual recipe & moodboard centroid search
            if matches!(
                mode_lower.as_deref(),
                Some("recipe_search") | Some("recipesearch")
            ) {
                let text_slice: Option<&[f32]> = if query_vec_f32.is_null() {
                    None
                } else {
                    let d = dim as usize;
                    if d == 0 || d != guard.dim() {
                        return json_err_str(&format!(
                            "query vector dim mismatch (got {d}, index dim {})",
                            guard.dim()
                        ));
                    }
                    Some(unsafe { std::slice::from_raw_parts(query_vec_f32, d) })
                };

                let terms: Vec<VecRecipeTerm> = req
                    .terms
                    .unwrap_or_default()
                    .into_iter()
                    .map(|t| VecRecipeTerm {
                        item_uid: t.item_uid,
                        weight: t.weight,
                    })
                    .collect();
                let text_weight = req.text_weight.unwrap_or(1.0);
                let exclude_term_uids = req.exclude_term_uids.unwrap_or(true);
                let scope_set: Option<HashSet<u64>> =
                    req.allowed_uids.map(|v| v.into_iter().collect());
                let fts_ranked: Option<Vec<(u64, usize)>> = req.lexical_uids.map(|v| {
                    v.into_iter()
                        .enumerate()
                        .map(|(rank, uid)| (uid, rank + 1))
                        .collect()
                });
                let opts = VecSearchOptions {
                    top_k: req.top_k.unwrap_or(50).clamp(1, 5000),
                    coarse_k: req.coarse_k.unwrap_or(1024).clamp(64, 50_000),
                    scope_uids: scope_set.as_ref(),
                    fts_ranked: fts_ranked.as_deref(),
                    rrf_k: req.rrf_k.unwrap_or(60.0).max(1.0),
                    vec_weight: req.vec_weight.unwrap_or(1.0).max(0.0),
                    fts_weight: req.lex_weight.unwrap_or(1.0).max(0.0),
                };
                let min_score = req
                    .min_score
                    .filter(|v| v.is_finite())
                    .unwrap_or(f32::NEG_INFINITY);

                let res = match guard.recipe_search(
                    &terms,
                    text_slice,
                    text_weight,
                    exclude_term_uids,
                    &opts,
                ) {
                    Ok(r) => r,
                    Err(e) => return json_err_str(&e),
                };
                let hits_json: Vec<Value> = res
                    .hits
                    .into_iter()
                    .filter(|h| h.score >= min_score)
                    .map(|h| {
                        json!({
                            "uid": h.item_uid,
                            "itemUid": h.item_uid,
                            "score": h.score,
                            "cosine": h.cosine,
                            "vecRank": h.vec_rank,
                            "ftsRank": h.fts_rank,
                        })
                    })
                    .collect();
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "hits": hits_json,
                            "count": hits_json.len(),
                            "missingUids": res.missing_uids,
                        }
                    })
                    .to_string(),
                );
            }

            // Mode 2d (v0.9.5): semantic clustering of a UID subset (e.g. Moodboard auto-frame)
            if matches!(
                mode_lower.as_deref(),
                Some("cluster_uids") | Some("clusteruids")
            ) {
                let Some(uids) = req.item_uids else {
                    return json_err_str("cluster_uids mode requires itemUids");
                };
                if uids.len() > MAX_CLUSTER_UIDS {
                    return json_err_str(&format!(
                        "cluster_uids: itemUids length {} exceeds max {}",
                        uids.len(),
                        MAX_CLUSTER_UIDS
                    ));
                }
                let threshold = req.threshold.unwrap_or(0.72);
                let max_clusters = req.max_clusters.unwrap_or(12).min(512);
                let res = guard.cluster_uids(&uids, threshold, max_clusters);
                let clusters_json: Vec<Value> = res
                    .clusters
                    .into_iter()
                    .map(|c| {
                        json!({
                            "uids": c.uids,
                            "centroidUid": c.centroid_uid,
                            "avgScore": c.avg_score,
                        })
                    })
                    .collect();
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "clusters": clusters_json,
                            "unclusteredUids": res.unclustered_uids,
                        }
                    })
                    .to_string(),
                );
            }

            // Mode 3: Stats mode (either null query vector or explicit mode="stats")
            if query_vec_f32.is_null() || mode_lower.as_deref() == Some("stats") {
                let st = guard.stats();
                return into_c_string(
                    json!({
                        "status": "success",
                        "data": {
                            "dim": st.dim,
                            "totalSlots": st.total_slots,
                            "aliveCount": st.alive_count,
                            "tombstones": st.tombstones,
                            "walPending": st.wal_pending,
                            "binaryBytes": st.binary_bytes,
                            "mmapBytes": st.mmap_bytes,
                        }
                    })
                    .to_string(),
                );
            }

            let d = dim as usize;
            if d == 0 || d != guard.dim() {
                return json_err_str(&format!(
                    "query vector dim mismatch (got {d}, index dim {})",
                    guard.dim()
                ));
            }
            let query_slice = unsafe { std::slice::from_raw_parts(query_vec_f32, d) };
            let scope_set: Option<HashSet<u64>> = req.allowed_uids.map(|v| v.into_iter().collect());
            let fts_ranked: Option<Vec<(u64, usize)>> = req.lexical_uids.map(|v| {
                v.into_iter()
                    .enumerate()
                    .map(|(rank, uid)| (uid, rank + 1))
                    .collect()
            });

            let opts = VecSearchOptions {
                top_k: req.top_k.unwrap_or(50).clamp(1, 5000),
                coarse_k: req.coarse_k.unwrap_or(1024).clamp(64, 50_000),
                scope_uids: scope_set.as_ref(),
                fts_ranked: fts_ranked.as_deref(),
                rrf_k: req.rrf_k.unwrap_or(60.0).max(1.0),
                vec_weight: req.vec_weight.unwrap_or(1.0).max(0.0),
                fts_weight: req.lex_weight.unwrap_or(1.0).max(0.0),
            };

            let min_score = req.min_score.unwrap_or(f32::NEG_INFINITY);
            let hits = match guard.search_scoped_rrf(query_slice, &opts) {
                Ok(h) => h,
                Err(e) => return json_err_str(&e),
            };

            let hits_json: Vec<serde_json::Value> = hits
                .into_iter()
                .filter(|h| h.score >= min_score)
                .map(|h| {
                    json!({
                        "uid": h.item_uid,
                        "itemUid": h.item_uid,
                        "score": h.score,
                        "cosine": h.cosine,
                        "vecRank": h.vec_rank,
                        "ftsRank": h.fts_rank,
                    })
                })
                .collect();
            into_c_string(
                json!({
                    "status": "success",
                    "data": {
                        "hits": hits_json,
                        "count": hits_json.len(),
                    }
                })
                .to_string(),
            )
        },
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::{CStr, CString};
    use std::fs;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn take_json(ptr: *mut c_char) -> serde_json::Value {
        assert!(!ptr.is_null());
        let s = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
        crate::trove_string_free(ptr);
        serde_json::from_str(&s).expect("valid JSON response")
    }

    fn make_unit_vec(dim: usize, seed: u64) -> Vec<f32> {
        let mut s = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15).wrapping_add(1);
        let mut v = Vec::with_capacity(dim);
        for _ in 0..dim {
            s ^= s >> 12;
            s ^= s << 25;
            s ^= s >> 27;
            let f = ((s.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 40) as f32) / ((1u32 << 24) as f32);
            v.push(f * 2.0 - 1.0);
        }
        let norm = v.iter().map(|x| x * x).sum::<f32>().sqrt();
        v.into_iter().map(|x| x / norm).collect()
    }

    #[test]
    fn ffi_vec_get_vector_and_near_duplicates_zero_new_c_abi() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_ffi_vec_{}_{nanos}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        let dir_c = CString::new(dir.to_string_lossy().as_ref()).unwrap();

        let dim = 128u32;
        let handle = trove_vec_open(dir_c.as_ptr(), dim);
        assert!(!handle.is_null());

        let v1 = make_unit_vec(dim as usize, 7);
        let v1_dup: Vec<f32> = v1
            .iter()
            .zip(make_unit_vec(dim as usize, 8).iter())
            .map(|(&a, &b)| a + 0.05 * b)
            .collect();
        let v2 = make_unit_vec(dim as usize, 99);

        let uids: [u64; 3] = [101, 102, 201];
        let mut flat = Vec::new();
        flat.extend_from_slice(&v1);
        flat.extend_from_slice(&v1_dup);
        flat.extend_from_slice(&v2);
        assert_eq!(
            trove_vec_upsert_batch(handle, uids.as_ptr(), flat.as_ptr(), uids.len(), dim),
            3
        );
        // Compact to mmap
        assert_eq!(
            trove_vec_upsert_batch(handle, std::ptr::null(), std::ptr::null(), 0, dim),
            3
        );

        // 1. mode == "get_vector" (found)
        let req_get = CString::new(r#"{"mode":"get_vector","itemUid":101}"#).unwrap();
        let resp_get = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_get.as_ptr(),
        ));
        assert_eq!(resp_get["status"], "success");
        assert_eq!(resp_get["data"]["found"], true);
        assert_eq!(resp_get["data"]["vector"].as_array().unwrap().len(), dim as usize);

        // 2. mode == "get_vector" (missing)
        let req_miss = CString::new(r#"{"mode":"get_vector","itemUid":99999}"#).unwrap();
        let resp_miss = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_miss.as_ptr(),
        ));
        assert_eq!(resp_miss["status"], "success");
        assert_eq!(resp_miss["data"]["found"], false);

        // 3. mode == "near_duplicates"
        let req_dups = CString::new(r#"{"mode":"near_duplicates","threshold":0.93,"maxGroups":10}"#).unwrap();
        let resp_dups = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_dups.as_ptr(),
        ));
        assert_eq!(resp_dups["status"], "success");
        let groups = resp_dups["data"]["groups"].as_array().unwrap();
        assert_eq!(groups.len(), 1);
        let mut g_uids: Vec<u64> = groups[0]["uids"]
            .as_array()
            .unwrap()
            .iter()
            .map(|v| v.as_u64().unwrap())
            .collect();
        g_uids.sort();
        assert_eq!(g_uids, vec![101, 102]);
        assert!(groups[0]["avgScore"].as_f64().unwrap() >= 0.95);

        trove_vec_free(handle);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v095_ffi_vec_get_vectors_batch_recipe_search_and_cluster_uids() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_v095_ffi_vec_modes_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        let dir_c = CString::new(dir.to_string_lossy().as_ref()).unwrap();

        let dim = 64u32;
        let handle = trove_vec_open(dir_c.as_ptr(), dim);
        assert!(!handle.is_null());

        let basis = |axis: usize| -> Vec<f32> {
            let mut v = vec![0.0f32; dim as usize];
            v[axis] = 1.0;
            v
        };
        let e0 = basis(0);
        let e1 = basis(1);
        let e2 = basis(2);
        let e0_plus_e1: Vec<f32> = e0.iter().zip(e1.iter()).map(|(a, b)| a + b).collect();
        let e0_minus_e2: Vec<f32> = e0.iter().zip(e2.iter()).map(|(a, b)| a - b).collect();
        let e0_plus_e2: Vec<f32> = e0.iter().zip(e2.iter()).map(|(a, b)| a + b).collect();
        // Two semantic clusters for cluster_uids
        let c_a1 = make_unit_vec(dim as usize, 100);
        let c_a2: Vec<f32> = c_a1
            .iter()
            .zip(make_unit_vec(dim as usize, 101).iter())
            .map(|(a, b)| a + 0.1 * b)
            .collect();
        let c_a3: Vec<f32> = c_a1
            .iter()
            .zip(make_unit_vec(dim as usize, 102).iter())
            .map(|(a, b)| a + 0.12 * b)
            .collect();
        let c_b1 = make_unit_vec(dim as usize, 200);
        let c_b2: Vec<f32> = c_b1
            .iter()
            .zip(make_unit_vec(dim as usize, 201).iter())
            .map(|(a, b)| a + 0.1 * b)
            .collect();
        let outlier = make_unit_vec(dim as usize, 300);
        let zero_vec = vec![0.0f32; dim as usize];

        let uids: [u64; 13] = [1, 2, 3, 10, 11, 12, 101, 102, 103, 201, 202, 301, 401];
        let flat = [
            e0.as_slice(),
            e1.as_slice(),
            e2.as_slice(),
            e0_plus_e1.as_slice(),
            e0_minus_e2.as_slice(),
            e0_plus_e2.as_slice(),
            c_a1.as_slice(),
            c_a2.as_slice(),
            c_a3.as_slice(),
            c_b1.as_slice(),
            c_b2.as_slice(),
            outlier.as_slice(),
            zero_vec.as_slice(),
        ]
        .concat();
        assert_eq!(
            trove_vec_upsert_batch(handle, uids.as_ptr(), flat.as_ptr(), uids.len(), dim),
            uids.len() as i32
        );
        assert_eq!(
            trove_vec_upsert_batch(handle, std::ptr::null(), std::ptr::null(), 0, dim),
            uids.len() as i32
        );

        // 1. mode == "get_vectors_batch": returns present UIDs (including zero vec), omits missing
        let req_batch = CString::new(r#"{"mode":"get_vectors_batch","itemUids":[1,401,9999,1]}"#).unwrap();
        let resp_batch = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_batch.as_ptr(),
        ));
        assert_eq!(resp_batch["status"], "success");
        assert_eq!(resp_batch["data"]["dim"], dim);
        let vecs = resp_batch["data"]["vectors"].as_object().unwrap();
        assert_eq!(vecs.len(), 2);
        assert_eq!(vecs["1"].as_array().unwrap().len(), dim as usize);
        assert_eq!(vecs["401"].as_array().unwrap().len(), dim as usize);
        assert!(!vecs.contains_key("9999"));

        // 1b. mode == "get_vectors_batch" > 2048 UIDs rejected cleanly
        let over_uids: Vec<u64> = (1..=(MAX_GET_VECTORS_BATCH as u64 + 1)).collect();
        let req_over = CString::new(
            json!({"mode": "get_vectors_batch", "itemUids": over_uids}).to_string(),
        )
        .unwrap();
        let resp_over = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_over.as_ptr(),
        ));
        assert_eq!(resp_over["status"], "error");

        // 1c. mode == "get_vectors_batch" without itemUids rejected cleanly
        let req_no_uids = CString::new(r#"{"mode":"get_vectors_batch"}"#).unwrap();
        let resp_no_uids = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_no_uids.as_ptr(),
        ));
        assert_eq!(resp_no_uids["status"], "error");

        // 2. mode == "recipe_search": negative recipe (+1*uid1 - 1*uid3) + missing uid 8888
        let req_neg = CString::new(
            r#"{"mode":"recipe_search","terms":[{"itemUid":1,"weight":1.0},{"itemUid":3,"weight":-1.0},{"itemUid":8888,"weight":0.5}],"excludeTermUids":true,"topK":5,"allowedUids":[1,2,3,10,11,12]}"#,
        )
        .unwrap();
        let resp_neg = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_neg.as_ptr(),
        ));
        assert_eq!(resp_neg["status"], "success");
        assert_eq!(resp_neg["data"]["missingUids"], json!([8888]));
        let hits = resp_neg["data"]["hits"].as_array().unwrap();
        assert_eq!(hits[0]["itemUid"], 11);
        assert!(hits.iter().all(|h| h["itemUid"] != 1 && h["itemUid"] != 3));

        // 2b. mode == "recipe_search" with text query_vec_f32 overlay (`e0 + 1.0 * e1` -> uid 10)
        let req_txt = CString::new(
            r#"{"mode":"recipe_search","terms":[{"itemUid":1,"weight":1.0}],"textWeight":1.0,"excludeTermUids":true,"topK":3,"allowedUids":[1,10,11,12]}"#,
        )
        .unwrap();
        let resp_txt = take_json(trove_vec_search_scoped_rrf(
            handle,
            e1.as_ptr(),
            dim,
            req_txt.as_ptr(),
        ));
        assert_eq!(resp_txt["status"], "success");
        assert_eq!(resp_txt["data"]["hits"][0]["itemUid"], 10);

        // 2c. mode == "recipe_search" cancelled zero vector (+1*uid1 - 1*uid1) -> empty hits
        let req_cancel = CString::new(
            r#"{"mode":"recipe_search","terms":[{"itemUid":1,"weight":1.0},{"itemUid":1,"weight":-1.0}]}"#,
        )
        .unwrap();
        let resp_cancel = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_cancel.as_ptr(),
        ));
        assert_eq!(resp_cancel["status"], "success");
        assert_eq!(resp_cancel["data"]["count"], 0);

        // 2d. mode == "recipe_search" with non-null query_vec_f32 dim mismatch -> error
        let resp_bad_dim = take_json(trove_vec_search_scoped_rrf(
            handle,
            e1.as_ptr(),
            dim + 1,
            req_txt.as_ptr(),
        ));
        assert_eq!(resp_bad_dim["status"], "error");

        // 3. mode == "cluster_uids": 2 clusters + outlier + zero vec + missing UID + stability
        let req_cl_a = CString::new(
            r#"{"mode":"cluster_uids","itemUids":[101,102,103,201,202,301,401,9999],"threshold":0.72,"maxClusters":12}"#,
        )
        .unwrap();
        let req_cl_b = CString::new(
            r#"{"mode":"cluster_uids","itemUids":[9999,202,401,103,301,201,101,102],"threshold":0.72,"maxClusters":12}"#,
        )
        .unwrap();
        let resp_cl_a = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_cl_a.as_ptr(),
        ));
        let resp_cl_b = take_json(trove_vec_search_scoped_rrf(
            handle,
            std::ptr::null(),
            dim,
            req_cl_b.as_ptr(),
        ));
        assert_eq!(resp_cl_a["status"], "success");
        assert_eq!(resp_cl_a, resp_cl_b, "cluster_uids must be permutation-invariant");
        let clusters = resp_cl_a["data"]["clusters"].as_array().unwrap();
        assert_eq!(clusters.len(), 2);
        assert_eq!(clusters[0]["uids"].as_array().unwrap().len(), 3);
        assert_eq!(clusters[1]["uids"].as_array().unwrap().len(), 2);
        assert_eq!(resp_cl_a["data"]["unclusteredUids"], json!([301, 401, 9999]));

        trove_vec_free(handle);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v095_ffi_vec_concurrent_readers_and_writers_safety() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_v095_ffi_vec_conc_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        let dir_c = CString::new(dir.to_string_lossy().as_ref()).unwrap();

        let dim = 64u32;
        let handle = trove_vec_open(dir_c.as_ptr(), dim);
        assert!(!handle.is_null());

        // Seed 64 vectors
        let init_uids: Vec<u64> = (1..=64u64).collect();
        let mut init_flat = Vec::with_capacity(64 * dim as usize);
        for &u in &init_uids {
            init_flat.extend_from_slice(&make_unit_vec(dim as usize, u));
        }
        assert_eq!(
            trove_vec_upsert_batch(handle, init_uids.as_ptr(), init_flat.as_ptr(), init_uids.len(), dim),
            64
        );

        let handle_addr = handle as usize;
        std::thread::scope(|s| {
            // 4 parallel reader threads invoking all new modes + stats concurrently
            for tid in 0..4u64 {
                s.spawn(move || {
                    let h = handle_addr as *const TroveVecIndex;
                    let req_batch = CString::new(r#"{"mode":"get_vectors_batch","itemUids":[1,2,3,10,20,999]}"#).unwrap();
                    let req_recipe = CString::new(
                        r#"{"mode":"recipe_search","terms":[{"itemUid":1,"weight":1.0},{"itemUid":2,"weight":-0.3}],"topK":8}"#,
                    )
                    .unwrap();
                    let req_cluster = CString::new(
                        r#"{"mode":"cluster_uids","itemUids":[1,2,3,4,5,6,7,8,9,10],"threshold":0.72,"maxClusters":4}"#,
                    )
                    .unwrap();
                    let qvec = make_unit_vec(dim as usize, 500 + tid);
                    for iter in 0..40usize {
                        let resp = match iter % 3 {
                            0 => take_json(trove_vec_search_scoped_rrf(h, std::ptr::null(), dim, req_batch.as_ptr())),
                            1 => take_json(trove_vec_search_scoped_rrf(h, qvec.as_ptr(), dim, req_recipe.as_ptr())),
                            _ => take_json(trove_vec_search_scoped_rrf(h, std::ptr::null(), dim, req_cluster.as_ptr())),
                        };
                        assert_eq!(resp["status"], "success");
                    }
                });
            }

            // 1 concurrent writer thread upserting, tombstoning, and compacting while readers run
            s.spawn(move || {
                let h = handle_addr as *mut TroveVecIndex;
                for round in 0..20u64 {
                    let uid = 65 + (round % 16);
                    let v = make_unit_vec(dim as usize, 1000 + round);
                    assert_eq!(trove_vec_upsert_batch(h, &uid, v.as_ptr(), 1, dim), 1);
                    if round % 5 == 2 {
                        let del_uid = 65 + ((round - 1) % 16);
                        let _ = trove_vec_upsert_batch(h, &del_uid, std::ptr::null(), 1, dim);
                    }
                    if round % 7 == 0 {
                        let alive = trove_vec_upsert_batch(h, std::ptr::null(), std::ptr::null(), 0, dim);
                        assert!(alive >= 64);
                    }
                }
            });
        });

        trove_vec_free(handle);
        let _ = fs::remove_dir_all(&dir);
    }
}
