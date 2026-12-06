//! Pure-Rust zero-new-dependency perceptual image hashing (64-bit dHash, 9×8 grayscale)
//! with macOS Apple ImageIO hardware decode + pure-Rust PNG/BMP fallback,
//! 4×16-bit multi-probe LSH with dynamic bucket splitting + clique diameter verification,
//! and out-of-library incremental SQLite caching at `STATE_DIR/phash/<lib_key>.sqlite`
//! (with seamless legacy `.json` import).

use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};
use trove_store::aux_db::{PhashCacheDb, PhashDbRow};

use crate::cache::stat_mtime_ns;
use crate::library::Library;
use crate::meta_probe::inflate_zlib;
use crate::platform::{same_path, stable_library_key_in, state_dir_default};

pub const PHASH_VERSION: u32 = 1;
pub const DEFAULT_THRESHOLD: u32 = 3;
pub const MAX_THRESHOLD: u32 = 7;
pub const MAX_GROUPS: usize = 2000;
/// Dynamic sub-bucketing trigger: buckets larger than this are dynamically split on remaining bands
/// rather than silently discarded!
pub const BUCKET_SPLIT_THRESHOLD: usize = 512;

const MAX_FALLBACK_DIM: usize = 16_384;
const MAX_FALLBACK_PIXELS: usize = 16 * 1024 * 1024;
const MAX_PNG_FILE_BYTES: u64 = 64 * 1024 * 1024;

#[inline]
pub fn hamming(a: u64, b: u64) -> u32 {
    (a ^ b).count_ones()
}

#[inline]
pub fn format_hash_hex(h: u64) -> String {
    format!("{h:016x}")
}

#[inline]
pub fn parse_hash_hex(s: &str) -> Option<u64> {
    u64::from_str_radix(s.trim(), 16).ok()
}

/// Compute a 64-bit horizontal difference hash (dHash) from 9×8 row-major 8-bit grayscale pixels.
#[inline]
pub fn dhash_from_gray_9x8(px: &[u8; 72]) -> u64 {
    let mut bits: u64 = 0;
    for row in 0..8 {
        let base = row * 9;
        for col in 0..8 {
            bits = (bits << 1) | u64::from(px[base + col] < px[base + col + 1]);
        }
    }
    bits
}

#[inline]
fn rgb_to_luma(r: u8, g: u8, b: u8) -> u8 {
    // ITU-R BT.601 luma matching PIL `convert("L")`
    (((77u32 * r as u32) + (150u32 * g as u32) + (29u32 * b as u32) + 128) >> 8) as u8
}

/// Downsample / resample 8-bit grayscale pixels to 9×8 using exact fractional area averaging.
pub fn downsample_gray_to_9x8(gray: &[u8], width: usize, height: usize) -> Option<[u8; 72]> {
    let total_px = width.checked_mul(height)?;
    if total_px == 0 || gray.len() < total_px {
        return None;
    }
    let wf = width as f64;
    let hf = height as f64;
    let mut out = [0u8; 72];
    for ty in 0..8usize {
        let fy0 = (ty as f64) * hf / 8.0;
        let fy1 = ((ty + 1) as f64) * hf / 8.0;
        let y0 = (fy0.floor() as usize).min(height - 1);
        let y1 = (fy1.ceil() as usize).max(y0 + 1).min(height);
        for tx in 0..9usize {
            let fx0 = (tx as f64) * wf / 9.0;
            let fx1 = ((tx + 1) as f64) * wf / 9.0;
            let x0 = (fx0.floor() as usize).min(width - 1);
            let x1 = (fx1.ceil() as usize).max(x0 + 1).min(width);
            let mut wsum = 0.0f64;
            let mut vsum = 0.0f64;
            for y in y0..y1 {
                let wy = ((y as f64 + 1.0).min(fy1) - (y as f64).max(fy0)).max(0.0);
                if wy <= 0.0 {
                    continue;
                }
                let row_off = y * width;
                for x in x0..x1 {
                    let wx = ((x as f64 + 1.0).min(fx1) - (x as f64).max(fx0)).max(0.0);
                    let w = wx * wy;
                    if w <= 0.0 {
                        continue;
                    }
                    vsum += (gray[row_off + x] as f64) * w;
                    wsum += w;
                }
            }
            out[ty * 9 + tx] = if wsum > 0.0 {
                (vsum / wsum).round().clamp(0.0, 255.0) as u8
            } else {
                0
            };
        }
    }
    Some(out)
}

