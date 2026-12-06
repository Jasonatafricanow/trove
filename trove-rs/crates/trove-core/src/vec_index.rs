//! Pure-Rust zero-dependency `mmap` append-only vector engine for 500k+ semantic & face search:
//! - 1-bit sign-quantized binary codes resident in RAM (`dim/8` B/vec -> ~48 MiB @ 500k×768d)
//!   for ARM64 `CNT` Hamming coarse ranking (`< 5ms` @ 500k)
//! - Symmetric INT8 vectors memory-mapped read-only (`int8.bin`, ~0 resident RSS until paged)
//!   for exact cosine fine re-ranking
//! - Crash-safe append-only WAL (`wal.bin` with CRC32) for O(1) incremental upserts/overwrites
//! - Pre-filtered scoped search (zero `NO_MCP` / folder-scope leakage) + Hybrid RRF fusion.

use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::Write;
use std::path::{Path, PathBuf};

const HEADER_MAGIC: &[u8; 8] = b"TRV_VEC1";
const HEADER_VERSION: u32 = 1;
const HEADER_SIZE: usize = 32;
const WAL_REC_MAGIC: &[u8; 4] = b"VWL1";
/// Compact CRC32-protected `OP_DELETE` tombstone WAL record: `magic(4) + uid(8) + crc32(4) = 16 B`.
const WAL_DEL_MAGIC: &[u8; 4] = b"VWD1";
const WAL_DEL_REC_SIZE: usize = 4 + 8 + 4;
const WAL_COMPACT_THRESHOLD: usize = 4096;
/// Maximum item UIDs per FFI `get_vectors_batch` lookup (matches v0.9.5 contract).
pub const MAX_GET_VECTORS_BATCH: usize = 2048;

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VecIndexStats {
    pub dim: usize,
    pub total_slots: usize,
    pub alive_count: usize,
    pub tombstones: usize,
    pub wal_pending: usize,
    pub binary_bytes: usize,
    pub mmap_bytes: usize,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VecSearchHit {
    pub item_uid: u64,
    pub score: f32,
    pub cosine: Option<f32>,
    pub vec_rank: Option<usize>,
    pub fts_rank: Option<usize>,
}

#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VecRecipeTerm {
    pub item_uid: u64,
    pub weight: f32,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VecRecipeSearchResult {
    pub hits: Vec<VecSearchHit>,
    pub missing_uids: Vec<u64>,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VecCluster {
    pub uids: Vec<u64>,
    pub centroid_uid: u64,
    pub avg_score: f32,
}

#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct VecClusterResult {
    pub clusters: Vec<VecCluster>,
    pub unclustered_uids: Vec<u64>,
}

#[derive(Debug, Clone)]
pub struct VecSearchOptions<'a> {
    pub top_k: usize,
    pub coarse_k: usize,
    pub scope_uids: Option<&'a HashSet<u64>>,
    pub fts_ranked: Option<&'a [(u64, usize)]>,
    pub rrf_k: f32,
    pub vec_weight: f32,
    pub fts_weight: f32,
}

impl<'a> Default for VecSearchOptions<'a> {
    fn default() -> Self {
        Self {
            top_k: 50,
            coarse_k: 512,
            scope_uids: None,
            fts_ranked: None,
            rrf_k: 60.0,
            vec_weight: 1.0,
            fts_weight: 1.0,
        }
    }
}

// ============================================================================
// Safe Read-Only Mmap Wrapper (Unix `libc::mmap`, portable fallback elsewhere)
// ============================================================================

struct ReadOnlyMmap {
    #[cfg(unix)]
    ptr: *mut libc::c_void,
    #[cfg(unix)]
    len: usize,
    #[cfg(not(unix))]
    fallback: Vec<u8>,
}

// SAFETY: Mapping is `PROT_READ` immutable backing bytes; `ptr` is valid until `Drop`.
#[cfg(unix)]
unsafe impl Send for ReadOnlyMmap {}
#[cfg(unix)]
unsafe impl Sync for ReadOnlyMmap {}

impl ReadOnlyMmap {
    fn empty() -> Self {
        #[cfg(unix)]
        {
            Self {
                ptr: std::ptr::null_mut(),
                len: 0,
            }
        }
        #[cfg(not(unix))]
        {
            Self {
                fallback: Vec::new(),
            }
        }
    }

    fn map_file(path: &Path, expected_len: usize) -> Result<Self, String> {
        if expected_len == 0 || !path.is_file() {
            return Ok(Self::empty());
        }
        #[cfg(unix)]
        {
            use std::os::unix::io::AsRawFd;
            let file = File::open(path).map_err(|e| format!("open mmap file failed: {e}"))?;
            let meta_len = file
                .metadata()
                .map_err(|e| format!("stat mmap file failed: {e}"))?
                .len() as usize;
            let len = expected_len.min(meta_len);
            if len == 0 {
                return Ok(Self::empty());
            }
            let ptr = unsafe {
                libc::mmap(
                    std::ptr::null_mut(),
                    len,
                    libc::PROT_READ,
                    libc::MAP_SHARED,
                    file.as_raw_fd(),
                    0,
                )
            };
            if ptr == libc::MAP_FAILED {
                return Err(format!(
                    "mmap failed for {}: {}",
                    path.display(),
                    std::io::Error::last_os_error()
                ));
            }
            Ok(Self { ptr, len })
        }
        #[cfg(not(unix))]
        {
            let mut buf = fs::read(path).map_err(|e| format!("read int8 file failed: {e}"))?;
            buf.truncate(expected_len);
            Ok(Self { fallback: buf })
        }
    }

    #[inline]
    fn as_i8_slice(&self) -> &[i8] {
        #[cfg(unix)]
        {
            if self.ptr.is_null() || self.len == 0 {
                &[]
            } else {
                unsafe { std::slice::from_raw_parts(self.ptr as *const i8, self.len) }
            }
        }
        #[cfg(not(unix))]
        {
            unsafe {
                std::slice::from_raw_parts(self.fallback.as_ptr() as *const i8, self.fallback.len())
            }
        }
    }

    #[inline]
    fn len_bytes(&self) -> usize {
        #[cfg(unix)]
        {
            self.len
        }
        #[cfg(not(unix))]
        {
            self.fallback.len()
        }
    }
}

#[cfg(unix)]
impl Drop for ReadOnlyMmap {
    fn drop(&mut self) {
        if !self.ptr.is_null() && self.len > 0 {
            unsafe {
                libc::munmap(self.ptr, self.len);
            }
        }
    }
}

// ============================================================================
// CRC32 + Quantization Helpers
// ============================================================================

#[inline]
fn crc32_ieee(data: &[u8]) -> u32 {
    crc32fast::hash(data)
}

#[inline]
fn normalize_and_quantize(vec_f32: &[f32], words_per_bin: usize, out_bits: &mut [u64], out_i8: &mut [i8]) -> f32 {
    let dim = vec_f32.len();
    let mut norm_sq = 0.0f32;
    for &v in vec_f32 {
        if v.is_finite() {
            norm_sq += v * v;
        }
    }
    let inv_norm = if norm_sq > 1e-12 {
        1.0 / norm_sq.sqrt()
    } else {
        0.0
    };

    for w in out_bits.iter_mut().take(words_per_bin) {
        *w = 0;
    }

    let mut max_abs = 0.0f32;
    for d in 0..dim {
        let v = if vec_f32[d].is_finite() {
            vec_f32[d] * inv_norm
        } else {
            0.0
        };
        let a = v.abs();
        if a > max_abs {
            max_abs = a;
        }
        if v >= 0.0 {
            out_bits[d >> 6] |= 1u64 << (d & 63);
        }
    }

    let scale = if max_abs > 1e-12 {
        max_abs / 127.0
    } else {
        1.0 / 127.0
    };
    let inv_scale = 1.0 / scale;
    for d in 0..dim {
        let v = if vec_f32[d].is_finite() {
            vec_f32[d] * inv_norm
        } else {
            0.0
        };
        out_i8[d] = (v * inv_scale).round().clamp(-127.0, 127.0) as i8;
    }
    scale
}

#[inline]
fn quantize_query(query_f32: &[f32], words_per_bin: usize) -> (Vec<f32>, Vec<u64>) {
    let dim = query_f32.len();
    let mut norm_sq = 0.0f32;
    for &v in query_f32 {
        if v.is_finite() {
            norm_sq += v * v;
        }
    }
    let inv_norm = if norm_sq > 1e-12 {
        1.0 / norm_sq.sqrt()
    } else {
        0.0
    };
    let mut q_norm = vec![0.0f32; dim];
    let mut q_bits = vec![0u64; words_per_bin];
    for d in 0..dim {
        let v = if query_f32[d].is_finite() {
            query_f32[d] * inv_norm
        } else {
            0.0
        };
        q_norm[d] = v;
        if v >= 0.0 {
            q_bits[d >> 6] |= 1u64 << (d & 63);
        }
    }
    (q_norm, q_bits)
}

#[inline]
fn hamming_words(a: &[u64], b: &[u64]) -> u32 {
    let mut dist = 0u32;
    for (&x, &y) in a.iter().zip(b.iter()) {
        dist += (x ^ y).count_ones();
    }
    dist
}

#[inline]
fn dot_f32_i8(q_norm: &[f32], v_i8: &[i8], scale: f32) -> f32 {
    let mut acc0 = 0.0f32;
    let mut acc1 = 0.0f32;
    let mut acc2 = 0.0f32;
    let mut acc3 = 0.0f32;
    let n = q_norm.len().min(v_i8.len());
    let chunks = n / 4;
    for c in 0..chunks {
        let base = c * 4;
        acc0 += q_norm[base] * (v_i8[base] as f32);
        acc1 += q_norm[base + 1] * (v_i8[base + 1] as f32);
        acc2 += q_norm[base + 2] * (v_i8[base + 2] as f32);
        acc3 += q_norm[base + 3] * (v_i8[base + 3] as f32);
    }
    let mut tail = 0.0f32;
    for i in (chunks * 4)..n {
        tail += q_norm[i] * (v_i8[i] as f32);
    }
    ((acc0 + acc1) + (acc2 + acc3) + tail) * scale
}

/// Exact cosine similarity between two symmetric INT8 quantized vectors (scale factors cancel out).
/// Safe against `i32` overflow for all supported dimensions (`dim <= 16_384`, max sum `2.64e8 < i32::MAX`).
#[inline]
fn cosine_i8_i8(a: &[i8], b: &[i8]) -> f32 {
    let n = a.len().min(b.len());
    let mut dot0 = 0i32;
    let mut dot1 = 0i32;
    let mut na0 = 0i32;
    let mut na1 = 0i32;
    let mut nb0 = 0i32;
    let mut nb1 = 0i32;
    let chunks = n / 2;
    for c in 0..chunks {
        let base = c * 2;
        let x0 = a[base] as i32;
        let y0 = b[base] as i32;
        let x1 = a[base + 1] as i32;
        let y1 = b[base + 1] as i32;
        dot0 += x0 * y0;
        dot1 += x1 * y1;
        na0 += x0 * x0;
        na1 += x1 * x1;
        nb0 += y0 * y0;
        nb1 += y1 * y1;
    }
    let mut dot = dot0 + dot1;
    let mut na = na0 + na1;
    let mut nb = nb0 + nb1;
    if (n & 1) != 0 {
        let x = a[n - 1] as i32;
        let y = b[n - 1] as i32;
        dot += x * y;
        na += x * x;
        nb += y * y;
    }
    if na <= 0 || nb <= 0 {
        return 0.0;
    }
    let denom = ((na as f64) * (nb as f64)).sqrt();
    if denom <= 0.0 {
        0.0
    } else {
        ((dot as f64) / denom).clamp(-1.0, 1.0) as f32
    }
}

/// Conservative 1-bit sign-quantized Hamming distance upper bound for cosine `>= threshold`.
/// Uses Charikar's `p = acos(threshold) / pi` plus non-isotropy & 4.5-sigma slack so >99.99% of
/// true near-duplicates pass coarse filtering while >99% of unrelated pairs are pruned in O(1) popcnt.
#[inline]
fn coarse_hamming_limit(dim: usize, threshold: f32) -> u32 {
    let t = threshold.clamp(-1.0, 1.0);
    if t <= 0.0 {
        return dim as u32;
    }
    let p = t.acos() / std::f32::consts::PI;
    let d_f = dim as f32;
    let sigma = (d_f * p * (1.0 - p)).sqrt();
    let limit = (d_f * (p + 0.12) + 4.5 * sigma).ceil();
    (limit as u32).min(dim as u32)
}

