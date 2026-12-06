//! Pure-Rust mmap Vector Engine C-ABI exports (4 functions: open, free, upsert_batch, search_scoped_rrf).

use serde::Deserialize;
use serde_json::json;
use std::collections::HashSet;
use std::os::raw::c_char;
use std::path::Path;
use std::sync::RwLock;
use trove_core::vec_index::{VecIndex, VecSearchOptions};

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

#[derive(Debug, Default, Deserialize)]
struct VecSearchReq {
    #[serde(default)]
    mode: Option<String>,
    #[serde(default, rename = "itemUid", alias = "item_uid", alias = "uid")]
    item_uid: Option<u64>,
    #[serde(default, alias = "minCosine", alias = "min_cosine")]
    threshold: Option<f32>,
    #[serde(default, rename = "maxGroups", alias = "max_groups")]
    max_groups: Option<usize>,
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
}