/// Downsample / resample RGBA8888 pixels to 9×8 grayscale using exact fractional area averaging.
pub fn downsample_rgba_to_gray_9x8(
    rgba: &[u8],
    width: usize,
    height: usize,
    premultiplied: bool,
) -> Option<[u8; 72]> {
    let total_px = width.checked_mul(height)?;
    if total_px == 0 || rgba.len() < total_px.checked_mul(4)? {
        return None;
    }
    let wf = width as f64;
    let hf = height as f64;
    let mut out = [0u8; 72];
    for ty in 0..8usize {
        let fy0 = (ty as f64) * hf / 8.0;
        let fy1 = ((ty + 1) as f64) * hf / 8.0;
        let y0 = (fy0.floor() as usize).min(height - 1);
        let y1 = (fy1.ceil() as usize).max(y0 + 1).min(height);
        for tx in 0..9usize {
            let fx0 = (tx as f64) * wf / 9.0;
            let fx1 = ((tx + 1) as f64) * wf / 9.0;
            let x0 = (fx0.floor() as usize).min(width - 1);
            let x1 = (fx1.ceil() as usize).max(x0 + 1).min(width);
            let mut wsum = 0.0f64;
            let mut vsum = 0.0f64;
            for y in y0..y1 {
                let wy = ((y as f64 + 1.0).min(fy1) - (y as f64).max(fy0)).max(0.0);
                if wy <= 0.0 {
                    continue;
                }
                let row_off = y * width * 4;
                for x in x0..x1 {
                    let wx = ((x as f64 + 1.0).min(fx1) - (x as f64).max(fx0)).max(0.0);
                    let w = wx * wy;
                    if w <= 0.0 {
                        continue;
                    }
                    let off = row_off + x * 4;
                    let r = rgba[off];
                    let g = rgba[off + 1];
                    let b = rgba[off + 2];
                    let a = rgba[off + 3];
                    let luma = if premultiplied || a == 255 {
                        rgb_to_luma(r, g, b)
                    } else if a == 0 {
                        0
                    } else {
                        let rr = ((r as u32 * a as u32 + 127) / 255) as u8;
                        let gg = ((g as u32 * a as u32 + 127) / 255) as u8;
                        let bb = ((b as u32 * a as u32 + 127) / 255) as u8;
                        rgb_to_luma(rr, gg, bb)
                    };
                    vsum += (luma as f64) * w;
                    wsum += w;
                }
            }
            out[ty * 9 + tx] = if wsum > 0.0 {
                (vsum / wsum).round().clamp(0.0, 255.0) as u8
            } else {
                0
            };
        }
    }
    Some(out)
}

/// Compute 64-bit dHash directly from RGBA8888 pixels.
pub fn dhash_from_rgba(
    rgba: &[u8],
    width: usize,
    height: usize,
    premultiplied: bool,
) -> Option<u64> {
    let gray = downsample_rgba_to_gray_9x8(rgba, width, height, premultiplied)?;
    Some(dhash_from_gray_9x8(&gray))
}

// ============================================================================
// Pure-Rust Cross-Platform BMP & PNG Fallback Decoders
// ============================================================================

/// Pure-Rust uncompressed 24/32-bit BI_RGB BMP decoder returning top-down RGBA8888.
pub(crate) fn decode_bmp_rgba(path: &Path) -> Option<(Vec<u8>, usize, usize)> {
    crate::imageio::decode_bmp_rgba(path, MAX_FALLBACK_DIM, MAX_FALLBACK_PIXELS, None)
}

#[inline]
fn paeth_predictor(a: u8, b: u8, c: u8) -> u8 {
    let ai = a as i32;
    let bi = b as i32;
    let ci = c as i32;
    let p = ai + bi - ci;
    let pa = (p - ai).abs();
    let pb = (p - bi).abs();
    let pc = (p - ci).abs();
    if pa <= pb && pa <= pc {
        a
    } else if pb <= pc {
        b
    } else {
        c
    }
}

/// Pure-Rust 8-bit non-interlaced PNG decoder (Gray/RGB/Indexed/GrayAlpha/RGBA) using
/// `crate::meta_probe::inflate_zlib` with zero third-party dependencies.
pub(crate) fn decode_png_rgba(path: &Path) -> Option<(Vec<u8>, usize, usize)> {
    let md = fs::metadata(path).ok()?;
    if md.len() < 33 || md.len() > MAX_PNG_FILE_BYTES {
        return None;
    }
    let data = fs::read(path).ok()?;
    decode_png_rgba_bytes(&data)
}