#[inline]
fn dsu_find(parent: &mut [usize], mut x: usize) -> usize {
    while parent[x] != x {
        parent[x] = parent[parent[x]];
        x = parent[x];
    }
    x
}

// ============================================================================
// Main VecIndex Engine
// ============================================================================

pub struct VecIndex {
    dir: PathBuf,
    dim: usize,
    words_per_bin: usize,
    /// Number of slots committed in the base mmapped files (`uids.bin` / `bits.bin` / `scales.bin` / `int8.bin`).
    base_slots: usize,
    /// All slot UIDs (`0..base_slots` from base + `base_slots..` from WAL).
    uids: Vec<u64>,
    /// Resident 1-bit binary codes (`total_slots * words_per_bin` u64 words).
    bits: Vec<u64>,
    /// Per-slot INT8 dequantization scale (`total_slots` f32).
    scales: Vec<f32>,
    /// Alive bitmask (1 bit per slot; cleared on overwrite/delete).
    alive_bits: Vec<u64>,
    /// Latest live slot index for each `item_uid`.
    uid_to_slot: HashMap<u64, usize>,
    /// Memory-mapped INT8 matrix for `[0..base_slots]`.
    mmap_int8: ReadOnlyMmap,
    /// Small resident INT8 tail buffer for uncommitted WAL entries `[base_slots..]`.
    wal_int8: Vec<i8>,
    /// Number of uncommitted `OP_DELETE` (`VWD1`) tombstones currently appended to `wal.bin`.
    wal_delete_ops: usize,
}

impl VecIndex {
    pub fn open(index_dir: &Path, dim: usize) -> Result<Self, String> {
        if dim == 0 || dim > 16_384 {
            return Err(format!("invalid vector dimension: {dim}"));
        }
        fs::create_dir_all(index_dir).map_err(|e| format!("create vec index dir failed: {e}"))?;
        let words_per_bin = (dim + 63) / 64;
        let hdr_path = index_dir.join("header.bin");

        let mut header_count: u64 = 0;
        if hdr_path.is_file() {
            let hdr = fs::read(&hdr_path).map_err(|e| format!("read vec header failed: {e}"))?;
            if hdr.len() >= HEADER_SIZE && &hdr[0..8] == HEADER_MAGIC {
                let ver = u32::from_le_bytes([hdr[8], hdr[9], hdr[10], hdr[11]]);
                let file_dim = u32::from_le_bytes([hdr[12], hdr[13], hdr[14], hdr[15]]) as usize;
                let count = u64::from_le_bytes([
                    hdr[20], hdr[21], hdr[22], hdr[23], hdr[24], hdr[25], hdr[26], hdr[27],
                ]);
                if ver != HEADER_VERSION {
                    return Err(format!("unsupported vec index version: {ver}"));
                }
                if file_dim != dim {
                    return Err(format!(
                        "vec index dimension mismatch: disk={file_dim}, requested={dim}"
                    ));
                }
                header_count = count;
            }
        } else {
            write_header_atomic(&hdr_path, dim, words_per_bin, 0)?;
        }

        let mut base_slots = 0usize;
        let mut uids = Vec::new();
        let mut bits = Vec::new();
        let mut scales = Vec::new();

        if header_count > 0 {
            let uid_bytes = fs::read(index_dir.join("uids.bin"))
                .map_err(|e| format!("read uids.bin failed: {e}"))?;
            let bit_bytes = fs::read(index_dir.join("bits.bin"))
                .map_err(|e| format!("read bits.bin failed: {e}"))?;
            let scale_bytes = fs::read(index_dir.join("scales.bin"))
                .map_err(|e| format!("read scales.bin failed: {e}"))?;
            let int8_file_bytes = fs::metadata(index_dir.join("int8.bin"))
                .map(|m| usize::try_from(m.len()).unwrap_or(usize::MAX))
                .unwrap_or(0);

            let word_row_bytes = words_per_bin
                .checked_mul(8)
                .ok_or_else(|| "vec index word row bytes overflow".to_string())?;
            let avail = (uid_bytes.len() / 8)
                .min(bit_bytes.len() / word_row_bytes)
                .min(scale_bytes.len() / 4)
                .min(int8_file_bytes / dim);
            base_slots = usize::try_from(header_count)
                .unwrap_or(usize::MAX)
                .min(avail);

            let bit_cap = base_slots
                .checked_mul(words_per_bin)
                .ok_or_else(|| "vec index bit capacity overflow".to_string())?;
            let uid_end = base_slots
                .checked_mul(8)
                .ok_or_else(|| "vec index uid byte length overflow".to_string())?;
            let bit_end = base_slots
                .checked_mul(word_row_bytes)
                .ok_or_else(|| "vec index bit byte length overflow".to_string())?;
            let scale_end = base_slots
                .checked_mul(4)
                .ok_or_else(|| "vec index scale byte length overflow".to_string())?;

            uids.reserve_exact(base_slots);
            bits.reserve_exact(bit_cap);
            scales.reserve_exact(base_slots);

            for ch in uid_bytes[..uid_end].chunks_exact(8) {
                uids.push(u64::from_le_bytes([
                    ch[0], ch[1], ch[2], ch[3], ch[4], ch[5], ch[6], ch[7],
                ]));
            }
            for ch in bit_bytes[..bit_end].chunks_exact(8) {
                bits.push(u64::from_le_bytes([
                    ch[0], ch[1], ch[2], ch[3], ch[4], ch[5], ch[6], ch[7],
                ]));
            }
            for ch in scale_bytes[..scale_end].chunks_exact(4) {
                scales.push(f32::from_le_bytes([ch[0], ch[1], ch[2], ch[3]]));
            }
        }

        let expected_int8_bytes = base_slots
            .checked_mul(dim)
            .ok_or_else(|| "vec index int8 byte length overflow".to_string())?;
        let mmap_int8 = ReadOnlyMmap::map_file(&index_dir.join("int8.bin"), expected_int8_bytes)?;
        if base_slots > 0 && mmap_int8.len_bytes() < expected_int8_bytes {
            base_slots = mmap_int8.len_bytes() / dim;
            uids.truncate(base_slots);
            bits.truncate(base_slots.saturating_mul(words_per_bin));
            scales.truncate(base_slots);
        }

        let mut idx = Self {
            dir: index_dir.to_path_buf(),
            dim,
            words_per_bin,
            base_slots,
            uids,
            bits,
            scales,
            alive_bits: Vec::new(),
            uid_to_slot: HashMap::with_capacity(base_slots),
            mmap_int8,
            wal_int8: Vec::new(),
            wal_delete_ops: 0,
        };

        // Rebuild alive_bits & uid_to_slot from base slots
        idx.ensure_alive_capacity(base_slots);
        for slot in 0..base_slots {
            let uid = idx.uids[slot];
            if let Some(prev) = idx.uid_to_slot.insert(uid, slot) {
                idx.set_alive(prev, false);
            }
            idx.set_alive(slot, true);
        }

        // Replay incremental crash-safe WAL (`wal.bin`)
        idx.replay_wal()?;
        Ok(idx)
    }

    #[inline]
    pub fn dim(&self) -> usize {
        self.dim
    }

    /// Read-only lookup of a stored vector (dequantized from INT8 back to L2-normalized `f32`),
    /// useful for similar-item search in `trove-mcp` and Swift `SemanticSearchEngine` without
    /// duplicating vector storage.
    pub fn get_vector_f32(&self, item_uid: u64) -> Option<Vec<f32>> {
        let &slot = self.uid_to_slot.get(&item_uid)?;
        if !self.is_alive(slot) {
            return None;
        }
        let scale = self.scales[slot];
        let row = self.int8_row(slot);
        Some(row.iter().map(|&q| (q as f32) * scale).collect())
    }

    /// Alias of [`Self::get_vector_f32`] dequantizing stored INT8 + scale from mmap/WAL for an alive UID.
    #[inline]
    pub fn get_vector(&self, item_uid: u64) -> Option<Vec<f32>> {
        self.get_vector_f32(item_uid)
    }

    /// Batch dequantized vector lookup for multiple alive `item_uids` (preserving first-seen order
    /// and deduplicating repeated UIDs; missing or tombstoned UIDs are omitted).
    pub fn get_vectors_batch(&self, item_uids: &[u64]) -> Vec<(u64, Vec<f32>)> {
        if item_uids.is_empty() {
            return Vec::new();
        }
        let mut seen = HashSet::with_capacity(item_uids.len());
        let mut out = Vec::with_capacity(item_uids.len());
        for &uid in item_uids {
            if !seen.insert(uid) {
                continue;
            }
            if let Some(vec) = self.get_vector_f32(uid) {
                out.push((uid, vec));
            }
        }
        out
    }

    /// Positive/negative visual recipe search (`Σ w_i · v_i + text_weight · query_vec`) and
    /// moodboard centroid retrieval.
    ///
    /// - Dequantizes each alive term vector to exact unit length in `f64`, scales by `weight`,
    ///   and optionally overlays L2-normalized `text_vec_f32 * text_weight`.
    /// - Missing/tombstoned term UIDs are reported in `missing_uids` (deduplicated, first-seen order).
    /// - If the resulting composite vector has near-zero norm (e.g. cancelled `A - A`, all missing,
    ///   or zero stored vectors), returns empty `hits` cleanly without NaN or bogus cosine=0 matches.
    /// - When `exclude_term_uids` is `true`, all input term UIDs are excluded from both vector
    ///   coarse/fine ranking and lexical RRF fusion with zero extra full-index allocations.
    pub fn recipe_search(
        &self,
        terms: &[VecRecipeTerm],
        text_vec_f32: Option<&[f32]>,
        text_weight: f32,
        exclude_term_uids: bool,
        opts: &VecSearchOptions<'_>,
    ) -> Result<VecRecipeSearchResult, String> {
        if let Some(tv) = text_vec_f32 {
            if tv.len() != self.dim {
                return Err(format!(
                    "query dim {} does not match index dim {}",
                    tv.len(),
                    self.dim
                ));
            }
        }

        let mut acc = vec![0.0f64; self.dim];
        let mut missing_uids = Vec::new();
        let mut missing_seen: HashSet<u64> = HashSet::new();
        let mut excluded_uids: HashSet<u64> = if exclude_term_uids {
            HashSet::with_capacity(terms.len())
        } else {
            HashSet::new()
        };

        for term in terms {
            if exclude_term_uids {
                excluded_uids.insert(term.item_uid);
            }
            let Some(&slot) = self
                .uid_to_slot
                .get(&term.item_uid)
                .filter(|&&s| self.is_alive(s))
            else {
                if missing_seen.insert(term.item_uid) {
                    missing_uids.push(term.item_uid);
                }
                continue;
            };
            if !term.weight.is_finite() || term.weight == 0.0 {
                continue;
            }
            let row = self.int8_row(slot);
            let mut norm_sq_i64 = 0i64;
            for &q in row {
                let qi = q as i64;
                norm_sq_i64 += qi * qi;
            }
            if norm_sq_i64 <= 0 {
                continue;
            }
            let factor = (term.weight as f64) / (norm_sq_i64 as f64).sqrt();
            for (a, &q) in acc.iter_mut().zip(row.iter()) {
                *a += (q as f64) * factor;
            }
        }

        if let Some(tv) = text_vec_f32 {
            if text_weight.is_finite() && text_weight != 0.0 {
                let mut norm_sq = 0.0f64;
                for &v in tv {
                    if v.is_finite() {
                        let vf = v as f64;
                        norm_sq += vf * vf;
                    }
                }
                if norm_sq > 1e-12 {
                    let factor = (text_weight as f64) / norm_sq.sqrt();
                    for (a, &v) in acc.iter_mut().zip(tv.iter()) {
                        if v.is_finite() {
                            *a += (v as f64) * factor;
                        }
                    }
                }
            }
        }

        let comp_norm_sq: f64 = acc.iter().map(|&x| x * x).sum();
        if !comp_norm_sq.is_finite() || comp_norm_sq <= 1e-12 {
            return Ok(VecRecipeSearchResult {
                hits: Vec::new(),
                missing_uids,
            });
        }

        let inv_norm = 1.0 / comp_norm_sq.sqrt();
        let composite: Vec<f32> = acc.iter().map(|&x| (x * inv_norm) as f32).collect();
        let exclude_ref = if excluded_uids.is_empty() {
            None
        } else {
            Some(&excluded_uids)
        };
        let hits = self.search_scoped_rrf_inner(&composite, opts, exclude_ref)?;
        Ok(VecRecipeSearchResult { hits, missing_uids })
    }

