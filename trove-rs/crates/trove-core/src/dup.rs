//! Duplicate file scanner (size grouping + 8KB prefix hash + Rayon full SHA-1)
//! matching `src/eagle_files_dup.py`.

use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::path::{Path, PathBuf};

use crate::asset::{sha1_file, sha1_prefix};
use crate::library::Library;
use crate::phash::{
    compute_library_phashes, format_hash_hex, group_similar_hashes, hamming, MAX_GROUPS,
    MAX_THRESHOLD,
};
use crate::record::ItemRecord;

const PREFIX_BYTES: usize = 8192;

fn format_quality_tier(ext_lower: &str) -> u8 {
    match ext_lower {
        // RAW formats (highest fidelity)
        "dng" | "cr2" | "cr3" | "nef" | "arw" | "raf" | "orf" | "rw2" | "pef" | "srw"
        | "iiq" | "3fr" | "gpr" | "x3f" | "raw" => 5,
        // Lossless raster & master design files
        "png" | "tif" | "tiff" | "bmp" | "exr" | "hdr" | "psd" | "psb" | "svg" | "ai" | "eps" => 4,
        // Modern high-efficiency formats
        "jxl" | "avif" | "heic" | "heif" | "webp" => 3,
        // Standard lossy
        "jpg" | "jpeg" | "gif" => 2,
        _ => 1,
    }
}

fn triage_keep_rank(triage: u8) -> u8 {
    match triage {
        1 => 2, // Pick
        0 => 1, // Unflagged
        _ => 0, // Reject
    }
}

/// Smart-keep preference comparator (descending quality -> best candidate sorted FIRST):
/// non-deleted -> pixel area -> RAW/lossless tier -> star -> triage -> file size -> tags/folders -> earliest btime -> id.
fn cmp_smart_keep(a: &ItemRecord, b: &ItemRecord) -> std::cmp::Ordering {
    let px_a = a.px.max(0.0) as u64;
    let px_b = b.px.max(0.0) as u64;
    let tier_a = format_quality_tier(a.ext_lower.as_str());
    let tier_b = format_quality_tier(b.ext_lower.as_str());
    let star_a = a.star.unwrap_or(0);
    let star_b = b.star.unwrap_or(0);
    let tri_a = triage_keep_rank(a.triage);
    let tri_b = triage_keep_rank(b.triage);
    let sz_a = a.size.unwrap_or(0).max(0) as u64;
    let sz_b = b.size.unwrap_or(0).max(0) as u64;
    let rich_a = a.tags.len() + a.folders.len();
    let rich_b = b.tags.len() + b.folders.len();

    a.is_deleted
        .cmp(&b.is_deleted)
        .then_with(|| px_b.cmp(&px_a))
        .then_with(|| tier_b.cmp(&tier_a))
        .then_with(|| star_b.cmp(&star_a))
        .then_with(|| tri_b.cmp(&tri_a))
        .then_with(|| sz_b.cmp(&sz_a))
        .then_with(|| rich_b.cmp(&rich_a))
        .then_with(|| a.btime.unwrap_or(i64::MAX).cmp(&b.btime.unwrap_or(i64::MAX)))
        .then_with(|| a.id.cmp(&b.id))
}

fn load_ignored_pairs(lib: &Library) -> HashSet<(String, String)> {
    lib.store
        .as_ref()
        .and_then(|mtx| {
            let guard = mtx.lock().unwrap_or_else(|e| e.into_inner());
            guard.load_dup_ignore_pairs().ok()
        })
        .unwrap_or_default()
}