pub(crate) fn decode_png_rgba_bytes(data: &[u8]) -> Option<(Vec<u8>, usize, usize)> {
    if data.len() < 33 || &data[0..8] != b"\x89PNG\r\n\x1a\n" {
        return None;
    }
    let mut pos = 8usize;
    let mut width = 0usize;
    let mut height = 0usize;
    let mut bit_depth = 0u8;
    let mut color_type = 0u8;
    let mut interlace = 0u8;
    let mut palette: Vec<[u8; 3]> = Vec::new();
    let mut trns: Vec<u8> = Vec::new();
    let mut idat: Vec<u8> = Vec::new();

    while pos + 12 <= data.len() {
        let len = u32::from_be_bytes([data[pos], data[pos + 1], data[pos + 2], data[pos + 3]]) as usize;
        let ctype = &data[pos + 4..pos + 8];
        let body_start = pos + 8;
        let body_end = body_start.checked_add(len)?;
        if body_end + 4 > data.len() {
            break;
        }
        let body = &data[body_start..body_end];
        match ctype {
            b"IHDR" if body.len() >= 13 => {
                width = u32::from_be_bytes([body[0], body[1], body[2], body[3]]) as usize;
                height = u32::from_be_bytes([body[4], body[5], body[6], body[7]]) as usize;
                bit_depth = body[8];
                color_type = body[9];
                let comp = body[10];
                let filt = body[11];
                interlace = body[12];
                if comp != 0 || filt != 0 || interlace != 0 || bit_depth != 8 {
                    return None;
                }
            }
            b"PLTE" => {
                for ch in body.chunks_exact(3) {
                    palette.push([ch[0], ch[1], ch[2]]);
                }
            }
            b"tRNS" => {
                trns.extend_from_slice(body);
            }
            b"IDAT" => {
                if idat.len().saturating_add(body.len()) > MAX_PNG_FILE_BYTES as usize {
                    return None;
                }
                idat.extend_from_slice(body);
            }
            b"IEND" => break,
            _ => {}
        }
        pos = body_end + 4;
    }

    if width == 0
        || height == 0
        || width > MAX_FALLBACK_DIM
        || height > MAX_FALLBACK_DIM
        || width.checked_mul(height)? > MAX_FALLBACK_PIXELS
        || interlace != 0
        || bit_depth != 8
        || idat.is_empty()
    {
        return None;
    }

    let bpp: usize = match color_type {
        0 | 3 => 1,
        2 => 3,
        4 => 2,
        6 => 4,
        _ => return None,
    };
    let row_bytes = width.checked_mul(bpp)?;
    let expected = height.checked_mul(row_bytes.checked_add(1)?)?;
    let raw = inflate_zlib(&idat, expected.saturating_add(1024)).ok()?;
    if raw.len() < expected {
        return None;
    }

    let mut prev = vec![0u8; row_bytes];
    let mut cur = vec![0u8; row_bytes];
    let mut rgba = Vec::with_capacity(width * height * 4);

    for y in 0..height {
        let src_off = y * (row_bytes + 1);
        let filter = raw[src_off];
        let scan = &raw[src_off + 1..src_off + 1 + row_bytes];
        match filter {
            0 => cur.copy_from_slice(scan),
            1 => {
                for i in 0..row_bytes {
                    let left = if i >= bpp { cur[i - bpp] } else { 0 };
                    cur[i] = scan[i].wrapping_add(left);
                }
            }
            2 => {
                for i in 0..row_bytes {
                    cur[i] = scan[i].wrapping_add(prev[i]);
                }
            }
            3 => {
                for i in 0..row_bytes {
                    let left = if i >= bpp { cur[i - bpp] as u16 } else { 0 };
                    let up = prev[i] as u16;
                    cur[i] = scan[i].wrapping_add(((left + up) >> 1) as u8);
                }
            }
            4 => {
                for i in 0..row_bytes {
                    let left = if i >= bpp { cur[i - bpp] } else { 0 };
                    let up = prev[i];
                    let ul = if i >= bpp { prev[i - bpp] } else { 0 };
                    cur[i] = scan[i].wrapping_add(paeth_predictor(left, up, ul));
                }
            }
            _ => return None,
        }

        match color_type {
            0 => {
                for &v in &cur {
                    rgba.extend_from_slice(&[v, v, v, 255]);
                }
            }
            2 => {
                for px in cur.chunks_exact(3) {
                    rgba.extend_from_slice(&[px[0], px[1], px[2], 255]);
                }
            }
            3 => {
                for &idx in &cur {
                    let [r, g, b] = palette.get(idx as usize).copied().unwrap_or([0, 0, 0]);
                    let a = trns.get(idx as usize).copied().unwrap_or(255);
                    rgba.extend_from_slice(&[r, g, b, a]);
                }
            }
            4 => {
                for px in cur.chunks_exact(2) {
                    rgba.extend_from_slice(&[px[0], px[0], px[0], px[1]]);
                }
            }
            6 => {
                rgba.extend_from_slice(&cur);
            }
            _ => return None,
        }
        std::mem::swap(&mut prev, &mut cur);
    }

    Some((rgba, width, height))
}

/// Compute a 64-bit dHash for an image file on disk.
/// Uses Apple ImageIO on macOS, falling back to pure-Rust PNG/BMP decoding.
/// Returns `None` immediately for cloud-evicted (`SF_DATALESS`) files without opening them.
pub fn dhash_file(path: &Path) -> Option<u64> {
    if crate::platform::is_file_dataless(path) {
        return None;
    }
    #[cfg(target_os = "macos")]
    {
        if let Some(gray) = crate::imageio::macos::decode_gray_9x8(path) {
            return Some(dhash_from_gray_9x8(&gray));
        }
    }
    let mut f = File::open(path).ok()?;
    let mut magic = [0u8; 8];
    let n = f.read(&mut magic).ok()?;
    drop(f);
    if n >= 8 && &magic == b"\x89PNG\r\n\x1a\n" {
        let (rgba, w, h) = decode_png_rgba(path)?;
        return dhash_from_rgba(&rgba, w, h, false);
    }
    if n >= 2 && &magic[0..2] == b"BM" {
        let (rgba, w, h) = decode_bmp_rgba(path)?;
        return dhash_from_rgba(&rgba, w, h, false);
    }
    None
}

// ============================================================================
// Multi-Band LSH Bucketing + Path-Compressed Union-Find Clustering
// ============================================================================

struct UnionFind {
    parent: Vec<usize>,
}

impl UnionFind {
    fn new(n: usize) -> Self {
        Self {
            parent: (0..n).collect(),
        }
    }

    fn find(&mut self, mut x: usize) -> usize {
        let mut root = x;
        while self.parent[root] != root {
            root = self.parent[root];
        }
        while self.parent[x] != root {
            let next = self.parent[x];
            self.parent[x] = root;
            x = next;
        }
        root
    }

    fn union(&mut self, a: usize, b: usize) {
        let ra = self.find(a);
        let rb = self.find(b);
        if ra != rb {
            self.parent[rb] = ra;
        }
    }
}