    /// Deterministic greedy cohesion clustering of a subset of `item_uids` (e.g. Moodboard cards)
    /// into semantic clusters (`len >= 2`) with medoid `centroid_uid` and average pairwise cosine.
    ///
    /// Invariants:
    /// - 100% permutation-invariant: shuffling `item_uids` produces identical `clusters` & `unclustered_uids`.
    /// - Exact disjoint partition: every unique input UID appears in either one cluster or `unclustered_uids`.
    /// - Missing, tombstoned, zero-norm, singleton, and `max_clusters`-overflow UIDs land in `unclustered_uids`.
    /// - Resistant to single-linkage bridge chaining via density-ordered medoid neighborhood extraction.
    pub fn cluster_uids(
        &self,
        item_uids: &[u64],
        threshold: f32,
        max_clusters: usize,
    ) -> VecClusterResult {
        if item_uids.is_empty() {
            return VecClusterResult {
                clusters: Vec::new(),
                unclustered_uids: Vec::new(),
            };
        }
        let mut unique_uids: Vec<u64> = item_uids.to_vec();
        unique_uids.sort_unstable();
        unique_uids.dedup();
        if max_clusters == 0 || unique_uids.len() < 2 {
            return VecClusterResult {
                clusters: Vec::new(),
                unclustered_uids: unique_uids,
            };
        }
        let thresh = if threshold.is_finite() {
            threshold.clamp(0.0, 1.0)
        } else {
            0.72
        };

        let mut active_uids: Vec<u64> = Vec::with_capacity(unique_uids.len());
        let mut active_slots: Vec<usize> = Vec::with_capacity(unique_uids.len());
        let mut unclustered: Vec<u64> = Vec::new();

        for uid in unique_uids {
            let Some(&slot) = self.uid_to_slot.get(&uid) else {
                unclustered.push(uid);
                continue;
            };
            if !self.is_alive(slot) {
                unclustered.push(uid);
                continue;
            }
            let row = self.int8_row(slot);
            if !row.iter().any(|&q| q != 0) {
                unclustered.push(uid);
                continue;
            }
            active_uids.push(uid);
            active_slots.push(slot);
        }

        let m = active_slots.len();
        if m < 2 {
            unclustered.extend(active_uids);
            unclustered.sort_unstable();
            return VecClusterResult {
                clusters: Vec::new(),
                unclustered_uids: unclustered,
            };
        }

        // Pairwise exact INT8 cosine graph (`cos >= thresh`), with optional 1-bit Hamming prefilter for m > 1024.
        let use_hamming = m > 1024;
        let wpb = self.words_per_bin;
        let max_hamming = coarse_hamming_limit(self.dim, thresh);
        let mut active_bits: Vec<u64> = Vec::new();
        let mut is_skewed: Vec<bool> = Vec::new();
        if use_hamming {
            active_bits.reserve_exact(m * wpb);
            is_skewed.reserve_exact(m);
            let skew_lo = (self.dim * 15) / 100;
            let skew_hi = (self.dim * 85) / 100;
            for &slot in &active_slots {
                let b_slice = &self.bits[slot * wpb..(slot + 1) * wpb];
                active_bits.extend_from_slice(b_slice);
                let ones: usize = b_slice.iter().map(|w| w.count_ones() as usize).sum();
                is_skewed.push(ones < skew_lo || ones > skew_hi);
            }
        }

        let scan_row = |i: usize| -> Vec<(usize, usize, f32)> {
            let row_i = self.int8_row(active_slots[i]);
            let mut local = Vec::new();
            for j in (i + 1)..m {
                if use_hamming && !is_skewed[i] && !is_skewed[j] {
                    let bi = &active_bits[i * wpb..(i + 1) * wpb];
                    let bj = &active_bits[j * wpb..(j + 1) * wpb];
                    if hamming_words(bi, bj) > max_hamming {
                        continue;
                    }
                }
                let cos = cosine_i8_i8(row_i, self.int8_row(active_slots[j]));
                if cos >= thresh {
                    local.push((i, j, cos));
                }
            }
            local
        };

        let mut edges: Vec<(usize, usize, f32)> = if m >= 128 {
            (0..m).into_par_iter().flat_map(scan_row).collect()
        } else {
            (0..m).flat_map(scan_row).collect()
        };

        let mut adj: Vec<Vec<usize>> = vec![Vec::new(); m];
        for &(i, j, _cos) in &edges {
            adj[i].push(j);
            adj[j].push(i);
        }

        // Order candidate seed edges by descending cosine similarity, tie-breaking canonically by (i, j)
        // (`active_uids` is strictly sorted ascending, guaranteeing 100% permutation invariance).
        edges.sort_by(|a, b| {
            if (a.2 - b.2).abs() <= 1e-9 {
                a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1))
            } else {
                b.2.total_cmp(&a.2)
            }
        });

        // Strongest-edge-seeded average-linkage greedy clustering:
        // Every added member must maintain `avg_cos(candidate, cluster) >= thresh`, which mathematically
        // guarantees cohesive clusters (`avg_score >= thresh`) and prevents bridge-node chaining.
        let mut assigned = vec![false; m];
        let mut raw_clusters: Vec<VecCluster> = Vec::new();
        let mut in_candidates = vec![false; m];
        let mut cand_sum = vec![0.0f64; m];
        let mut candidates: Vec<usize> = Vec::new();

        for &(seed_a, seed_b, _seed_cos) in &edges {
            if assigned[seed_a] || assigned[seed_b] {
                continue;
            }
            assigned[seed_a] = true;
            assigned[seed_b] = true;
            let mut members: Vec<usize> = vec![seed_a, seed_b];

            candidates.clear();
            let row_a = self.int8_row(active_slots[seed_a]);
            let row_b = self.int8_row(active_slots[seed_b]);
            for &nbr in adj[seed_a].iter().chain(adj[seed_b].iter()) {
                if assigned[nbr] || in_candidates[nbr] {
                    continue;
                }
                in_candidates[nbr] = true;
                let row_n = self.int8_row(active_slots[nbr]);
                cand_sum[nbr] = (cosine_i8_i8(row_n, row_a) as f64)
                    + (cosine_i8_i8(row_n, row_b) as f64);
                candidates.push(nbr);
            }

            loop {
                let cluster_len = members.len() as f64;
                let mut best_cand: Option<(usize, f64)> = None;
                for &c in &candidates {
                    if assigned[c] {
                        continue;
                    }
                    let avg = cand_sum[c] / cluster_len;
                    if avg + 1e-9 < (thresh as f64) {
                        continue;
                    }
                    let is_better = match best_cand {
                        None => true,
                        Some((bi, bavg)) => {
                            avg > bavg + 1e-9
                                || ((avg - bavg).abs() <= 1e-9 && active_uids[c] < active_uids[bi])
                        }
                    };
                    if is_better {
                        best_cand = Some((c, avg));
                    }
                }

                let Some((next_member, _)) = best_cand else {
                    break;
                };

                assigned[next_member] = true;
                let row_new = self.int8_row(active_slots[next_member]);
                // Update existing unassigned candidates incrementally with the new member.
                for &c in &candidates {
                    if !assigned[c] {
                        cand_sum[c] +=
                            cosine_i8_i8(self.int8_row(active_slots[c]), row_new) as f64;
                    }
                }
                members.push(next_member);
                // Add any newly reachable unassigned neighbors of `next_member`.
                for &nbr in &adj[next_member] {
                    if assigned[nbr] || in_candidates[nbr] {
                        continue;
                    }
                    in_candidates[nbr] = true;
                    let row_n = self.int8_row(active_slots[nbr]);
                    let mut s = 0.0f64;
                    for &mem in &members {
                        s += cosine_i8_i8(row_n, self.int8_row(active_slots[mem])) as f64;
                    }
                    cand_sum[nbr] = s;
                    candidates.push(nbr);
                }
            }

            for &c in &candidates {
                in_candidates[c] = false;
                cand_sum[c] = 0.0;
            }

            let k = members.len();
            let mut sum_per_member = vec![0.0f64; k];
            let mut total_pair_cos = 0.0f64;
            let mut pair_count = 0usize;
            for a in 0..k {
                let ra = self.int8_row(active_slots[members[a]]);
                for b in (a + 1)..k {
                    let rb = self.int8_row(active_slots[members[b]]);
                    let c = cosine_i8_i8(ra, rb).clamp(-1.0, 1.0) as f64;
                    sum_per_member[a] += c;
                    sum_per_member[b] += c;
                    total_pair_cos += c;
                    pair_count += 1;
                }
            }
            let denom = (k - 1) as f64;
            let mut scored_members: Vec<(u64, f64)> = members
                .iter()
                .enumerate()
                .map(|(pos, &idx)| (active_uids[idx], sum_per_member[pos] / denom))
                .collect();
            scored_members.sort_by(|a, b| {
                if (a.1 - b.1).abs() <= 1e-9 {
                    a.0.cmp(&b.0)
                } else {
                    b.1.total_cmp(&a.1)
                }
            });

            let uids_out: Vec<u64> = scored_members.iter().map(|&(u, _)| u).collect();
            let centroid_uid = uids_out[0];
            let avg_score = if pair_count > 0 {
                (total_pair_cos / (pair_count as f64)) as f32
            } else {
                0.0
            };
            raw_clusters.push(VecCluster {
                uids: uids_out,
                centroid_uid,
                avg_score,
            });
        }

        for i in 0..m {
            if !assigned[i] {
                unclustered.push(active_uids[i]);
            }
        }

        raw_clusters.sort_by(|a, b| {
            b.uids
                .len()
                .cmp(&a.uids.len())
                .then_with(|| b.avg_score.total_cmp(&a.avg_score))
                .then_with(|| a.centroid_uid.cmp(&b.centroid_uid))
        });

        if raw_clusters.len() > max_clusters {
            for dropped in raw_clusters.drain(max_clusters..) {
                unclustered.extend(dropped.uids);
            }
        }
        unclustered.sort_unstable();

        VecClusterResult {
            clusters: raw_clusters,
            unclustered_uids: unclustered,
        }
    }

    /// Find semantically near-duplicate clusters directly over the quantized mmap/WAL vector store
    /// using 1-bit Hamming coarse prefiltering + exact INT8 cosine similarity + Union-Find clustering.
    ///
    /// Returns up to `max_groups` clusters sorted by average pairwise cosine descending; each cluster
    /// contains `(item_uid, member_avg_cosine)` pairs sorted by descending centrality.
    /// Memory is strictly O(N) (zero N×N matrix allocation), safe and fast on 50k+ libraries.
    pub fn find_near_duplicates(
        &self,
        threshold: f32,
        max_groups: usize,
        allowed_uids: Option<&HashSet<u64>>,
    ) -> Vec<Vec<(u64, f32)>> {
        const MAX_EDGES_PER_NODE: usize = 32;
        const MAX_GROUP_SIZE: usize = 64;
        const EXACT_ALL_PAIRS_CAP: usize = 65_536;

        if max_groups == 0 || self.uid_to_slot.len() < 2 {
            return Vec::new();
        }
        if let Some(allowed) = allowed_uids {
            if allowed.len() < 2 {
                return Vec::new();
            }
        }

        let thresh = threshold.clamp(0.0, 1.0);
        let wpb = self.words_per_bin;
        let expected_n = match allowed_uids {
            Some(a) => a.len().min(self.uid_to_slot.len()),
            None => self.uid_to_slot.len(),
        };

        // Pack alive (and optionally scoped) slots into cache-friendly contiguous arrays.
        let mut active_slots: Vec<usize> = Vec::with_capacity(expected_n);
        for slot in 0..self.uids.len() {
            if !self.is_alive(slot) {
                continue;
            }
            if let Some(allowed) = allowed_uids {
                if !allowed.contains(&self.uids[slot]) {
                    continue;
                }
            }
            active_slots.push(slot);
        }
        let n = active_slots.len();
        if n < 2 {
            return Vec::new();
        }

        let mut active_bits: Vec<u64> = Vec::with_capacity(n * wpb);
        let mut is_skewed: Vec<bool> = Vec::with_capacity(n);
        let skew_lo = (self.dim * 15) / 100;
        let skew_hi = (self.dim * 85) / 100;
        for &slot in &active_slots {
            let b_slice = &self.bits[slot * wpb..(slot + 1) * wpb];
            active_bits.extend_from_slice(b_slice);
            let ones: usize = b_slice.iter().map(|w| w.count_ones() as usize).sum();
            is_skewed.push(ones < skew_lo || ones > skew_hi);
        }

        let max_hamming = coarse_hamming_limit(self.dim, thresh);

        // Stage 1 + 2: 1-bit Hamming coarse prefilter -> exact INT8 cosine verification.
        let mut edges: Vec<(usize, usize, f32)> = if n <= EXACT_ALL_PAIRS_CAP {
            let scan_row = |i: usize| -> Vec<(usize, usize, f32)> {
                let bits_i = &active_bits[i * wpb..(i + 1) * wpb];
                let skewed_i = is_skewed[i];
                let mut row_i_cache: Option<&[i8]> = None;
                let mut local: Vec<(usize, f32)> = Vec::new();

                for j in (i + 1)..n {
                    if !skewed_i && !is_skewed[j] {
                        let bits_j = &active_bits[j * wpb..(j + 1) * wpb];
                        if hamming_words(bits_i, bits_j) > max_hamming {
                            continue;
                        }
                    }
                    let row_i = *row_i_cache.get_or_insert_with(|| self.int8_row(active_slots[i]));
                    let row_j = self.int8_row(active_slots[j]);
                    let cos = cosine_i8_i8(row_i, row_j);
                    if cos >= thresh {
                        local.push((j, cos));
                        if local.len() >= MAX_EDGES_PER_NODE * 2 {
                            local.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
                            local.truncate(MAX_EDGES_PER_NODE);
                        }
                    }
                }
                if local.len() > MAX_EDGES_PER_NODE {
                    local.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
                    local.truncate(MAX_EDGES_PER_NODE);
                }
                local.into_iter().map(|(j, cos)| (i, j, cos)).collect()
            };

            if n >= 256 {
                (0..n).into_par_iter().flat_map(scan_row).collect()
            } else {
                (0..n).flat_map(scan_row).collect()
            }
        } else {
            // Multi-table bit-projection LSH for huge libraries (> 65k..500k+) so runtime & RAM stay O(N).
            let bits_per_key: usize = if thresh >= 0.90 { 10 } else { 8 };
            let num_tables: usize = 24;
            let num_buckets = 1usize << bits_per_key;
            let dim = self.dim;

            (0..num_tables)
                .into_par_iter()
                .flat_map(|tbl| {
                    let mut bit_pos = Vec::with_capacity(bits_per_key);
                    let mut seed = (tbl as u64).wrapping_add(1).wrapping_mul(0x9E37_79B9_7F4A_7C15);
                    for _ in 0..bits_per_key {
                        seed ^= seed >> 30;
                        seed = seed.wrapping_mul(0xBF58_476D_1CE4_E5B9);
                        seed ^= seed >> 27;
                        seed = seed.wrapping_mul(0x94D0_49BB_1331_11EB);
                        seed ^= seed >> 31;
                        bit_pos.push((seed as usize) % dim);
                    }

                    let mut buckets: Vec<Vec<usize>> = vec![Vec::new(); num_buckets];
                    for i in 0..n {
                        let bits_i = &active_bits[i * wpb..(i + 1) * wpb];
                        let mut key = 0usize;
                        for (b_idx, &pos) in bit_pos.iter().enumerate() {
                            if ((bits_i[pos >> 6] >> (pos & 63)) & 1) != 0 {
                                key |= 1usize << b_idx;
                            }
                        }
                        buckets[key].push(i);
                    }

                    let mut tbl_edges: Vec<(usize, usize, f32)> = Vec::new();
                    for bucket in buckets {
                        let blen = bucket.len();
                        if blen < 2 {
                            continue;
                        }
                        // Guard degenerate buckets while keeping full scan on normal buckets
                        let stride_cap = if blen > 1024 { 256 } else { blen };
                        for a_pos in 0..blen {
                            let i = bucket[a_pos];
                            let bits_i = &active_bits[i * wpb..(i + 1) * wpb];
                            let skewed_i = is_skewed[i];
                            let mut row_i_cache: Option<&[i8]> = None;
                            let mut hits_for_i = 0usize;
                            let end_pos = (a_pos + 1 + stride_cap).min(blen);
                            for &j in &bucket[(a_pos + 1)..end_pos] {
                                if !skewed_i && !is_skewed[j] {
                                    let bits_j = &active_bits[j * wpb..(j + 1) * wpb];
                                    if hamming_words(bits_i, bits_j) > max_hamming {
                                        continue;
                                    }
                                }
                                let row_i =
                                    *row_i_cache.get_or_insert_with(|| self.int8_row(active_slots[i]));
                                let row_j = self.int8_row(active_slots[j]);
                                let cos = cosine_i8_i8(row_i, row_j);
                                if cos >= thresh {
                                    let (u, v) = if i < j { (i, j) } else { (j, i) };
                                    tbl_edges.push((u, v, cos));
                                    hits_for_i += 1;
                                    if hits_for_i >= MAX_EDGES_PER_NODE {
                                        break;
                                    }
                                }
                            }
                        }
                    }
                    tbl_edges
                })
                .collect()
        };

        if edges.is_empty() {
            return Vec::new();
        }

        // Stage 3: Union-Find clustering ordered by strongest cosine edges first.
        edges.sort_by(|a, b| {
            b.2.total_cmp(&a.2)
                .then_with(|| a.0.cmp(&b.0))
                .then_with(|| a.1.cmp(&b.1))
        });

        let mut parent: Vec<usize> = (0..n).collect();
        let mut comp_size: Vec<usize> = vec![1; n];
        for &(i, j, _cos) in &edges {
            let ra = dsu_find(&mut parent, i);
            let rb = dsu_find(&mut parent, j);
            if ra != rb && comp_size[ra] + comp_size[rb] <= MAX_GROUP_SIZE {
                if comp_size[ra] >= comp_size[rb] {
                    parent[rb] = ra;
                    comp_size[ra] += comp_size[rb];
                } else {
                    parent[ra] = rb;
                    comp_size[rb] += comp_size[ra];
                }
            }
        }

        let mut comp_members: HashMap<usize, Vec<usize>> = HashMap::new();
        for i in 0..n {
            let root = dsu_find(&mut parent, i);
            if comp_size[root] >= 2 {
                comp_members.entry(root).or_default().push(i);
            }
        }

        // Compute exact member & group pairwise cosine statistics and rank clusters.
        let mut scored_groups: Vec<(f32, Vec<(u64, f32)>)> = Vec::with_capacity(comp_members.len());
        for (_, members) in comp_members {
            let m = members.len();
            if m < 2 {
                continue;
            }
            let mut sum_per_member = vec![0.0f64; m];
            let mut total_pair_cos = 0.0f64;
            let mut pair_count = 0usize;
            for a in 0..m {
                let row_a = self.int8_row(active_slots[members[a]]);
                for b in (a + 1)..m {
                    let row_b = self.int8_row(active_slots[members[b]]);
                    let c = cosine_i8_i8(row_a, row_b).clamp(0.0, 1.0) as f64;
                    sum_per_member[a] += c;
                    sum_per_member[b] += c;
                    total_pair_cos += c;
                    pair_count += 1;
                }
            }
            let denom = (m - 1) as f64;
            let mut group: Vec<(u64, f32)> = Vec::with_capacity(m);
            for (k, &idx) in members.iter().enumerate() {
                let uid = self.uids[active_slots[idx]];
                let member_score = (sum_per_member[k] / denom) as f32;
                group.push((uid, member_score));
            }
            group.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));
            let avg_group = if pair_count > 0 {
                (total_pair_cos / (pair_count as f64)) as f32
            } else {
                0.0
            };
            scored_groups.push((avg_group, group));
        }

        scored_groups.sort_by(|a, b| {
            b.0.total_cmp(&a.0)
                .then_with(|| b.1.len().cmp(&a.1.len()))
                .then_with(|| a.1[0].0.cmp(&b.1[0].0))
        });
        scored_groups.truncate(max_groups);
        scored_groups.into_iter().map(|(_, g)| g).collect()
    }

    /// Tombstone (mark deleted) existing `item_uid` entries in O(K) and durably append
    /// CRC32-protected `OP_DELETE` (`VWD1`) tombstone records to `wal.bin` so deletions
    /// survive crashes/restarts prior to `compact()`.
    pub fn remove_batch(&mut self, item_uids: &[u64]) -> usize {
        let mut removed_uids: Vec<u64> = Vec::new();
        for &uid in item_uids {
            if let Some(slot) = self.uid_to_slot.remove(&uid) {
                self.set_alive(slot, false);
                removed_uids.push(uid);
            }
        }
        let removed = removed_uids.len();
        if removed == 0 {
            return 0;
        }

        let mut wal_buf = Vec::with_capacity(removed * WAL_DEL_REC_SIZE);
        for uid in &removed_uids {
            let rec_start = wal_buf.len();
            wal_buf.extend_from_slice(WAL_DEL_MAGIC);
            wal_buf.extend_from_slice(&uid.to_le_bytes());
            let crc = crc32_ieee(&wal_buf[rec_start..]);
            wal_buf.extend_from_slice(&crc.to_le_bytes());
        }

        let wal_path = self.dir.join("wal.bin");
        if let Ok(mut f) = OpenOptions::new().create(true).append(true).open(&wal_path) {
            if f.write_all(&wal_buf).is_ok() {
                let _ = f.sync_data();
            }
        }
        self.wal_delete_ops += removed;

        let wal_pending = self.uids.len().saturating_sub(self.base_slots) + self.wal_delete_ops;
        if wal_pending >= WAL_COMPACT_THRESHOLD {
            let _ = self.compact();
        }
        removed
    }

    #[inline]
    fn ensure_alive_capacity(&mut self, slots: usize) {
        let need_words = (slots + 63) / 64;
        if self.alive_bits.len() < need_words {
            self.alive_bits.resize(need_words, 0);
        }
    }

    #[inline]
    fn set_alive(&mut self, slot: usize, alive: bool) {
        let w = slot >> 6;
        let mask = 1u64 << (slot & 63);
        if alive {
            self.alive_bits[w] |= mask;
        } else {
            self.alive_bits[w] &= !mask;
        }
    }

    #[inline]
    fn is_alive(&self, slot: usize) -> bool {
        let w = slot >> 6;
        let mask = 1u64 << (slot & 63);
        (self.alive_bits[w] & mask) != 0
    }

    #[inline]
    fn int8_row(&self, slot: usize) -> &[i8] {
        if slot < self.base_slots {
            let off = slot * self.dim;
            &self.mmap_int8.as_i8_slice()[off..off + self.dim]
        } else {
            let rel = (slot - self.base_slots) * self.dim;
            &self.wal_int8[rel..rel + self.dim]
        }
    }

    fn wal_record_size(&self) -> usize {
        4 + 8 + 4 + (self.words_per_bin * 8) + self.dim + 4
    }

    fn replay_wal(&mut self) -> Result<(), String> {
        let wal_path = self.dir.join("wal.bin");
        if !wal_path.is_file() {
            return Ok(());
        }
        let data = fs::read(&wal_path).map_err(|e| format!("read wal.bin failed: {e}"))?;
        let rec_sz = self.wal_record_size();
        let mut pos = 0usize;
        while pos + 4 <= data.len() {
            let magic = &data[pos..pos + 4];
            if magic == WAL_REC_MAGIC {
                if pos + rec_sz > data.len() {
                    break; // torn tail upsert record -> stop cleanly
                }
                let rec = &data[pos..pos + rec_sz];
                let stored_crc = u32::from_le_bytes([
                    rec[rec_sz - 4],
                    rec[rec_sz - 3],
                    rec[rec_sz - 2],
                    rec[rec_sz - 1],
                ]);
                if crc32_ieee(&rec[..rec_sz - 4]) != stored_crc {
                    break; // torn write -> safely ignore incomplete tail
                }
                let uid = u64::from_le_bytes([
                    rec[4], rec[5], rec[6], rec[7], rec[8], rec[9], rec[10], rec[11],
                ]);
                let scale = f32::from_le_bytes([rec[12], rec[13], rec[14], rec[15]]);
                let bits_start = 16usize;
                let bits_end = bits_start + self.words_per_bin * 8;
                let i8_end = bits_end + self.dim;

                let slot = self.uids.len();
                self.uids.push(uid);
                self.scales.push(scale);
                for ch in rec[bits_start..bits_end].chunks_exact(8) {
                    self.bits.push(u64::from_le_bytes([
                        ch[0], ch[1], ch[2], ch[3], ch[4], ch[5], ch[6], ch[7],
                    ]));
                }
                for &b in &rec[bits_end..i8_end] {
                    self.wal_int8.push(b as i8);
                }
                self.ensure_alive_capacity(slot + 1);
                if let Some(prev) = self.uid_to_slot.insert(uid, slot) {
                    self.set_alive(prev, false);
                }
                self.set_alive(slot, true);
                pos += rec_sz;
            } else if magic == WAL_DEL_MAGIC {
                if pos + WAL_DEL_REC_SIZE > data.len() {
                    break; // torn tail delete tombstone -> stop cleanly
                }
                let rec = &data[pos..pos + WAL_DEL_REC_SIZE];
                let stored_crc = u32::from_le_bytes([rec[12], rec[13], rec[14], rec[15]]);
                if crc32_ieee(&rec[..12]) != stored_crc {
                    break; // torn write -> safely ignore incomplete tail
                }
                let uid = u64::from_le_bytes([
                    rec[4], rec[5], rec[6], rec[7], rec[8], rec[9], rec[10], rec[11],
                ]);
                if let Some(slot) = self.uid_to_slot.remove(&uid) {
                    self.set_alive(slot, false);
                }
                self.wal_delete_ops += 1;
                pos += WAL_DEL_REC_SIZE;
            } else {
                break; // unknown/corrupt tail magic -> stop cleanly
            }
        }
        Ok(())
    }

    /// Append/upsert a batch of `(item_uid, f32 vector)` pairs crash-safely via `wal.bin`.
    /// Existing `item_uid` entries are atomically superseded (previous slot tombstoned).
    pub fn upsert_batch(&mut self, item_uids: &[u64], vectors_f32: &[f32]) -> Result<usize, String> {
        let count = item_uids.len();
        if count == 0 {
            return Ok(0);
        }
        let expected_floats = count
            .checked_mul(self.dim)
            .ok_or_else(|| "vector batch size overflow".to_string())?;
        if vectors_f32.len() < expected_floats {
            return Err(format!(
                "vectors_f32 length {} < count*dim {}",
                vectors_f32.len(),
                expected_floats
            ));
        }

        let rec_sz = self.wal_record_size();
        let mut wal_buf = Vec::with_capacity(count * rec_sz);
        let mut tmp_bits = vec![0u64; self.words_per_bin];
        let mut tmp_i8 = vec![0i8; self.dim];

        self.uids.reserve(count);
        self.bits.reserve(count * self.words_per_bin);
        self.scales.reserve(count);
        self.wal_int8.reserve(count * self.dim);
        self.ensure_alive_capacity(self.uids.len() + count);

        for i in 0..count {
            let uid = item_uids[i];
            let v = &vectors_f32[i * self.dim..(i + 1) * self.dim];
            let scale = normalize_and_quantize(v, self.words_per_bin, &mut tmp_bits, &mut tmp_i8);

            let rec_start = wal_buf.len();
            wal_buf.extend_from_slice(WAL_REC_MAGIC);
            wal_buf.extend_from_slice(&uid.to_le_bytes());
            wal_buf.extend_from_slice(&scale.to_le_bytes());
            for &w in &tmp_bits {
                wal_buf.extend_from_slice(&w.to_le_bytes());
            }
            for &q in &tmp_i8 {
                wal_buf.push(q as u8);
            }
            let crc = crc32_ieee(&wal_buf[rec_start..]);
            wal_buf.extend_from_slice(&crc.to_le_bytes());

            let slot = self.uids.len();
            self.uids.push(uid);
            self.bits.extend_from_slice(&tmp_bits);
            self.scales.push(scale);
            self.wal_int8.extend_from_slice(&tmp_i8);
            if let Some(prev) = self.uid_to_slot.insert(uid, slot) {
                self.set_alive(prev, false);
            }
            self.set_alive(slot, true);
        }

        // Persist WAL append
        let wal_path = self.dir.join("wal.bin");
        let mut f = OpenOptions::new()
            .create(true)
            .append(true)
            .open(&wal_path)
            .map_err(|e| format!("open wal.bin failed: {e}"))?;
        f.write_all(&wal_buf)
            .map_err(|e| format!("write wal.bin failed: {e}"))?;
        let _ = f.sync_data();
        drop(f);

        let wal_pending = self.uids.len().saturating_sub(self.base_slots) + self.wal_delete_ops;
        if wal_pending >= WAL_COMPACT_THRESHOLD {
            if let Err(e) = self.compact() {
                return Err(format!("vec index compaction failed (WAL preserved): {e}"));
            }
        }
        Ok(count)
    }

    /// Compact base segments + WAL into clean tombstoned-free mmapped files and truncate `wal.bin`.
    pub fn compact(&mut self) -> Result<(), String> {
        let alive_count = self.uid_to_slot.len();
        let bit_cap = alive_count
            .checked_mul(self.words_per_bin)
            .ok_or_else(|| "vec compact bit capacity overflow".to_string())?;
        let mut new_uids = Vec::with_capacity(alive_count);
        let mut new_bits = Vec::with_capacity(bit_cap);
        let mut new_scales = Vec::with_capacity(alive_count);
        let mut new_uid_to_slot = HashMap::with_capacity(alive_count);

        let tmp_uids_p = self.dir.join(".uids.bin.tmp");
        let tmp_bits_p = self.dir.join(".bits.bin.tmp");
        let tmp_scales_p = self.dir.join(".scales.bin.tmp");
        let tmp_int8_p = self.dir.join(".int8.bin.tmp");
        let cleanup_tmps = || {
            let _ = fs::remove_file(&tmp_uids_p);
            let _ = fs::remove_file(&tmp_bits_p);
            let _ = fs::remove_file(&tmp_scales_p);
            let _ = fs::remove_file(&tmp_int8_p);
        };

        let write_res: Result<(), String> = (|| {
            use std::io::BufWriter;
            const COMPACT_BUF_CAP: usize = 256 * 1024;
            let mut f_u = BufWriter::with_capacity(
                COMPACT_BUF_CAP,
                File::create(&tmp_uids_p).map_err(|e| format!("create tmp uids: {e}"))?,
            );
            let mut f_b = BufWriter::with_capacity(
                COMPACT_BUF_CAP,
                File::create(&tmp_bits_p).map_err(|e| format!("create tmp bits: {e}"))?,
            );
            let mut f_s = BufWriter::with_capacity(
                COMPACT_BUF_CAP,
                File::create(&tmp_scales_p).map_err(|e| format!("create tmp scales: {e}"))?,
            );
            let mut f_i = BufWriter::with_capacity(
                COMPACT_BUF_CAP,
                File::create(&tmp_int8_p).map_err(|e| format!("create tmp int8: {e}"))?,
            );

            for old_slot in 0..self.uids.len() {
                if !self.is_alive(old_slot) {
                    continue;
                }
                let uid = self.uids[old_slot];
                let scale = self.scales[old_slot];
                let b_slice = &self.bits[old_slot * self.words_per_bin..(old_slot + 1) * self.words_per_bin];
                let i8_slice = self.int8_row(old_slot);

                let new_slot = new_uids.len();
                new_uids.push(uid);
                new_bits.extend_from_slice(b_slice);
                new_scales.push(scale);
                new_uid_to_slot.insert(uid, new_slot);

                f_u.write_all(&uid.to_le_bytes()).map_err(|e| format!("write uid: {e}"))?;
                for &w in b_slice {
                    f_b.write_all(&w.to_le_bytes()).map_err(|e| format!("write bits: {e}"))?;
                }
                f_s.write_all(&scale.to_le_bytes()).map_err(|e| format!("write scale: {e}"))?;
                let raw_u8 = unsafe {
                    std::slice::from_raw_parts(i8_slice.as_ptr() as *const u8, i8_slice.len())
                };
                f_i.write_all(raw_u8).map_err(|e| format!("write int8: {e}"))?;
            }
            let _ = f_u.into_inner().map_err(|e| format!("flush uids: {e}"))?.sync_data();
            let _ = f_b.into_inner().map_err(|e| format!("flush bits: {e}"))?.sync_data();
            let _ = f_s.into_inner().map_err(|e| format!("flush scales: {e}"))?.sync_data();
            let _ = f_i.into_inner().map_err(|e| format!("flush int8: {e}"))?.sync_data();
            Ok(())
        })();
        if let Err(e) = write_res {
            cleanup_tmps();
            return Err(e);
        }

        // Map the newly staged int8 segment BEFORE renaming or mutating `self.*`.
        // On Unix, the old `self.mmap_int8` stays safely valid across `fs::rename`, and the
        // new mmap remains valid for the moved inode after `rename(&tmp_int8_p, int8.bin)`.
        let new_slots = new_uids.len();
        let expected_int8_bytes = new_slots
            .checked_mul(self.dim)
            .ok_or_else(|| {
                cleanup_tmps();
                "vec compact int8 byte length overflow".to_string()
            })?;
        let new_mmap = match ReadOnlyMmap::map_file(&tmp_int8_p, expected_int8_bytes) {
            Ok(m) if m.len_bytes() == expected_int8_bytes => m,
            Ok(m) => {
                cleanup_tmps();
                return Err(format!(
                    "compact int8.bin truncated: expected {} bytes, mapped {}",
                    expected_int8_bytes,
                    m.len_bytes()
                ));
            }
            Err(e) => {
                cleanup_tmps();
                return Err(e);
            }
        };

        let commit_res: Result<(), String> = (|| {
            fs::rename(&tmp_uids_p, self.dir.join("uids.bin"))
                .map_err(|e| format!("rename uids: {e}"))?;
            fs::rename(&tmp_bits_p, self.dir.join("bits.bin"))
                .map_err(|e| format!("rename bits: {e}"))?;
            fs::rename(&tmp_scales_p, self.dir.join("scales.bin"))
                .map_err(|e| format!("rename scales: {e}"))?;
            fs::rename(&tmp_int8_p, self.dir.join("int8.bin"))
                .map_err(|e| format!("rename int8: {e}"))?;
            write_header_atomic(&self.dir.join("header.bin"), self.dim, self.words_per_bin, new_slots)?;
            Ok(())
        })();
        if let Err(e) = commit_res {
            cleanup_tmps();
            return Err(e);
        }
        let _ = fs::remove_file(self.dir.join("wal.bin"));

        // All fallible I/O and mmap succeeded; swap in-memory state atomically.
        let mut new_alive_bits = vec![0u64; (new_slots + 63) / 64];
        for slot in 0..new_slots {
            new_alive_bits[slot >> 6] |= 1u64 << (slot & 63);
        }
        self.base_slots = new_slots;
        self.uids = new_uids;
        self.bits = new_bits;
        self.scales = new_scales;
        self.uid_to_slot = new_uid_to_slot;
        self.wal_int8.clear();
        self.wal_int8.shrink_to_fit();
        self.wal_delete_ops = 0;
        self.alive_bits = new_alive_bits;
        self.mmap_int8 = new_mmap;
        Ok(())
    }

    pub fn stats(&self) -> VecIndexStats {
        let total_slots = self.uids.len();
        let alive_count = self.uid_to_slot.len();
        VecIndexStats {
            dim: self.dim,
            total_slots,
            alive_count,
            tombstones: total_slots.saturating_sub(alive_count),
            wal_pending: total_slots.saturating_sub(self.base_slots) + self.wal_delete_ops,
            binary_bytes: self.bits.len() * 8,
            mmap_bytes: self.mmap_int8.len_bytes(),
        }
    }

    /// Two-stage search: 1-bit Hamming coarse ranking (with optional `scope_uids` pre-filter)
    /// -> mmapped INT8 cosine fine re-ranking -> optional Hybrid RRF fusion with FTS5/text ranks.
    pub fn search_scoped_rrf(
        &self,
        query_f32: &[f32],
        opts: &VecSearchOptions<'_>,
    ) -> Result<Vec<VecSearchHit>, String> {
        self.search_scoped_rrf_inner(query_f32, opts, None)
    }

    fn search_scoped_rrf_inner(
        &self,
        query_f32: &[f32],
        opts: &VecSearchOptions<'_>,
        exclude_uids: Option<&HashSet<u64>>,
    ) -> Result<Vec<VecSearchHit>, String> {
        if query_f32.len() != self.dim {
            return Err(format!(
                "query dim {} does not match index dim {}",
                query_f32.len(),
                self.dim
            ));
        }
        if opts.top_k == 0 || self.uid_to_slot.is_empty() {
            return Ok(Vec::new());
        }
        if let Some(scope) = opts.scope_uids {
            if scope.is_empty() {
                return Ok(Vec::new());
            }
        }

        let (q_norm, q_bits) = quantize_query(query_f32, self.words_per_bin);
        let coarse_k = opts.coarse_k.max(opts.top_k * 4).min(self.uid_to_slot.len());
        let wpb = self.words_per_bin;
        let total_slots = self.uids.len();

        // Stage 1: Coarse candidate selection (either direct scope lookup or Hamming scan)
        let mut coarse: Vec<(u32, usize)> = if let Some(scope) = opts.scope_uids {
            if scope.len() <= coarse_k.saturating_mul(2) {
                scope
                    .iter()
                    .filter(|uid| exclude_uids.is_none_or(|ex| !ex.contains(uid)))
                    .filter_map(|uid| {
                        let &slot = self.uid_to_slot.get(uid)?;
                        if !self.is_alive(slot) {
                            return None;
                        }
                        let d = hamming_words(&q_bits, &self.bits[slot * wpb..(slot + 1) * wpb]);
                        Some((d, slot))
                    })
                    .collect()
            } else {
                self.coarse_hamming_scan(&q_bits, Some(scope), exclude_uids, coarse_k)
            }
        } else {
            self.coarse_hamming_scan(&q_bits, None, exclude_uids, coarse_k)
        };

        if coarse.len() > coarse_k {
            coarse.select_nth_unstable_by(coarse_k, |a, b| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1)));
            coarse.truncate(coarse_k);
        }

        // Stage 2: Exact cosine fine re-ranking directly on mmapped INT8 slice
        let mut fine: Vec<(u64, f32)> = Vec::with_capacity(coarse.len());
        for (_, slot) in coarse {
            let row = self.int8_row(slot);
            let cos = dot_f32_i8(&q_norm, row, self.scales[slot]);
            fine.push((self.uids[slot], cos));
        }
        fine.sort_by(|a, b| b.1.total_cmp(&a.1).then_with(|| a.0.cmp(&b.0)));

        // Stage 3: Pure vector result OR Hybrid RRF fusion with FTS5 ranks
        let fts_list = opts.fts_ranked.filter(|s| !s.is_empty());
        let Some(fts) = fts_list else {
            fine.truncate(opts.top_k);
            return Ok(fine
                .into_iter()
                .enumerate()
                .map(|(rank, (uid, cos))| VecSearchHit {
                    item_uid: uid,
                    score: cos,
                    cosine: Some(cos),
                    vec_rank: Some(rank),
                    fts_rank: None,
                })
                .collect());
        };

        let rrf_k = opts.rrf_k.max(1.0);
        let mut fused: HashMap<u64, (f32, Option<f32>, Option<usize>, Option<usize>)> =
            HashMap::with_capacity(fine.len() + fts.len());

        for (rank, &(uid, cos)) in fine.iter().enumerate() {
            let add = opts.vec_weight / (rrf_k + (rank as f32) + 1.0);
            fused.insert(uid, (add, Some(cos), Some(rank), None));
        }
        for &(uid, frank) in fts {
            if let Some(scope) = opts.scope_uids {
                if !scope.contains(&uid) {
                    continue;
                }
            }
            if let Some(ex) = exclude_uids {
                if ex.contains(&uid) {
                    continue;
                }
            }
            let add = opts.fts_weight / (rrf_k + (frank as f32) + 1.0);
            fused
                .entry(uid)
                .and_modify(|e| {
                    e.0 += add;
                    e.3 = Some(frank);
                })
                .or_insert((add, None, None, Some(frank)));
        }

        let mut out: Vec<VecSearchHit> = fused
            .into_iter()
            .map(|(uid, (score, cosine, vec_rank, fts_rank))| VecSearchHit {
                item_uid: uid,
                score,
                cosine,
                vec_rank,
                fts_rank,
            })
            .collect();
        out.sort_by(|a, b| {
            b.score
                .total_cmp(&a.score)
                .then_with(|| a.item_uid.cmp(&b.item_uid))
        });
        out.truncate(opts.top_k);
        let _ = total_slots;
        Ok(out)
    }

    fn coarse_hamming_scan(
        &self,
        q_bits: &[u64],
        scope: Option<&HashSet<u64>>,
        exclude_uids: Option<&HashSet<u64>>,
        coarse_k: usize,
    ) -> Vec<(u32, usize)> {
        let total = self.uids.len();
        let wpb = self.words_per_bin;
        let cmp_pair = |a: &(u32, usize), b: &(u32, usize)| a.0.cmp(&b.0).then_with(|| a.1.cmp(&b.1));
        if total < 50_000 {
            let mut out = Vec::with_capacity(self.uid_to_slot.len().min(total));
            for slot in 0..total {
                if !self.is_alive(slot) {
                    continue;
                }
                let uid = self.uids[slot];
                if let Some(sc) = scope {
                    if !sc.contains(&uid) {
                        continue;
                    }
                }
                if let Some(ex) = exclude_uids {
                    if ex.contains(&uid) {
                        continue;
                    }
                }
                let d = hamming_words(q_bits, &self.bits[slot * wpb..(slot + 1) * wpb]);
                out.push((d, slot));
            }
            return out;
        }

        // Parallel chunked Hamming scan with bounded per-chunk top-`coarse_k` reduction
        // (exact total order `(dist, slot)` preserved; avoids materializing 500k pairs in merge).
        let chunk_sz = 16_384usize;
        let num_chunks = total.div_ceil(chunk_sz);
        let per_chunk: Vec<Vec<(u32, usize)>> = (0..num_chunks)
            .into_par_iter()
            .map(|ci| {
                let start = ci * chunk_sz;
                let end = (start + chunk_sz).min(total);
                let mut local = Vec::with_capacity((end - start).min(coarse_k.saturating_mul(2).max(256)));
                for slot in start..end {
                    if !self.is_alive(slot) {
                        continue;
                    }
                    let uid = self.uids[slot];
                    if let Some(sc) = scope {
                        if !sc.contains(&uid) {
                            continue;
                        }
                    }
                    if let Some(ex) = exclude_uids {
                        if ex.contains(&uid) {
                            continue;
                        }
                    }
                    let d = hamming_words(q_bits, &self.bits[slot * wpb..(slot + 1) * wpb]);
                    local.push((d, slot));
                }
                if coarse_k > 0 && local.len() > coarse_k {
                    local.select_nth_unstable_by(coarse_k, cmp_pair);
                    local.truncate(coarse_k);
                }
                local
            })
            .collect();
        let total_len: usize = per_chunk.iter().map(Vec::len).sum();
        let mut out = Vec::with_capacity(total_len);
        for v in per_chunk {
            out.extend_from_slice(&v);
        }
        out
    }
}