#[inline]
fn is_pair_ignored(ignored: &HashSet<(String, String)>, a: &str, b: &str) -> bool {
    if ignored.is_empty() {
        return false;
    }
    let (lo, hi) = if a <= b { (a, b) } else { (b, a) };
    ignored.contains(&(lo.to_string(), hi.to_string()))
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DupItemEntry {
    pub id: String,
    pub name: String,
    pub ext: String,
    pub path: String,
    #[serde(default)]
    pub size: u64,
    pub star: i64,
    pub tags: Vec<String>,
    pub folders: Vec<String>,
    pub btime: i64,
    #[serde(rename = "isDeleted")]
    pub is_deleted: bool,
    pub width: i64,
    pub height: i64,
}

impl DupItemEntry {
    fn from_record(m: &ItemRecord, path: String, size: u64) -> Self {
        Self {
            id: m.id.clone(),
            name: m.name.clone(),
            ext: m.ext.to_string(),
            path,
            size,
            star: m.star.unwrap_or(0),
            tags: m.tags.clone(),
            folders: m.folders.clone(),
            btime: m.btime.unwrap_or(0),
            is_deleted: m.is_deleted,
            width: m.width.unwrap_or(0.0) as i64,
            height: m.height.unwrap_or(0.0) as i64,
        }
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DupGroup {
    pub sha1: String,
    pub size: u64,
    pub count: usize,
    pub wasted: u64,
    pub items: Vec<DupItemEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct DupReport {
    pub groups: Vec<DupGroup>,
    pub dup_items: usize,
    pub wasted: u64,
    pub scanned: usize,
    pub hashed: usize,
    pub skipped_big: Vec<ValueSizeSkip>,
    #[serde(default)]
    pub skipped_cloud_evicted: usize,
    pub min_size: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct ValueSizeSkip {
    pub size: u64,
    pub count: usize,
}

pub fn find_duplicates(lib: &Library, min_size: u64, max_items: Option<usize>) -> DupReport {
    find_duplicates_ex(lib, min_size, max_items, false)
}

/// Duplicate scanner supporting `mcp_context` (when `true`, excludes all `NO_MCP` assets with zero leakage).
/// Never opens cloud-evicted (`SF_DATALESS` or `.icloud`) files.
pub fn find_duplicates_ex(
    lib: &Library,
    min_size: u64,
    max_items: Option<usize>,
    mcp_context: bool,
) -> DupReport {
    let mut by_size: HashMap<u64, Vec<&crate::library::ItemRecord>> = HashMap::new();
    let mut scanned = 0usize;
    let mut skipped_cloud_evicted = 0usize;
    for m in &lib.records {
        if mcp_context && lib.is_rec_mcp_hidden(m) {
            continue;
        }
        let Some(ref orig) = m.original else { continue };
        let sz = m.size.unwrap_or(0).max(0) as u64;
        if sz < min_size {
            continue;
        }
        if crate::platform::is_cloud_evicted_path(orig) {
            skipped_cloud_evicted += 1;
            continue;
        }
        scanned += 1;
        by_size.entry(sz).or_default().push(m);
    }

    let mut candidate_sizes: Vec<(u64, Vec<&crate::library::ItemRecord>)> = by_size
        .into_iter()
        .filter(|(_, rows)| rows.len() >= 2)
        .collect();
    candidate_sizes.sort_by(|a, b| b.0.cmp(&a.0));

    let mut skipped_big = Vec::new();
    let mut to_prehash: Vec<(u64, &crate::library::ItemRecord)> = Vec::new();

    for (sz, rows) in candidate_sizes {
        if let Some(lim) = max_items {
            if rows.len() > lim {
                skipped_big.push(ValueSizeSkip {
                    size: sz,
                    count: rows.len(),
                });
                continue;
            }
        }
        for m in rows {
            to_prehash.push((sz, m));
        }
    }

    // Parallel 8KB prefix hash for candidate files, grouping by (size, prefix_sha1).
    let prehashed: Vec<(u64, usize, Option<String>)> = to_prehash
        .par_iter()
        .enumerate()
        .map(|(idx, (sz, m))| {
            let h = m
                .original
                .as_ref()
                .filter(|p| !crate::platform::is_file_dataless(p))
                .and_then(|p| sha1_prefix(p, PREFIX_BYTES).ok());
            (*sz, idx, h)
        })
        .collect();

    let mut by_prefix: HashMap<(u64, String), Vec<&crate::library::ItemRecord>> = HashMap::new();
    for (sz, idx, hopt) in prehashed {
        if let Some(h) = hopt {
            by_prefix.entry((sz, h)).or_default().push(to_prehash[idx].1);
        }
    }

    let mut full_targets: Vec<(u64, &crate::library::ItemRecord)> = Vec::new();
    for ((sz, _), rows) in by_prefix {
        if rows.len() >= 2 {
            for m in rows {
                full_targets.push((sz, m));
            }
        }
    }

    let hashed = full_targets.len();
    let full_hashed: Vec<(u64, usize, Option<(String, PathBuf)>)> = full_targets
        .par_iter()
        .enumerate()
        .map(|(idx, (sz, m))| {
            let p = m.original.as_ref().filter(|pp| !crate::platform::is_file_dataless(pp));
            let h = p.and_then(|pp| sha1_file(pp).ok().map(|s| (s, pp.clone())));
            (*sz, idx, h)
        })
        .collect();

    let mut by_sha1: HashMap<(u64, String), Vec<DupItemEntry>> = HashMap::new();
    for (sz, idx, res) in full_hashed {
        if let Some((sha1, path)) = res {
            let m = full_targets[idx].1;
            by_sha1.entry((sz, sha1)).or_default().push(
                DupItemEntry::from_record(m, path.to_string_lossy().into_owned(), sz),
            );
        }
    }

    let ignored_pairs = load_ignored_pairs(lib);
    let mut groups = Vec::new();
    let mut dup_items = 0usize;
    let mut total_wasted = 0u64;
    for ((sz, sha1), mut entries) in by_sha1 {
        if entries.len() < 2 {
            continue;
        }
        entries.sort_by(|a, b| {
            let ra = lib.id_to_idx.get(&a.id).and_then(|&i| lib.records.get(i));
            let rb = lib.id_to_idx.get(&b.id).and_then(|&i| lib.records.get(i));
            match (ra, rb) {
                (Some(ma), Some(mb)) => cmp_smart_keep(ma, mb),
                _ => a.btime.cmp(&b.btime).then_with(|| a.id.cmp(&b.id)),
            }
        });
        if !ignored_pairs.is_empty() {
            let keep_id = entries[0].id.clone();
            entries.retain(|e| e.id == keep_id || !is_pair_ignored(&ignored_pairs, &keep_id, &e.id));
            if entries.len() < 2 {
                continue;
            }
        }
        let cnt = entries.len();
        let wasted = sz * (cnt as u64 - 1);
        dup_items += cnt;
        total_wasted += wasted;
        groups.push(DupGroup {
            sha1,
            size: sz,
            count: cnt,
            wasted,
            items: entries,
        });
    }
    groups.sort_by(|a, b| b.wasted.cmp(&a.wasted).then_with(|| a.sha1.cmp(&b.sha1)));
    DupReport {
        groups,
        dup_items,
        wasted: total_wasted,
        scanned,
        hashed,
        skipped_big,
        skipped_cloud_evicted,
        min_size,
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SimilarDupGroup {
    pub hash: String,
    pub size: u64,
    pub count: usize,
    pub wasted: u64,
    pub dist: u32,
    pub keep: String,
    pub ids: Vec<String>,
    pub names: Vec<String>,
    pub paths: Vec<String>,
    pub sizes: Vec<u64>,
    pub items: Vec<DupItemEntry>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct SimilarDupReport {
    pub mode: String,
    pub groups: Vec<SimilarDupGroup>,
    pub dup_items: usize,
    pub wasted: u64,
    pub scanned: usize,
    pub hashed: usize,
    pub cached: usize,
    pub skipped: usize,
    #[serde(default)]
    pub skipped_cloud_evicted: usize,
    pub threshold: u32,
    pub min_size: u64,
    pub capped: bool,
}

/// Visual near-duplicate scanner backed by 64-bit dHash + LSH bucketing + Union-Find.
/// When `mcp_context == true`, strictly excludes all `NO_MCP` assets with zero leakage.
pub fn find_similar_duplicates(
    lib: &Library,
    threshold: u32,
    mcp_context: bool,
) -> SimilarDupReport {
    find_similar_duplicates_ex(lib, threshold, 0, None, mcp_context)
}

/// Extended near-duplicate scanner supporting `min_size` filtering and explicit `state_dir` cache override.
pub fn find_similar_duplicates_ex(
    lib: &Library,
    threshold: u32,
    min_size: u64,
    state_dir_override: Option<&Path>,
    mcp_context: bool,
) -> SimilarDupReport {
    let eff_threshold = threshold.min(MAX_THRESHOLD);
    let computed = compute_library_phashes(lib, min_size, state_dir_override, mcp_context);
    let raw_groups = group_similar_hashes(&computed.hashes, eff_threshold);
    let ignored_pairs = load_ignored_pairs(lib);

    let mut groups: Vec<SimilarDupGroup> = Vec::with_capacity(raw_groups.len());
    for mut idxs in raw_groups {
        idxs.sort_by(|&a, &b| cmp_smart_keep(&lib.records[a], &lib.records[b]));
        if !ignored_pairs.is_empty() {
            let keep_id = lib.records[idxs[0]].id.clone();
            idxs.retain(|&idx| {
                let id = &lib.records[idx].id;
                id == &keep_id || !is_pair_ignored(&ignored_pairs, &keep_id, id)
            });
            if idxs.len() < 2 {
                continue;
            }
        }
        let keep_idx = idxs[0];
        let keep_hash = computed.hash_by_idx.get(&keep_idx).copied().unwrap_or(0);
        let mut max_dist = 0u32;
        let mut ids = Vec::with_capacity(idxs.len());
        let mut names = Vec::with_capacity(idxs.len());
        let mut paths = Vec::with_capacity(idxs.len());
        let mut sizes = Vec::with_capacity(idxs.len());
        let mut items = Vec::with_capacity(idxs.len());

        for &idx in &idxs {
            let m = &lib.records[idx];
            if let Some(&h) = computed.hash_by_idx.get(&idx) {
                max_dist = max_dist.max(hamming(keep_hash, h));
            }
            let sz = m.size.unwrap_or(0).max(0) as u64;
            let p_str = m
                .original
                .as_ref()
                .or_else(|| computed.src_by_idx.get(&idx))
                .map(|p| p.to_string_lossy().into_owned())
                .unwrap_or_default();
            ids.push(m.id.clone());
            names.push(m.name.clone());
            paths.push(p_str.clone());
            sizes.push(sz);
            items.push(DupItemEntry::from_record(m, p_str, sz));
        }
        let base_sz = sizes.first().copied().unwrap_or(0);
        let sum_sz: u64 = sizes.iter().copied().sum();
        let wasted = sum_sz.saturating_sub(base_sz);
        let keep = ids[0].clone();
        groups.push(SimilarDupGroup {
            hash: format_hash_hex(keep_hash),
            size: base_sz,
            count: idxs.len(),
            wasted,
            dist: max_dist,
            keep,
            ids,
            names,
            paths,
            sizes,
            items,
        });
    }

    groups.sort_by(|a, b| b.wasted.cmp(&a.wasted).then_with(|| a.keep.cmp(&b.keep)));
    let capped = groups.len() > MAX_GROUPS;
    if capped {
        groups.truncate(MAX_GROUPS);
    }
    let dup_items: usize = groups.iter().map(|g| g.count.saturating_sub(1)).sum();
    let total_wasted: u64 = groups.iter().map(|g| g.wasted).sum();

    SimilarDupReport {
        mode: "similar".to_string(),
        groups,
        dup_items,
        wasted: total_wasted,
        scanned: computed.hashes.len(),
        hashed: computed.hashed,
        cached: computed.cached,
        skipped: computed.skipped,
        skipped_cloud_evicted: computed.skipped_cloud_evicted,
        threshold: eff_threshold,
        min_size,
        capped,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_support::{build_wave_bmp, make_asset_row, make_folder, make_upsert, unique_temp_path};
    use std::fs;

    #[test]
    fn similar_duplicates_cache_reuse_and_mcp_zero_leak() {
        let base = unique_temp_path("trove_dup_sim", "");
        let lib_dir = base.join("SimStudio.trovelib");
        let state_dir = base.join("state");
        fs::create_dir_all(&state_dir).unwrap();

        let mut store = trove_store::Store::create_managed(&lib_dir, "SimStudio").unwrap();
        let mk_folder = |id: &str, name: &str, mcp: bool| trove_store::FolderCreate {
            ai_indexing_allowed: mcp,
            mcp_visible: mcp,
            ..make_folder(id, name)
        };
        store
            .create_folders_batch(
                &[
                    mk_folder("F_PUB", "Public", true),
                    mk_folder("F_PRIV", "Secret", false),
                ],
                "seed folders",
            )
            .unwrap();

        let mk_asset = |id: &str, name: &str, bytes: &[u8], fid: &str, btime: i64| {
            let rel = trove_store::managed_media_rel_path(id, name, "bmp");
            let dst = lib_dir.join("media").join(&rel);
            fs::create_dir_all(dst.parent().unwrap()).unwrap();
            fs::write(&dst, bytes).unwrap();
            trove_store::AssetUpsert {
                folder_ids: vec![fid.into()],
                ..make_upsert(trove_store::AssetRow {
                    rel_path: rel,
                    mime: Some("image/bmp".into()),
                    width: Some(64.0),
                    height: Some(64.0),
                    size_bytes: bytes.len() as i64,
                    btime_ms: btime,
                    mtime_ms: btime,
                    ..make_asset_row(id, name, "bmp")
                })
            }
        };

        let img_orig = build_wave_bmp(64, 64, 0, false);
        let img_near = build_wave_bmp(48, 48, 6, false);
        let img_secret_near = build_wave_bmp(56, 56, 4, false);
        let img_other = build_wave_bmp(64, 64, 0, true);

        store
            .upsert_assets_batch(
                &[
                    mk_asset("A_ORIG", "orig", &img_orig, "F_PUB", 1000),
                    mk_asset("A_NEAR", "near", &img_near, "F_PUB", 2000),
                    mk_asset("A_SECRET", "secret_near", &img_secret_near, "F_PRIV", 1500),
                    mk_asset("A_DIFF", "diff", &img_other, "F_PUB", 3000),
                ],
                "seed assets",
            )
            .unwrap();
        drop(store);

        let lib = Library::open(&lib_dir, None).unwrap();

        // 1. Full (non-MCP) scan: A_ORIG, A_SECRET, A_NEAR form 1 group of 3; cache written to state_dir/phash/<id>.json
        let r1 = find_similar_duplicates_ex(&lib, 3, 0, Some(&state_dir), false);
        assert_eq!(r1.scanned, 4);
        assert_eq!(r1.hashed, 4);
        assert_eq!(r1.cached, 0);
        assert_eq!(r1.groups.len(), 1);
        assert_eq!(r1.groups[0].count, 3);
        assert_eq!(r1.groups[0].keep, "A_ORIG");
        assert!(crate::phash::phash_cache_path(&state_dir, &lib).is_file());

        // 2. Second scan reuses cache (hashed == 0, cached == 4)
        let r2 = find_similar_duplicates_ex(&lib, 3, 0, Some(&state_dir), false);
        assert_eq!(r2.hashed, 0);
        assert_eq!(r2.cached, 4);
        assert_eq!(r2.groups.len(), 1);

        // 3. MCP context strictly excludes A_SECRET (zero leak in counts or groups!)
        let r_mcp = find_similar_duplicates_ex(&lib, 3, 0, Some(&state_dir), true);
        assert_eq!(r_mcp.scanned, 3);
        assert_eq!(r_mcp.cached, 3);
        assert_eq!(r_mcp.hashed, 0);
        assert_eq!(r_mcp.groups.len(), 1);
        assert_eq!(r_mcp.groups[0].count, 2);
        assert!(!r_mcp.groups[0].ids.iter().any(|id| id == "A_SECRET"));
        let ser = serde_json::to_string(&r_mcp).unwrap();
        assert!(!ser.contains("A_SECRET") && !ser.contains("secret_near"));

        let _ = fs::remove_dir_all(&base);
    }
}