/// Compare two buckets of unique hashes (or a single bucket against itself) using dynamic
/// 6×8-bit sub-band splitting over the remaining 48 bits whenever bucket size exceeds
/// `BUCKET_SPLIT_THRESHOLD`, guaranteeing ZERO silent drops and avoiding `O(K^2)` blowups.
fn union_bucket_slice(
    members: &[usize],
    unique: &[(u64, usize)],
    excluded_band: usize,
    eff_t: u32,
    uf: &mut UnionFind,
) {
    if members.len() < 2 {
        return;
    }
    if members.len() <= BUCKET_SPLIT_THRESHOLD {
        for i in 0..members.len() {
            let (ha, rep_a) = unique[members[i]];
            for &mb in &members[i + 1..] {
                let (hb, rep_b) = unique[mb];
                if hamming(ha, hb) <= eff_t {
                    uf.union(rep_a, rep_b);
                }
            }
        }
        return;
    }

    // Dynamic split over the 6 remaining 8-bit sub-bands outside `excluded_band` (48 bits total).
    // Since 6 * 2 = 12 > MAX_THRESHOLD (7), any pair with hamming <= 7 shares at least one
    // 8-bit sub-band within <= 1 bit difference (and <= 0 bit difference for eff_t <= 5).
    let mut sub_shifts = [0u32; 6];
    let mut si = 0usize;
    for b in 0..4usize {
        if b == excluded_band {
            continue;
        }
        sub_shifts[si] = (b as u32) * 16;
        sub_shifts[si + 1] = (b as u32) * 16 + 8;
        si += 2;
    }

    let mut sub_buckets: [HashMap<u8, Vec<usize>>; 6] = Default::default();
    for &ui in members {
        let h = unique[ui].0;
        for s in 0..6 {
            let key = ((h >> sub_shifts[s]) & 0xFF) as u8;
            sub_buckets[s].entry(key).or_default().push(ui);
        }
    }

    let need_1bit_probe = eff_t >= 6;
    for s in 0..6 {
        let map = &sub_buckets[s];
        for (&key, list) in map {
            // Exact sub-bucket pairs
            for i in 0..list.len() {
                let (ha, rep_a) = unique[list[i]];
                for &mb in &list[i + 1..] {
                    let (hb, rep_b) = unique[mb];
                    if hamming(ha, hb) <= eff_t {
                        uf.union(rep_a, rep_b);
                    }
                }
            }
            // 1-bit probe across neighboring 8-bit sub-buckets when eff_t in {6, 7}
            if need_1bit_probe {
                for bit in 0..8u8 {
                    let neighbor = key ^ (1u8 << bit);
                    if neighbor <= key {
                        continue; // symmetric deduplication
                    }
                    if let Some(other) = map.get(&neighbor) {
                        for &ua in list {
                            let (ha, rep_a) = unique[ua];
                            for &ub in other {
                                let (hb, rep_b) = unique[ub];
                                if hamming(ha, hb) <= eff_t {
                                    uf.union(rep_a, rep_b);
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Cross-union two distinct 16-bit neighbor buckets `(list_a, list_b)` without silent drops.
fn union_bucket_pair(
    list_a: &[usize],
    list_b: &[usize],
    unique: &[(u64, usize)],
    excluded_band: usize,
    eff_t: u32,
    uf: &mut UnionFind,
) {
    if list_a.is_empty() || list_b.is_empty() {
        return;
    }
    if list_a.len().saturating_mul(list_b.len()) <= BUCKET_SPLIT_THRESHOLD * BUCKET_SPLIT_THRESHOLD {
        for &ua in list_a {
            let (ha, rep_a) = unique[ua];
            for &ub in list_b {
                let (hb, rep_b) = unique[ub];
                if hamming(ha, hb) <= eff_t {
                    uf.union(rep_a, rep_b);
                }
            }
        }
        return;
    }

    // Dynamic split on remaining 6×8-bit sub-bands (at least 1 sub-band has <= 1 bit diff since
    // 1 bit is already spent in `excluded_band`, leaving <= 6 bits across 6 sub-bands!).
    let mut sub_shifts = [0u32; 6];
    let mut si = 0usize;
    for b in 0..4usize {
        if b == excluded_band {
            continue;
        }
        sub_shifts[si] = (b as u32) * 16;
        sub_shifts[si + 1] = (b as u32) * 16 + 8;
        si += 2;
    }

    let (small, large) = if list_a.len() <= list_b.len() {
        (list_a, list_b)
    } else {
        (list_b, list_a)
    };
    let mut sub_index: [HashMap<u8, Vec<usize>>; 6] = Default::default();
    for &u in small {
        let h = unique[u].0;
        for s in 0..6 {
            let key = ((h >> sub_shifts[s]) & 0xFF) as u8;
            sub_index[s].entry(key).or_default().push(u);
        }
    }
    let need_1bit = eff_t >= 7; // remaining budget = eff_t - 1 <= 6 across 6 bands => 0-bit exact for eff_t <= 6!
    for &ub in large {
        let (hb, rep_b) = unique[ub];
        for s in 0..6 {
            let key = ((hb >> sub_shifts[s]) & 0xFF) as u8;
            if let Some(cands) = sub_index[s].get(&key) {
                for &ua in cands {
                    let (ha, rep_a) = unique[ua];
                    if hamming(ha, hb) <= eff_t {
                        uf.union(rep_a, rep_b);
                    }
                }
            }
            if need_1bit {
                for bit in 0..8u8 {
                    if let Some(cands) = sub_index[s].get(&(key ^ (1u8 << bit))) {
                        for &ua in cands {
                            let (ha, rep_a) = unique[ua];
                            if hamming(ha, hb) <= eff_t {
                                uf.union(rep_a, rep_b);
                            }
                        }
                    }
                }
            }
        }
    }
}

/// Partition a connected component so that every output cluster has true pairwise diameter `<= eff_t`
/// (anti-chaining guard: breaks `A-B-C-D` transitive chains into tight true near-duplicate cliques).
fn split_component_by_diameter(
    comp_locals: Vec<usize>,
    entries: &[(usize, u64)],
    eff_t: u32,
) -> Vec<Vec<usize>> {
    if comp_locals.len() < 2 {
        return Vec::new();
    }
    // Fast path: check if component already has diameter <= eff_t
    if comp_locals.len() == 2 {
        let h0 = entries[comp_locals[0]].1;
        let h1 = entries[comp_locals[1]].1;
        if hamming(h0, h1) <= eff_t {
            return vec![vec![entries[comp_locals[0]].0, entries[comp_locals[1]].0]];
        }
        return Vec::new();
    }

    // Group by unique hash inside this component first so identical hashes stay atomic.
    let mut by_h: Vec<(u64, Vec<usize>)> = Vec::new();
    let mut h_pos: HashMap<u64, usize> = HashMap::new();
    for &li in &comp_locals {
        let (item_idx, h) = entries[li];
        if let Some(&p) = h_pos.get(&h) {
            by_h[p].1.push(item_idx);
        } else {
            let p = by_h.len();
            h_pos.insert(h, p);
            by_h.push((h, vec![item_idx]));
        }
    }
    if by_h.len() == 1 {
        return vec![by_h.pop().unwrap().1];
    }

    // Fast diameter check across unique hashes in the component
    let mut already_clique = true;
    'outer: for i in 0..by_h.len() {
        let hi = by_h[i].0;
        for j in (i + 1)..by_h.len() {
            if hamming(hi, by_h[j].0) > eff_t {
                already_clique = false;
                break 'outer;
            }
        }
    }
    if already_clique {
        let mut all = Vec::with_capacity(comp_locals.len());
        for (_, items) in by_h {
            all.extend(items);
        }
        return vec![all];
    }

    // Chained component detected -> greedily extract maximum-support tight cliques (diameter <= eff_t)
    let mut remaining: Vec<usize> = (0..by_h.len()).collect();
    let mut out: Vec<Vec<usize>> = Vec::new();
    while !remaining.is_empty() {
        // Choose medoid with largest neighbor item weight within `<= eff_t`
        let mut best_pos = 0usize;
        let mut best_score = 0usize;
        for (ri, &u) in remaining.iter().enumerate() {
            let hu = by_h[u].0;
            let mut score = 0usize;
            for &v in &remaining {
                if hamming(hu, by_h[v].0) <= eff_t {
                    score += by_h[v].1.len();
                }
            }
            if score > best_score {
                best_score = score;
                best_pos = ri;
            }
        }
        let seed = remaining.swap_remove(best_pos);
        let seed_h = by_h[seed].0;
        let mut clique_hashes = vec![seed_h];
        let mut cluster_items = by_h[seed].1.clone();

        // Sort candidates closest to seed first so tightest neighbors join the clique
        let mut cands: Vec<(u32, usize)> = remaining
            .iter()
            .enumerate()
            .filter_map(|(ri, &v)| {
                let d = hamming(seed_h, by_h[v].0);
                if d <= eff_t { Some((d, ri)) } else { None }
            })
            .collect();
        cands.sort_unstable();

        let mut taken_indices: Vec<usize> = Vec::new();
        for (_, ri) in cands {
            let v = remaining[ri];
            let hv = by_h[v].0;
            if clique_hashes.iter().all(|&ch| hamming(ch, hv) <= eff_t) {
                clique_hashes.push(hv);
                cluster_items.extend_from_slice(&by_h[v].1);
                taken_indices.push(ri);
            }
        }
        // Remove taken from `remaining` in descending index order
        taken_indices.sort_unstable_by(|a, b| b.cmp(a));
        for ri in taken_indices {
            remaining.swap_remove(ri);
        }

        if cluster_items.len() >= 2 {
            out.push(cluster_items);
        }
    }
    out
}

/// Cluster `(item_idx, dhash)` pairs into tight near-duplicate groups whose pairwise
/// Hamming distance is `<= threshold` using:
/// 1) 4×16-bit LSH exact bucketing (`threshold <= 3`) + 1-bit multi-probe (`4..=7`)
///    (100% mathematical recall, zero `8×8` bucket explosion!).
/// 2) Dynamic 6×8-bit sub-band splitting on skewed buckets (`> 512`), NEVER silently dropping buckets.
/// 3) Post-Union-Find clique diameter verification eliminating transitive chaining false positives.
pub fn group_similar_hashes(entries: &[(usize, u64)], threshold: u32) -> Vec<Vec<usize>> {
    let n = entries.len();
    if n < 2 {
        return Vec::new();
    }
    let eff_t = threshold.min(MAX_THRESHOLD);
    let mut uf = UnionFind::new(n);

    // Group identical hashes first so identical / solid-color items merge in O(N).
    let mut by_hash: HashMap<u64, Vec<usize>> = HashMap::new();
    for (local_i, &(_, h)) in entries.iter().enumerate() {
        by_hash.entry(h).or_default().push(local_i);
    }
    for members in by_hash.values() {
        let first = members[0];
        for &other in &members[1..] {
            uf.union(first, other);
        }
    }

    if eff_t > 0 && by_hash.len() > 1 {
        let unique: Vec<(u64, usize)> = by_hash.iter().map(|(&h, v)| (h, v[0])).collect();
        let mut band_maps: [HashMap<u16, Vec<usize>>; 4] = Default::default();
        for (ui, &(h, _)) in unique.iter().enumerate() {
            for bi in 0..4usize {
                let seg = ((h >> (bi * 16)) & 0xFFFF) as u16;
                band_maps[bi].entry(seg).or_default().push(ui);
            }
        }

        let need_1bit_probe = eff_t >= 4;
        for bi in 0..4usize {
            let map = &band_maps[bi];
            for (&seg, members) in map {
                if members.len() >= 2 {
                    union_bucket_slice(members, &unique, bi, eff_t, &mut uf);
                }
                if need_1bit_probe {
                    for bit in 0..16u16 {
                        let neighbor = seg ^ (1u16 << bit);
                        if neighbor <= seg {
                            continue; // symmetric deduplication: visit each pair once
                        }
                        if let Some(other) = map.get(&neighbor) {
                            union_bucket_pair(members, other, &unique, bi, eff_t, &mut uf);
                        }
                    }
                }
            }
        }
    }

    let mut comps: HashMap<usize, Vec<usize>> = HashMap::new();
    for local_i in 0..n {
        let r = uf.find(local_i);
        comps.entry(r).or_default().push(local_i);
    }
    let mut groups = Vec::new();
    for comp in comps.into_values() {
        if comp.len() >= 2 {
            groups.extend(split_component_by_diameter(comp, entries, eff_t));
        }
    }
    groups
}

// ============================================================================
// Out-of-Library SQLite Cache (`STATE_DIR/phash/<lib_key>.sqlite`)
// with Seamless Legacy `.json` Import
// ============================================================================

#[derive(Debug, Clone, Serialize, Deserialize)]
struct LegacyPhashCacheEntry {
    size: u64,
    mtime_ns: i64,
    hash: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
struct LegacyPhashCacheDoc {
    version: u32,
    lib: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    library_id: Option<String>,
    items: HashMap<String, LegacyPhashCacheEntry>,
}

fn phash_cache_key(state_dir: &Path, lib: &Library) -> String {
    lib.library_id
        .clone()
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| stable_library_key_in(state_dir, &lib.path))
}

pub fn phash_cache_path(state_dir: &Path, lib: &Library) -> PathBuf {
    let key = phash_cache_key(state_dir, lib);
    state_dir.join("phash").join(format!("{key}.sqlite"))
}

fn legacy_phash_json_path(state_dir: &Path, lib: &Library) -> PathBuf {
    let key = phash_cache_key(state_dir, lib);
    state_dir.join("phash").join(format!("{key}.json"))
}

fn load_legacy_phash_json(json_file: &Path, lib: &Library) -> Vec<PhashDbRow> {
    let Ok(raw) = fs::read_to_string(json_file) else {
        return Vec::new();
    };
    let Ok(doc) = serde_json::from_str::<LegacyPhashCacheDoc>(&raw) else {
        return Vec::new();
    };
    if doc.version != PHASH_VERSION {
        return Vec::new();
    }
    let id_match = lib.library_id.is_some() && doc.library_id == lib.library_id;
    if !id_match && !same_path(Path::new(&doc.lib), &lib.path) {
        return Vec::new();
    }
    doc.items
        .into_iter()
        .filter_map(|(id, e)| {
            let h = parse_hash_hex(&e.hash)?;
            Some(PhashDbRow {
                item_id: id,
                size_bytes: e.size,
                mtime_ns: e.mtime_ns,
                dhash: h,
            })
        })
        .collect()
}

fn stat_size_mtime(path: &Path) -> Option<(u64, i64)> {
    let md = fs::metadata(path).ok()?;
    if !md.is_file() {
        return None;
    }
    let mtime_ns = stat_mtime_ns(&md) as i64;
    Some((md.len(), mtime_ns))
}

pub(crate) struct ComputedPhashes {
    pub hashes: Vec<(usize, u64)>,
    pub hash_by_idx: HashMap<usize, u64>,
    pub src_by_idx: HashMap<usize, PathBuf>,
    pub hashed: usize,
    pub cached: usize,
    pub skipped: usize,
    pub skipped_cloud_evicted: usize,
}

/// Compute (or reuse from incremental `STATE_DIR/phash/<lib_key>.sqlite` cache) 64-bit dHashes
/// for all eligible records in `lib`. Smoothly imports legacy `.json` cache if present.
/// When `mcp_context == true`, strictly excludes all `no_mcp()` items without hashing, counting, or leaking them.
pub(crate) fn compute_library_phashes(
    lib: &Library,
    min_size: u64,
    state_dir_override: Option<&Path>,
    mcp_context: bool,
) -> ComputedPhashes {
    let state_dir = state_dir_override
        .map(Path::to_path_buf)
        .or_else(|| lib.state_dir.clone())
        .unwrap_or_else(|| state_dir_default(None));
    let cache_db_path = phash_cache_path(&state_dir, lib);
    let mut db_opt = PhashCacheDb::open(&cache_db_path).ok();
    let mut cached_map: HashMap<String, (u64, i64, u64)> = db_opt
        .as_ref()
        .and_then(|db| db.load_all().ok())
        .unwrap_or_default();

    // Seamless one-time migration from legacy `.json` cache if SQLite is empty
    if cached_map.is_empty() {
        let legacy_json = legacy_phash_json_path(&state_dir, lib);
        if legacy_json.is_file() {
            let migrated = load_legacy_phash_json(&legacy_json, lib);
            if !migrated.is_empty() {
                if let Some(ref mut db) = db_opt {
                    let _ = db.upsert_batch(&migrated, None);
                }
                for r in migrated {
                    cached_map.insert(r.item_id, (r.size_bytes, r.mtime_ns, r.dhash));
                }
            }
        }
    }

    let alive_ids: HashSet<String> = lib
        .records
        .iter()
        .filter(|r| !r.is_deleted)
        .map(|r| r.id.clone())
        .collect();

    let mut hashes: Vec<(usize, u64)> = Vec::new();
    let mut hash_by_idx: HashMap<usize, u64> = HashMap::new();
    let mut src_by_idx: HashMap<usize, PathBuf> = HashMap::new();
    let mut to_hash: Vec<(usize, String, PathBuf, u64, i64)> = Vec::new();
    let mut cached = 0usize;
    let mut skipped = 0usize;
    let mut skipped_cloud_evicted = 0usize;

    for (idx, rec) in lib.records.iter().enumerate() {
        if rec.is_deleted {
            continue;
        }
        if mcp_context && lib.is_rec_mcp_hidden(rec) {
            continue;
        }
        let meta_sz = rec.size.unwrap_or(0).max(0) as u64;
        if meta_sz < min_size {
            continue;
        }
        let src_opt = rec
            .thumb
            .as_ref()
            .filter(|p| p.is_file() && !crate::platform::is_file_dataless(p))
            .or_else(|| {
                rec.original
                    .as_ref()
                    .filter(|p| p.is_file() && !crate::platform::is_file_dataless(p))
            });
        let Some(src) = src_opt else {
            let is_evicted = rec
                .original
                .as_ref()
                .is_some_and(|p| crate::platform::is_cloud_evicted_path(p))
                || rec
                    .thumb
                    .as_ref()
                    .is_some_and(|p| crate::platform::is_cloud_evicted_path(p));
            if is_evicted {
                skipped_cloud_evicted += 1;
            }
            skipped += 1;
            continue;
        };
        let Some((st_size, st_mtime_ns)) = stat_size_mtime(src) else {
            skipped += 1;
            continue;
        };
        if let Some(&(old_sz, old_mt, old_h)) = cached_map.get(&rec.id) {
            if old_sz == st_size && old_mt == st_mtime_ns {
                hashes.push((idx, old_h));
                hash_by_idx.insert(idx, old_h);
                src_by_idx.insert(idx, src.clone());
                cached += 1;
                continue;
            }
        }
        to_hash.push((idx, rec.id.clone(), src.clone(), st_size, st_mtime_ns));
    }

    let mut hashed = 0usize;
    let mut new_entries: Vec<PhashDbRow> = Vec::new();
    if !to_hash.is_empty() {
        let computed: Vec<Option<u64>> = to_hash
            .par_iter()
            .map(|(_, _, src, _, _)| dhash_file(src))
            .collect();
        for ((idx, id, src, st_size, st_mtime_ns), h_opt) in
            to_hash.into_iter().zip(computed.into_iter())
        {
            match h_opt {
                Some(h) => {
                    hashes.push((idx, h));
                    hash_by_idx.insert(idx, h);
                    src_by_idx.insert(idx, src);
                    new_entries.push(PhashDbRow {
                        item_id: id,
                        size_bytes: st_size,
                        mtime_ns: st_mtime_ns,
                        dhash: h,
                    });
                    hashed += 1;
                }
                None => {
                    skipped += 1;
                }
            }
        }
    }

    if let Some(ref mut db) = db_opt {
        let prune_opt = if !mcp_context && cached_map.keys().any(|k| !alive_ids.contains(k)) {
            Some(&alive_ids)
        } else {
            None
        };
        if !new_entries.is_empty() || prune_opt.is_some() {
            let _ = db.upsert_batch(&new_entries, prune_opt);
        }
    }

    ComputedPhashes {
        hashes,
        hash_by_idx,
        src_by_idx,
        hashed,
        cached,
        skipped,
        skipped_cloud_evicted,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn temp_dir(name: &str) -> PathBuf {
        let nanos = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let d = std::env::temp_dir().join(format!(
            "trove_phash_{name}_{}_{nanos}",
            std::process::id()
        ));
        fs::create_dir_all(&d).unwrap();
        d
    }

    use crate::test_support::{adler32, build_wave_bmp as build_bmp_gradient};

    fn zlib_stored(data: &[u8]) -> Vec<u8> {
        let mut out = vec![0x78, 0x01];
        let mut off = 0usize;
        while off < data.len() {
            let chunk = (data.len() - off).min(65535);
            let bfinal = if off + chunk >= data.len() { 1u8 } else { 0u8 };
            out.push(bfinal);
            let len = chunk as u16;
            out.extend_from_slice(&len.to_le_bytes());
            out.extend_from_slice(&(!len).to_le_bytes());
            out.extend_from_slice(&data[off..off + chunk]);
            off += chunk;
        }
        if data.is_empty() {
            out.extend_from_slice(&[1, 0, 0, 0xFF, 0xFF]);
        }
        out.extend_from_slice(&adler32(data).to_be_bytes());
        out
    }

    fn crc32(data: &[u8]) -> u32 {
        let mut c = 0xFFFF_FFFFu32;
        for &b in data {
            c ^= b as u32;
            for _ in 0..8 {
                c = if (c & 1) != 0 {
                    (c >> 1) ^ 0xEDB8_8320
                } else {
                    c >> 1
                };
            }
        }
        !c
    }

    fn build_png_rgba(w: u32, h: u32, rgba: &[u8]) -> Vec<u8> {
        fn chunk(ct: &[u8; 4], body: &[u8]) -> Vec<u8> {
            let mut v = Vec::with_capacity(12 + body.len());
            v.extend_from_slice(&(body.len() as u32).to_be_bytes());
            v.extend_from_slice(ct);
            v.extend_from_slice(body);
            let mut crc_in = Vec::with_capacity(4 + body.len());
            crc_in.extend_from_slice(ct);
            crc_in.extend_from_slice(body);
            v.extend_from_slice(&crc32(&crc_in).to_be_bytes());
            v
        }
        let mut png = b"\x89PNG\r\n\x1a\n".to_vec();
        let mut ihdr = Vec::with_capacity(13);
        ihdr.extend_from_slice(&w.to_be_bytes());
        ihdr.extend_from_slice(&h.to_be_bytes());
        ihdr.extend_from_slice(&[8, 6, 0, 0, 0]);
        png.extend_from_slice(&chunk(b"IHDR", &ihdr));
        let mut raw = Vec::with_capacity(h as usize * (1 + w as usize * 4));
        for y in 0..h as usize {
            raw.push(0); // None filter
            raw.extend_from_slice(&rgba[y * w as usize * 4..(y + 1) * w as usize * 4]);
        }
        let idat = zlib_stored(&raw);
        png.extend_from_slice(&chunk(b"IDAT", &idat));
        png.extend_from_slice(&chunk(b"IEND", &[]));
        png
    }

    #[test]
    fn dhash_matches_similar_images_and_rejects_different_images() {
        let dir = temp_dir("sim");
        let p_a = dir.join("a.bmp");
        let p_b = dir.join("b.bmp");
        let p_c = dir.join("c_inv.bmp");

        fs::write(&p_a, build_bmp_gradient(64, 64, 0, false)).unwrap();
        // Slightly brightness-shifted & resized version of the same scene
        fs::write(&p_b, build_bmp_gradient(48, 48, 8, false)).unwrap();
        // Inverted contrast -> very distant dHash
        fs::write(&p_c, build_bmp_gradient(64, 64, 0, true)).unwrap();

        let ha = dhash_file(&p_a).expect("hash a");
        let hb = dhash_file(&p_b).expect("hash b");
        let hc = dhash_file(&p_c).expect("hash c");

        assert!(
            hamming(ha, hb) <= 3,
            "similar images must have small hamming dist: ha={ha:016x} hb={hb:016x} d={}",
            hamming(ha, hb)
        );
        assert!(
            hamming(ha, hc) >= 20,
            "inverted image must be far: ha={ha:016x} hc={hc:016x} d={}",
            hamming(ha, hc)
        );

        // Verify pure-Rust BMP and PNG fallback decoders directly
        let (bmp_rgba, bw, bh) = decode_bmp_rgba(&p_a).expect("fallback bmp");
        assert_eq!((bw, bh), (64, 64));
        let h_fb_bmp = dhash_from_rgba(&bmp_rgba, bw, bh, false).unwrap();
        assert!(
            hamming(ha, h_fb_bmp) <= 3,
            "ImageIO vs fallback BMP mismatch: ha={ha:016x} h_fb_bmp={h_fb_bmp:016x} d={}",
            hamming(ha, h_fb_bmp)
        );

        let png_path = dir.join("a.png");
        fs::write(&png_path, build_png_rgba(64, 64, &bmp_rgba)).unwrap();
        let (png_rgba, pw, ph) = decode_png_rgba(&png_path).expect("fallback png");
        assert_eq!((pw, ph), (64, 64));
        assert_eq!(png_rgba, bmp_rgba);
        let h_png = dhash_file(&png_path).expect("hash png");
        assert!(hamming(ha, h_png) <= 2);

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn lsh_band_bucketing_clusters_within_threshold_for_4x16_and_8x8() {
        let base: u64 = 0x55AA_33CC_0F0F_F0F0;
        let near2 = base ^ (1 << 3) ^ (1 << 40); // dist = 2
        let near6 = base ^ 0b111111; // dist = 6
        let far = !base; // dist = 64

        let entries = vec![(0, base), (1, near2), (2, near6), (3, far), (4, base)];
        let g3 = group_similar_hashes(&entries, 3);
        assert_eq!(g3.len(), 1);
        let mut members3 = g3[0].clone();
        members3.sort_unstable();
        assert_eq!(members3, vec![0, 1, 4]);

        let g7 = group_similar_hashes(&entries, 7);
        assert_eq!(g7.len(), 1);
        let mut members7 = g7[0].clone();
        members7.sort_unstable();
        assert_eq!(members7, vec![0, 1, 2, 4]);
    }

    #[test]
    fn v080_multiprobe_skewed_bucket_split_and_anti_chaining() {
        // 1. Multi-probe: 7 bits distributed 2+2+2+1 across all four 16-bit bands -> ZERO exact 16-bit band match!
        let a: u64 = 0x1234_5678_9ABC_DEF0;
        let b: u64 = a
            ^ (0b11u64 << 0)
            ^ (0b11u64 << 16)
            ^ (0b11u64 << 32)
            ^ (0b1u64 << 48);
        assert_eq!(hamming(a, b), 7);
        let g = group_similar_hashes(&[(10, a), (20, b)], 7);
        assert_eq!(g.len(), 1);
        let mut m = g[0].clone();
        m.sort_unstable();
        assert_eq!(m, vec![10, 20]);

        // 2. Skewed bucket (> BUCKET_SPLIT_THRESHOLD = 512 items sharing band 0 = 0x0000) -> ZERO silent drop!
        let mut skewed: Vec<(usize, u64)> = Vec::new();
        for i in 0..700usize {
            // Spread upper 48 bits widely so they don't match each other, while band 0 is identical (0)
            let h = ((i as u64).wrapping_mul(0x9E37_79B9_7F4A) << 16) & !0xFFFFu64;
            skewed.push((i, h));
        }
        let target_a = skewed[50].1;
        let target_b = target_a ^ (1u64 << 20) ^ (1u64 << 40); // dist = 2, still shares band 0 == 0
        skewed.push((999, target_b));
        let sg = group_similar_hashes(&skewed, 3);
        assert!(
            sg.iter().any(|grp| grp.contains(&50) && grp.contains(&999)),
            "skewed bucket must dynamically split and never silently drop matching pair"
        );

        // 3. Anti-chaining clique diameter check: chain H0-H1-H2-H3 with step=3, d(H0, H3)=9
        let h0: u64 = 0x0000_0000_0000_0000;
        let h1: u64 = 0x0000_0000_0000_0007; // d(0,1)=3
        let h2: u64 = 0x0000_0000_0000_003F; // d(1,2)=3, d(0,2)=6
        let h3: u64 = 0x0000_0000_0000_01FF; // d(2,3)=3, d(0,3)=9
        let chain = vec![(0, h0), (1, h1), (2, h2), (3, h3)];
        let cg = group_similar_hashes(&chain, 3);
        let hash_lookup: HashMap<usize, u64> = chain.iter().copied().collect();
        for grp in &cg {
            for i in 0..grp.len() {
                for j in (i + 1)..grp.len() {
                    let d = hamming(hash_lookup[&grp[i]], hash_lookup[&grp[j]]);
                    assert!(
                        d <= 3,
                        "chained group violated clique diameter <= 3: d({},{}) = {d}",
                        grp[i],
                        grp[j]
                    );
                }
            }
        }
    }
}