fn write_header_atomic(path: &Path, dim: usize, words_per_bin: usize, count: usize) -> Result<(), String> {
    let mut buf = [0u8; HEADER_SIZE];
    buf[0..8].copy_from_slice(HEADER_MAGIC);
    buf[8..12].copy_from_slice(&HEADER_VERSION.to_le_bytes());
    buf[12..16].copy_from_slice(&(dim as u32).to_le_bytes());
    buf[16..20].copy_from_slice(&(words_per_bin as u32).to_le_bytes());
    buf[20..28].copy_from_slice(&(count as u64).to_le_bytes());
    let tmp = path.with_extension("bin.tmp");
    {
        let mut f = File::create(&tmp).map_err(|e| format!("create vec header tmp: {e}"))?;
        f.write_all(&buf).map_err(|e| format!("write vec header tmp: {e}"))?;
        let _ = f.sync_data();
    }
    fs::rename(&tmp, path).map_err(|e| format!("rename vec header: {e}"))?;
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn make_vec(dim: usize, seed: u64) -> Vec<f32> {
        let mut s = seed.wrapping_mul(0x9E37_79B9_7F4A_7C15).wrapping_add(1);
        let mut v = Vec::with_capacity(dim);
        for _ in 0..dim {
            s ^= s >> 12;
            s ^= s << 25;
            s ^= s >> 27;
            let f = ((s.wrapping_mul(0x2545_F491_4F6C_DD1D) >> 40) as f32) / ((1u32 << 24) as f32);
            v.push(f * 2.0 - 1.0);
        }
        v
    }

    #[test]
    fn vec_index_upsert_compact_reopen_scoped_and_rrf() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_vec_idx_{}_{nanos}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);

        let dim = 128usize;
        let mut idx = VecIndex::open(&dir, dim).unwrap();
        let mut uids = Vec::new();
        let mut flat = Vec::new();
        for i in 1..=200u64 {
            uids.push(i);
            flat.extend_from_slice(&make_vec(dim, i));
        }
        assert_eq!(idx.upsert_batch(&uids, &flat).unwrap(), 200);
        assert_eq!(idx.stats().alive_count, 200);
        assert_eq!(idx.stats().wal_pending, 200);

        // Overwrite uid 42 with uid 7's vector -> verify tombstone & exact recall
        let v7 = make_vec(dim, 7);
        idx.upsert_batch(&[42], &v7).unwrap();
        assert_eq!(idx.stats().alive_count, 200);
        assert_eq!(idx.stats().tombstones, 1);

        let hits = idx
            .search_scoped_rrf(&v7, &VecSearchOptions { top_k: 5, ..Default::default() })
            .unwrap();
        assert!(hits.len() >= 2);
        let top2: HashSet<u64> = hits[..2].iter().map(|h| h.item_uid).collect();
        assert!(top2.contains(&7) && top2.contains(&42));
        assert!(hits[0].score > 0.99);

        // Scoped pre-filter excluding uid 7 -> uid 42 must be #1 and uid 7 must NOT appear!
        let scope: HashSet<u64> = [42, 10, 20, 30].into_iter().collect();
        let scoped = idx
            .search_scoped_rrf(
                &v7,
                &VecSearchOptions {
                    top_k: 5,
                    scope_uids: Some(&scope),
                    ..Default::default()
                },
            )
            .unwrap();
        assert_eq!(scoped[0].item_uid, 42);
        assert!(scoped.iter().all(|h| scope.contains(&h.item_uid)));

        // Hybrid RRF combining vector + FTS rank
        let fts = vec![(10u64, 0usize), (42u64, 1usize)];
        let rrf = idx
            .search_scoped_rrf(
                &v7,
                &VecSearchOptions {
                    top_k: 5,
                    scope_uids: Some(&scope),
                    fts_ranked: Some(&fts),
                    ..Default::default()
                },
            )
            .unwrap();
        assert_eq!(rrf[0].item_uid, 42);
        assert_eq!(rrf[0].fts_rank, Some(1));
        assert!(rrf[0].cosine.unwrap() > 0.99);

        // Compact + reopen from mmapped `int8.bin`
        idx.compact().unwrap();
        assert_eq!(idx.stats().tombstones, 0);
        assert_eq!(idx.stats().wal_pending, 0);
        assert_eq!(idx.stats().mmap_bytes, 200 * dim);
        drop(idx);

        let reopened = VecIndex::open(&dir, dim).unwrap();
        assert_eq!(reopened.stats().alive_count, 200);
        let hits2 = reopened
            .search_scoped_rrf(&v7, &VecSearchOptions { top_k: 2, ..Default::default() })
            .unwrap();
        let top2_re: HashSet<u64> = hits2.iter().map(|h| h.item_uid).collect();
        assert!(top2_re.contains(&7) && top2_re.contains(&42));

        let _ = fs::remove_dir_all(&dir);
    }

    fn perturb_vec(base: &[f32], noise_seed: u64, noise_scale: f32) -> Vec<f32> {
        let n = make_vec(base.len(), noise_seed);
        base.iter()
            .zip(n.iter())
            .map(|(&b, &d)| b + d * noise_scale)
            .collect()
    }

    fn cosine_f32(a: &[f32], b: &[f32]) -> f32 {
        let mut dot = 0.0f32;
        let mut na = 0.0f32;
        let mut nb = 0.0f32;
        for (&x, &y) in a.iter().zip(b.iter()) {
            dot += x * y;
            na += x * x;
            nb += y * y;
        }
        dot / (na.sqrt() * nb.sqrt())
    }

    #[test]
    fn vec_index_get_vector_wal_mmap_overwrite_and_tombstone() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_vec_get_{}_{nanos}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);

        let dim = 256usize;
        let mut idx = VecIndex::open(&dir, dim).unwrap();
        let v1 = make_vec(dim, 101);
        let v2 = make_vec(dim, 202);
        idx.upsert_batch(&[10, 20], &[v1.as_slice(), v2.as_slice()].concat()).unwrap();

        // Read from uncommitted WAL
        let got1 = idx.get_vector(10).expect("uid 10 should exist in WAL");
        assert_eq!(got1.len(), dim);
        assert!(cosine_f32(&got1, &v1) > 0.999);
        assert!(idx.get_vector(999).is_none());

        // Overwrite uid 10 with v2
        idx.upsert_batch(&[10], &v2).unwrap();
        let got1_over = idx.get_vector(10).unwrap();
        assert!(cosine_f32(&got1_over, &v2) > 0.999);

        // Compact into mmap and reopen
        idx.compact().unwrap();
        drop(idx);
        let mut reopened = VecIndex::open(&dir, dim).unwrap();
        let got1_mmap = reopened.get_vector(10).expect("uid 10 should exist in mmap");
        assert!(cosine_f32(&got1_mmap, &v2) > 0.999);

        // Tombstone uid 10 -> get_vector returns None
        assert_eq!(reopened.remove_batch(&[10]), 1);
        assert!(reopened.get_vector(10).is_none());
        assert!(reopened.get_vector(20).is_some());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn vec_index_find_near_duplicates_clusters_scoped_and_tombstoned() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_vec_dups_{}_{nanos}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);

        let dim = 384usize;
        let mut idx = VecIndex::open(&dir, dim).unwrap();

        // Cluster A (3 near-duplicates: 1001, 1002, 1003, cosine ~0.99)
        let base_a = make_vec(dim, 1);
        let a2 = perturb_vec(&base_a, 11, 0.08);
        let a3 = perturb_vec(&base_a, 12, 0.10);

        // Cluster B (2 near-duplicates: 2001, 2002, cosine ~0.96)
        let base_b = make_vec(dim, 2);
        let b2 = perturb_vec(&base_b, 21, 0.22);

        let mut uids = vec![1001u64, 1002, 1003, 2001, 2002];
        let mut flat = Vec::new();
        for v in [&base_a, &a2, &a3, &base_b, &b2] {
            flat.extend_from_slice(v);
        }
        // Plus 60 unrelated vectors
        for k in 3000..3060u64 {
            uids.push(k);
            flat.extend_from_slice(&make_vec(dim, k));
        }

        idx.upsert_batch(&uids, &flat).unwrap();
        idx.compact().unwrap();

        // Full scan
        let groups = idx.find_near_duplicates(0.93, 50, None);
        assert_eq!(groups.len(), 2, "expected 2 duplicate clusters, got {groups:?}");
        let g0_uids: HashSet<u64> = groups[0].iter().map(|&(u, _)| u).collect();
        let g1_uids: HashSet<u64> = groups[1].iter().map(|&(u, _)| u).collect();
        assert_eq!(g0_uids, HashSet::from([1001, 1002, 1003]));
        assert_eq!(g1_uids, HashSet::from([2001, 2002]));
        assert!(groups[0].iter().all(|&(_, s)| s >= 0.97));
        assert!(groups[1].iter().all(|&(_, s)| s >= 0.93));

        // max_groups = 1 keeps highest-similarity cluster first
        let top1 = idx.find_near_duplicates(0.93, 1, None);
        assert_eq!(top1.len(), 1);
        let top1_uids: HashSet<u64> = top1[0].iter().map(|&(u, _)| u).collect();
        assert_eq!(top1_uids, HashSet::from([1001, 1002, 1003]));

        // allowed_uids scoping excludes cluster A completely and leaves only cluster B
        let scope: HashSet<u64> = [2001, 2002, 3005, 3006].into_iter().collect();
        let scoped = idx.find_near_duplicates(0.93, 50, Some(&scope));
        assert_eq!(scoped.len(), 1);
        let scoped_uids: HashSet<u64> = scoped[0].iter().map(|&(u, _)| u).collect();
        assert_eq!(scoped_uids, HashSet::from([2001, 2002]));

        // Tombstoning 2002 dissolves cluster B
        idx.remove_batch(&[2002]);
        let after_del = idx.find_near_duplicates(0.93, 50, None);
        assert_eq!(after_del.len(), 1);
        let remain_uids: HashSet<u64> = after_del[0].iter().map(|&(u, _)| u).collect();
        assert_eq!(remain_uids, HashSet::from([1001, 1002, 1003]));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn vec_index_corrupt_header_count_clamped_without_oom() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_vec_oom_{}_{nanos}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        let dim = 64usize;
        let words_per_bin = (dim + 63) / 64;
        // Write a header claiming u64::MAX slots with empty data files
        let mut hdr = [0u8; HEADER_SIZE];
        hdr[0..8].copy_from_slice(HEADER_MAGIC);
        hdr[8..12].copy_from_slice(&HEADER_VERSION.to_le_bytes());
        hdr[12..16].copy_from_slice(&(dim as u32).to_le_bytes());
        hdr[16..20].copy_from_slice(&(words_per_bin as u32).to_le_bytes());
        hdr[20..28].copy_from_slice(&u64::MAX.to_le_bytes());
        fs::write(dir.join("header.bin"), hdr).unwrap();
        fs::write(dir.join("uids.bin"), &[]).unwrap();
        fs::write(dir.join("bits.bin"), &[]).unwrap();
        fs::write(dir.join("scales.bin"), &[]).unwrap();
        fs::write(dir.join("int8.bin"), &[]).unwrap();

        let idx = VecIndex::open(&dir, dim).expect("corrupt huge header count must clamp cleanly");
        assert_eq!(idx.stats().total_slots, 0);
        assert_eq!(idx.stats().mmap_bytes, 0);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn vec_index_compact_failure_preserves_live_mmap_and_state() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_vec_cmpfail_{}_{nanos}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);

        let dim = 64usize;
        let mut idx = VecIndex::open(&dir, dim).unwrap();
        let v1 = make_vec(dim, 1);
        let v2 = make_vec(dim, 2);
        idx.upsert_batch(&[101], &v1).unwrap();
        idx.compact().unwrap();
        assert_eq!(idx.stats().mmap_bytes, dim);

        // Add another vector in WAL, then obstruct `.int8.bin.tmp` with a directory so compact() fails
        idx.upsert_batch(&[102], &v2).unwrap();
        fs::create_dir_all(dir.join(".int8.bin.tmp")).unwrap();

        let err = idx.compact();
        assert!(err.is_err(), "compact must fail when temp path is a directory");

        // In-memory state and old mmap MUST remain 100% intact and searchable without panic!
        assert_eq!(idx.stats().mmap_bytes, dim);
        assert_eq!(idx.stats().alive_count, 2);
        let got1 = idx.get_vector(101).expect("uid 101 must still be readable from old mmap");
        let got2 = idx.get_vector(102).expect("uid 102 must still be readable from WAL");
        assert!(cosine_f32(&got1, &v1) > 0.99);
        assert!(cosine_f32(&got2, &v2) > 0.99);
        let hits = idx
            .search_scoped_rrf(&v1, &VecSearchOptions::default())
            .expect("search must succeed after failed compact");
        assert_eq!(hits[0].item_uid, 101);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v095_p1_vec_index_wal_delete_tombstones_survive_restart_and_compact() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_v095_vec_wal_del_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);

        let dim = 128usize;
        let v1 = make_vec(dim, 11);
        let v2 = make_vec(dim, 22);
        let v3 = make_vec(dim, 33);
        let v4 = make_vec(dim, 44);
        let v2_new = make_vec(dim, 222);

        // 1. Compact uids 1 & 2 into base mmap, add uids 3 & 4 in WAL, then delete uid 1 (base)
        //    and uid 3 (WAL) WITHOUT calling compact().
        {
            let mut idx = VecIndex::open(&dir, dim).unwrap();
            idx.upsert_batch(&[1, 2], &[v1.as_slice(), v2.as_slice()].concat())
                .unwrap();
            idx.compact().unwrap();
            idx.upsert_batch(&[3, 4], &[v3.as_slice(), v4.as_slice()].concat())
                .unwrap();

            assert_eq!(idx.remove_batch(&[1, 3, 999]), 2);
            assert!(idx.get_vector(1).is_none());
            assert!(idx.get_vector(3).is_none());
            assert!(idx.get_vector(2).is_some());
            assert!(idx.get_vector(4).is_some());
            assert_eq!(idx.stats().alive_count, 2);
            assert!(idx.stats().wal_pending >= 4); // 2 WAL upserts + 2 WAL deletes
        }

        // 2. Reopen WITHOUT prior compact: deleted UIDs 1 & 3 MUST STAY DEAD (zero resurrection)!
        {
            let mut reopened = VecIndex::open(&dir, dim).unwrap();
            assert_eq!(reopened.stats().alive_count, 2);
            assert!(reopened.get_vector(1).is_none(), "base-mmap deleted uid 1 must not resurrect");
            assert!(reopened.get_vector(3).is_none(), "WAL deleted uid 3 must not resurrect");
            assert!(reopened.get_vector(2).is_some());
            assert!(reopened.get_vector(4).is_some());
            let hits = reopened
                .search_scoped_rrf(&v1, &VecSearchOptions { top_k: 10, ..Default::default() })
                .unwrap();
            assert!(hits.iter().all(|h| h.item_uid != 1 && h.item_uid != 3));

            // 3. Delete uid 2 then re-upsert uid 2 with a new vector, drop without compact
            assert_eq!(reopened.remove_batch(&[2]), 1);
            reopened.upsert_batch(&[2], &v2_new).unwrap();
        }

        // 4. Append torn tail bytes to wal.bin and reopen: all valid prior ops must replay cleanly
        {
            let mut f = OpenOptions::new().append(true).open(dir.join("wal.bin")).unwrap();
            f.write_all(b"VWD1\x01\x02\x03").unwrap();
        }
        {
            let mut reopened2 = VecIndex::open(&dir, dim).unwrap();
            assert_eq!(reopened2.stats().alive_count, 2);
            assert!(reopened2.get_vector(1).is_none());
            assert!(reopened2.get_vector(3).is_none());
            let got2 = reopened2.get_vector(2).expect("re-upserted uid 2 must be alive");
            assert!(cosine_f32(&got2, &v2_new) > 0.999);
            assert!(reopened2.get_vector(4).is_some());

            // 5. Compact clears tombstones & wal_delete_ops cleanly
            reopened2.compact().unwrap();
            assert_eq!(reopened2.stats().alive_count, 2);
            assert_eq!(reopened2.stats().tombstones, 0);
            assert_eq!(reopened2.stats().wal_pending, 0);
            assert!(!dir.join("wal.bin").exists());
        }

        // 6. Final reopen after compact confirms clean base state
        let final_idx = VecIndex::open(&dir, dim).unwrap();
        assert_eq!(final_idx.stats().alive_count, 2);
        assert!(final_idx.get_vector(1).is_none());
        assert!(final_idx.get_vector(3).is_none());
        assert!(final_idx.get_vector(2).is_some());
        assert!(final_idx.get_vector(4).is_some());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v095_vec_index_get_vectors_batch_wal_mmap_dedup_missing_and_zero() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_v095_vec_batch_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);

        let dim = 64usize;
        let mut idx = VecIndex::open(&dir, dim).unwrap();
        let v1 = make_vec(dim, 101);
        let v2 = make_vec(dim, 202);
        let v3 = make_vec(dim, 303);
        let v_zero = vec![0.0f32; dim];

        // Compact 1 & 2 to base mmap, keep 3 & 4 (zero vec) in WAL
        idx.upsert_batch(&[1, 2], &[v1.as_slice(), v2.as_slice()].concat())
            .unwrap();
        idx.compact().unwrap();
        idx.upsert_batch(&[3, 4], &[v3.as_slice(), v_zero.as_slice()].concat())
            .unwrap();
        assert_eq!(idx.remove_batch(&[2]), 1);

        // Request includes mmap alive (1), tombstoned (2), WAL alive (3), zero vec (4), missing (99), duplicates (1, 3)
        let got = idx.get_vectors_batch(&[1, 2, 3, 1, 99, 4, 3]);
        let got_uids: Vec<u64> = got.iter().map(|(u, _)| *u).collect();
        assert_eq!(got_uids, vec![1, 3, 4]);
        assert!(cosine_f32(&got[0].1, &v1) > 0.999);
        assert!(cosine_f32(&got[1].1, &v3) > 0.999);
        assert!(got[2].1.iter().all(|&x| x == 0.0));

        // Empty batch returns empty
        assert!(idx.get_vectors_batch(&[]).is_empty());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v095_vec_index_recipe_search_positive_negative_text_missing_zero_and_rrf() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_v095_vec_recipe_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);

        // Construct clean orthogonal basis in 64-D so linear combinations are exact and unambiguous
        let dim = 64usize;
        let basis = |axis: usize| -> Vec<f32> {
            let mut v = vec![0.0f32; dim];
            v[axis] = 1.0;
            v
        };
        let e0 = basis(0); // Style A
        let e1 = basis(1); // Style B
        let e2 = basis(2); // Unwanted Style C
        let e0_plus_e1: Vec<f32> = e0.iter().zip(e1.iter()).map(|(a, b)| a + b).collect();
        let e0_plus_e2: Vec<f32> = e0.iter().zip(e2.iter()).map(|(a, b)| a + b).collect();
        let e0_minus_e2: Vec<f32> = e0.iter().zip(e2.iter()).map(|(a, b)| a - b).collect();
        let e1_plus_e2: Vec<f32> = e1.iter().zip(e2.iter()).map(|(a, b)| a + b).collect();
        let zero_vec = vec![0.0f32; dim];

        let mut idx = VecIndex::open(&dir, dim).unwrap();
        let uids = [1u64, 2, 3, 10, 11, 12, 13, 20];
        let flat = [
            e0.as_slice(),
            e1.as_slice(),
            e2.as_slice(),
            e0_plus_e1.as_slice(),
            e0_plus_e2.as_slice(),
            e0_minus_e2.as_slice(),
            e1_plus_e2.as_slice(),
            zero_vec.as_slice(),
        ]
        .concat();
        idx.upsert_batch(&uids, &flat).unwrap();
        idx.compact().unwrap();

        // 1. Positive moodboard centroid: +1.0 * uid(1) + 1.0 * uid(2), excludeTermUids=true -> uid 10 (e0+e1) wins!
        let res_pos = idx
            .recipe_search(
                &[
                    VecRecipeTerm { item_uid: 1, weight: 1.0 },
                    VecRecipeTerm { item_uid: 2, weight: 1.0 },
                    VecRecipeTerm { item_uid: 999, weight: 0.5 }, // missing UID
                    VecRecipeTerm { item_uid: 999, weight: 0.2 }, // duplicate missing UID
                ],
                None,
                1.0,
                true,
                &VecSearchOptions { top_k: 5, ..Default::default() },
            )
            .unwrap();
        assert_eq!(res_pos.missing_uids, vec![999]);
        assert!(!res_pos.hits.is_empty());
        assert_eq!(res_pos.hits[0].item_uid, 10);
        assert!(res_pos.hits[0].score > 0.99);
        assert!(res_pos.hits.iter().all(|h| h.item_uid != 1 && h.item_uid != 2));

        // 2. Negative recipe: +1.0 * uid(1) - 1.0 * uid(3) -> uid 12 (e0 - e2) must beat uid 11 (e0 + e2)!
        let res_neg = idx
            .recipe_search(
                &[
                    VecRecipeTerm { item_uid: 1, weight: 1.0 },
                    VecRecipeTerm { item_uid: 3, weight: -1.0 },
                ],
                None,
                1.0,
                true,
                &VecSearchOptions { top_k: 6, ..Default::default() },
            )
            .unwrap();
        assert!(res_neg.missing_uids.is_empty());
        assert_eq!(res_neg.hits[0].item_uid, 12);
        let score_12 = res_neg.hits.iter().find(|h| h.item_uid == 12).unwrap().score;
        let score_11 = res_neg.hits.iter().find(|h| h.item_uid == 11).unwrap().score;
        assert!(score_12 > 0.95 && score_12 > score_11 + 0.8);

        // 3. excludeTermUids = false allows uid 1 itself to rank high
        let res_inc = idx
            .recipe_search(
                &[VecRecipeTerm { item_uid: 1, weight: 1.0 }],
                None,
                1.0,
                false,
                &VecSearchOptions { top_k: 3, ..Default::default() },
            )
            .unwrap();
        assert_eq!(res_inc.hits[0].item_uid, 1);

        // 4. Text vector overlay (`text_vec = e1`, `text_weight = 1.0`) combined with uid(1) (e0) -> uid 10 (e0+e1) wins!
        let res_text = idx
            .recipe_search(
                &[VecRecipeTerm { item_uid: 1, weight: 1.0 }],
                Some(&e1),
                1.0,
                true,
                &VecSearchOptions { top_k: 3, ..Default::default() },
            )
            .unwrap();
        assert_eq!(res_text.hits[0].item_uid, 10);

        // 5. Cancelled zero composite vector (`+1 * uid(1) - 1 * uid(1)`) -> empty hits, no NaN
        let res_cancel = idx
            .recipe_search(
                &[
                    VecRecipeTerm { item_uid: 1, weight: 1.0 },
                    VecRecipeTerm { item_uid: 1, weight: -1.0 },
                ],
                None,
                1.0,
                true,
                &VecSearchOptions { top_k: 5, ..Default::default() },
            )
            .unwrap();
        assert!(res_cancel.hits.is_empty());

        // 6. Stored zero-vector term + all missing UIDs -> empty hits + missing reported
        let res_zero = idx
            .recipe_search(
                &[
                    VecRecipeTerm { item_uid: 20, weight: 1.0 },
                    VecRecipeTerm { item_uid: 777, weight: 1.0 },
                ],
                None,
                1.0,
                true,
                &VecSearchOptions { top_k: 5, ..Default::default() },
            )
            .unwrap();
        assert!(res_zero.hits.is_empty());
        assert_eq!(res_zero.missing_uids, vec![777]);

        // 7. Scoped + lexical RRF with excluded term UIDs must not leak excluded UID via lexicalUids
        let scope: HashSet<u64> = [1, 10, 11, 12].into_iter().collect();
        let fts = vec![(1u64, 1usize), (11u64, 2usize)];
        let res_rrf = idx
            .recipe_search(
                &[VecRecipeTerm { item_uid: 1, weight: 1.0 }],
                Some(&e1),
                1.0,
                true,
                &VecSearchOptions {
                    top_k: 5,
                    scope_uids: Some(&scope),
                    fts_ranked: Some(&fts),
                    ..Default::default()
                },
            )
            .unwrap();
        assert!(res_rrf.hits.iter().all(|h| h.item_uid != 1 && scope.contains(&h.item_uid)));
        assert!(res_rrf.hits.iter().any(|h| h.item_uid == 11 && h.fts_rank == Some(2)));

        // 8. Dim mismatch on text_vec returns Err
        let err = idx.recipe_search(&[], Some(&[1.0, 2.0]), 1.0, true, &VecSearchOptions::default());
        assert!(err.is_err());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v095_vec_index_cluster_uids_stability_partition_anti_chaining_and_zero_vec() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!(
            "trove_v095_vec_cluster_{}_{nanos}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);

        let dim = 256usize;
        let mut idx = VecIndex::open(&dir, dim).unwrap();

        // Cluster A (4 tightly grouped vectors)
        let base_a = make_vec(dim, 10);
        let a2 = perturb_vec(&base_a, 11, 0.12);
        let a3 = perturb_vec(&base_a, 12, 0.15);
        let a4 = perturb_vec(&base_a, 13, 0.18);

        // Cluster B (3 tightly grouped vectors)
        let base_b = make_vec(dim, 20);
        let b2 = perturb_vec(&base_b, 21, 0.14);
        let b3 = perturb_vec(&base_b, 22, 0.16);

        // Cluster C (2 vectors)
        let base_c = make_vec(dim, 30);
        let c2 = perturb_vec(&base_c, 31, 0.12);

        // Bridge vector halfway between base_a and base_b (~0.707 cosine to each -> at threshold 0.68 it bridges A & B!)
        let bridge: Vec<f32> = base_a
            .iter()
            .zip(base_b.iter())
            .map(|(x, y)| x + y)
            .collect();

        // Outliers + zero vector + tombstoned vector
        let outlier1 = make_vec(dim, 40);
        let outlier2 = make_vec(dim, 50);
        let zero_vec = vec![0.0f32; dim];
        let dead_vec = make_vec(dim, 60);

        let all_stored_uids = [
            101u64, 102, 103, 104, 201, 202, 203, 301, 302, 401, 501, 502, 601, 701,
        ];
        let flat = [
            base_a.as_slice(),
            a2.as_slice(),
            a3.as_slice(),
            a4.as_slice(),
            base_b.as_slice(),
            b2.as_slice(),
            b3.as_slice(),
            base_c.as_slice(),
            c2.as_slice(),
            bridge.as_slice(),
            outlier1.as_slice(),
            outlier2.as_slice(),
            zero_vec.as_slice(),
            dead_vec.as_slice(),
        ]
        .concat();
        idx.upsert_batch(&all_stored_uids, &flat).unwrap();
        idx.compact().unwrap();
        assert_eq!(idx.remove_batch(&[701]), 1);

        // 1. Standard clustering with duplicates, missing UID (999), zero vec (601), tombstoned (701), outliers (501, 502)
        let input = vec![
            101, 102, 103, 104, 201, 202, 203, 301, 302, 501, 502, 601, 701, 999, 101, 202,
        ];
        let res1 = idx.cluster_uids(&input, 0.72, 12);
        assert_eq!(res1.clusters.len(), 3, "expected 3 clusters, got {res1:?}");
        // Largest cluster first (size 4, then 3, then 2)
        assert_eq!(res1.clusters[0].uids.len(), 4);
        assert_eq!(res1.clusters[1].uids.len(), 3);
        assert_eq!(res1.clusters[2].uids.len(), 2);
        for cl in &res1.clusters {
            assert_eq!(cl.uids[0], cl.centroid_uid);
            assert!(cl.avg_score >= 0.72 && cl.avg_score <= 1.01);
        }
        assert_eq!(res1.unclustered_uids, vec![501, 502, 601, 701, 999]);

        // Exact disjoint partition check
        let mut seen = HashSet::new();
        for cl in &res1.clusters {
            for &u in &cl.uids {
                assert!(seen.insert(u), "duplicate uid {u} across clusters");
            }
        }
        for &u in &res1.unclustered_uids {
            assert!(seen.insert(u), "uid {u} both clustered and unclustered");
        }
        let expected_set: HashSet<u64> = input.iter().copied().collect();
        assert_eq!(seen, expected_set);

        // 2. Permutation stability: reversing & rotating input produces BIT-FOR-BIT identical output!
        let mut rev_input = input.clone();
        rev_input.reverse();
        let res_rev = idx.cluster_uids(&rev_input, 0.72, 12);
        assert_eq!(res_rev, res1);

        let mut rot_input = input.clone();
        rot_input.rotate_left(5);
        let res_rot = idx.cluster_uids(&rot_input, 0.72, 12);
        assert_eq!(res_rot, res1);

        // 3. max_clusters truncation spills excess cluster UIDs into unclustered_uids cleanly
        let res_cap = idx.cluster_uids(&input, 0.72, 2);
        assert_eq!(res_cap.clusters.len(), 2);
        assert!(res_cap.unclustered_uids.contains(&301));
        assert!(res_cap.unclustered_uids.contains(&302));

        // 4. Anti-chaining: bridge node 401 (~0.70 cos to both A and B) must NOT merge cluster A and cluster B!
        let bridge_input = vec![101, 102, 103, 104, 201, 202, 203, 401];
        let res_bridge = idx.cluster_uids(&bridge_input, 0.65, 12);
        assert!(
            res_bridge.clusters.len() >= 2,
            "bridge node must not chain-collapse distinct clusters A and B: {res_bridge:?}"
        );
        // Verify 101 and 201 are in different clusters
        let c_a = res_bridge.clusters.iter().position(|c| c.uids.contains(&101)).unwrap();
        let c_b = res_bridge.clusters.iter().position(|c| c.uids.contains(&201)).unwrap();
        assert_ne!(c_a, c_b, "cluster A and cluster B must stay separated");

        // 5. Edge cases: empty, single UID, max_clusters = 0, threshold = 0.0 still keeps zero-vector unclustered
        let empty = idx.cluster_uids(&[], 0.72, 12);
        assert!(empty.clusters.is_empty() && empty.unclustered_uids.is_empty());
        let single = idx.cluster_uids(&[101], 0.72, 12);
        assert!(single.clusters.is_empty() && single.unclustered_uids == vec![101]);
        let zero_cap = idx.cluster_uids(&[101, 102], 0.72, 0);
        assert!(zero_cap.clusters.is_empty() && zero_cap.unclustered_uids == vec![101, 102]);
        let thresh_zero = idx.cluster_uids(&[101, 102, 601], 0.0, 12);
        assert_eq!(thresh_zero.unclustered_uids, vec![601]);

        let _ = fs::remove_dir_all(&dir);
    }
}
