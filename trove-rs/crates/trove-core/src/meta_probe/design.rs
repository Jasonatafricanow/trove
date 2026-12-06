//! Design & creative container probes: PSD/PSB, Binary Plist (`bplist00`), Procreate,
//! OpenEXR, Radiance HDR, JSON (Design Tokens / Lottie / ComfyUI), Sketch/Fig/KRA, CLIP, Aseprite, dotLottie.

use serde_json::{json, Value};
use std::collections::HashSet;
use std::io::{Read, Seek, SeekFrom};
use trove_store::{AssetDomainMetaRow, CompoundHint};
use trove_types::taxonomy::{trait_bits, AssetDomain, AssetSubtype, CardGrammar};

use crate::record::{
    MEDIA_FLAG_ANIMATED, MEDIA_FLAG_HAS_AI, MEDIA_FLAG_HAS_ALPHA, MEDIA_FLAG_HDR,
    MEDIA_FLAG_WIDE_GAMUT,
};
use crate::zip_probe::{ZipArchiveIndex, MAX_ZIP_META_BYTES};

use super::ai::parse_comfyui_prompt_json;
use super::creative_tools::extract_comfyui_topology;
use super::image::parse_icc_profile_name;
use super::io::{
    decode_utf16be, merge_meta_json_fields, sanitize_rel_reference_path, truncate_utf8_prefix,
};
use super::{AiMeta, EmbeddedPreviewLoc, MediaMetaProbe, MediaMetaProbeV3};

pub(crate) const MAX_JSON_SNIFF_BYTES: usize = 2 * 1024 * 1024;
const MAX_PSD_RESOURCE_SCAN_BYTES: usize = 16 * 1024 * 1024;
const MAX_PSD_LAYER_SCAN_BYTES: usize = 4 * 1024 * 1024;
const MAX_CLIP_SCAN_BYTES: usize = 4 * 1024 * 1024;
pub(crate) const MAX_EXR_HEADER_BYTES: usize = 64 * 1024;

#[derive(Debug, Default)]
pub(crate) struct PsdProbeInfo {
    is_psb: bool,
    width: u32,
    height: u32,
    channels: u16,
    depth: u16,
    color_mode: u16,
    dpi: Option<f64>,
    layer_count: Option<u32>,
    artboard_count: u32,
}

pub(crate) fn probe_psd_from_reader<R: Read + Seek>(
    r: &mut R,
    base: &mut MediaMetaProbe,
) -> Option<PsdProbeInfo> {
    r.seek(SeekFrom::Start(0)).ok()?;
    let mut hdr = [0u8; 26];
    r.read_exact(&mut hdr).ok()?;
    if &hdr[0..4] != b"8BPS" {
        return None;
    }
    let version = u16::from_be_bytes([hdr[4], hdr[5]]);
    if version != 1 && version != 2 {
        return None;
    }
    let is_psb = version == 2;
    let channels = u16::from_be_bytes([hdr[12], hdr[13]]);
    let height = u32::from_be_bytes([hdr[14], hdr[15], hdr[16], hdr[17]]);
    let width = u32::from_be_bytes([hdr[18], hdr[19], hdr[20], hdr[21]]);
    let depth = u16::from_be_bytes([hdr[22], hdr[23]]);
    let color_mode = u16::from_be_bytes([hdr[24], hdr[25]]);

    if channels >= 4 && color_mode == 3 {
        base.media_flags |= MEDIA_FLAG_HAS_ALPHA;
    }
    if depth == 32 {
        base.media_flags |= MEDIA_FLAG_HDR;
    }

    let mut info = PsdProbeInfo {
        is_psb,
        width,
        height,
        channels,
        depth,
        color_mode,
        dpi: None,
        layer_count: None,
        artboard_count: 0,
    };

    // Section 2: Color Mode Data
    let mut len4 = [0u8; 4];
    if r.read_exact(&mut len4).is_err() {
        return Some(info);
    }
    let color_mode_len = u32::from_be_bytes(len4) as u64;
    let res_sec_off = 30u64.saturating_add(color_mode_len);
    if r.seek(SeekFrom::Start(res_sec_off)).is_err() {
        return Some(info);
    }

    // Section 3: Image Resources (`8BIM`)
    if r.read_exact(&mut len4).is_err() {
        return Some(info);
    }
    let res_len = u32::from_be_bytes(len4) as u64;
    let res_start = res_sec_off.saturating_add(4);
    let res_end = res_start.saturating_add(res_len);

    if res_len > 0 && res_len <= MAX_PSD_RESOURCE_SCAN_BYTES as u64 {
        let mut pos = res_start;
        let mut blocks = 0usize;
        while pos + 12 <= res_end && blocks < 1024 {
            blocks += 1;
            if r.seek(SeekFrom::Start(pos)).is_err() {
                break;
            }
            let mut blk = [0u8; 7];
            if r.read_exact(&mut blk).is_err() {
                break;
            }
            let sig = &blk[0..4];
            if !matches!(sig, b"8BIM" | b"8B64" | b"MeSa" | b"AgHg" | b"PHUT" | b"DCSR") {
                break;
            }
            let res_id = u16::from_be_bytes([blk[4], blk[5]]);
            let name_len = blk[6] as u64;
            let name_field_len = (1 + name_len + 1) & !1; // padded to even
            let sz_off = pos.saturating_add(6).saturating_add(name_field_len);
            if sz_off + 4 > res_end {
                break;
            }
            if r.seek(SeekFrom::Start(sz_off)).is_err() || r.read_exact(&mut len4).is_err() {
                break;
            }
            let data_sz = u32::from_be_bytes(len4) as u64;
            let data_off = sz_off.saturating_add(4);
            if data_off.saturating_add(data_sz) > res_end {
                break;
            }

            match res_id {
                // ResolutionInfo (1005)
                1005 if data_sz >= 8 => {
                    let mut rbuf = [0u8; 8];
                    if r.read_exact(&mut rbuf).is_ok() {
                        let h_res_fixed = u32::from_be_bytes([rbuf[0], rbuf[1], rbuf[2], rbuf[3]]);
                        let h_res_unit = u16::from_be_bytes([rbuf[4], rbuf[5]]);
                        let val = (h_res_fixed as f64) / 65536.0;
                        if val > 0.0 && val.is_finite() {
                            let dpi = if h_res_unit == 2 { val * 2.54 } else { val };
                            info.dpi = Some((dpi * 100.0).round() / 100.0);
                        }
                    }
                }
                // Embedded JPEG Thumbnail Resource (1036 = PS 5.0+, 1033 = PS 4.0)
                1036 | 1033 if data_sz > 28 && base.raw_preview_offset.is_none() => {
                    let mut th = [0u8; 30];
                    if r.read_exact(&mut th).is_ok() {
                        let fmt = u32::from_be_bytes([th[0], th[1], th[2], th[3]]);
                        let comp_sz = u32::from_be_bytes([th[20], th[21], th[22], th[23]]) as u64;
                        let max_jpeg = data_sz.saturating_sub(28);
                        if fmt == 1 && th[28] == 0xFF && th[29] == 0xD8 && max_jpeg >= 4 {
                            let jlen = if comp_sz >= 4 && comp_sz <= max_jpeg {
                                comp_sz
                            } else {
                                max_jpeg
                            };
                            base.raw_preview_offset = Some(data_off.saturating_add(28));
                            base.raw_preview_len = Some(jlen);
                        }
                    }
                }
                // ICC Profile (1039)
                1039 if data_sz >= 132 && data_sz <= 1024 * 1024 && base.color_profile.is_none() => {
                    let mut icc = vec![0u8; data_sz as usize];
                    if r.read_exact(&mut icc).is_ok() {
                        base.color_profile = parse_icc_profile_name(&icc);
                    }
                }
                _ => {}
            }

            let padded_data = (data_sz + 1) & !1;
            let next_pos = data_off.saturating_add(padded_data);
            if next_pos <= pos {
                break;
            }
            pos = next_pos;
        }
    }

    // Section 4: Layer & Mask Information (bounded scan for layer count + artboards `artb`/`artd`)
    if r.seek(SeekFrom::Start(res_end)).is_ok() {
        let lm_len = if is_psb {
            let mut b8 = [0u8; 8];
            if r.read_exact(&mut b8).is_ok() {
                u64::from_be_bytes(b8)
            } else {
                0
            }
        } else if r.read_exact(&mut len4).is_ok() {
            u32::from_be_bytes(len4) as u64
        } else {
            0
        };
        if lm_len >= 6 {
            let scan_sz = (lm_len as usize).min(MAX_PSD_LAYER_SCAN_BYTES);
            let mut buf = vec![0u8; scan_sz];
            let mut read_n = 0usize;
            while read_n < scan_sz {
                match r.read(&mut buf[read_n..]) {
                    Ok(0) => break,
                    Ok(k) => read_n += k,
                    Err(_) => break,
                }
            }
            let slice = &buf[..read_n];
            let layer_cnt_off = if is_psb { 8 } else { 4 };
            if slice.len() >= layer_cnt_off + 2 {
                let raw_cnt = i16::from_be_bytes([slice[layer_cnt_off], slice[layer_cnt_off + 1]]);
                info.layer_count = Some(raw_cnt.unsigned_abs() as u32);
            }
            // Count artboard layer blocks (`8BIMartb`, `8BIMartd`, `8B64artb`, `8B64artd`)
            let mut artboards = 0u32;
            let mut has_abdd = false;
            if slice.len() >= 8 {
                let mut i = 0usize;
                while i + 8 <= slice.len() {
                    let sig = &slice[i..i + 4];
                    if sig == b"8BIM" || sig == b"8B64" {
                        let key = &slice[i + 4..i + 8];
                        if key == b"artb" || key == b"artd" {
                            artboards = artboards.saturating_add(1);
                            i += 8;
                            continue;
                        } else if key == b"abdd" {
                            has_abdd = true;
                            i += 8;
                            continue;
                        }
                    }
                    i += 1;
                }
            }
            if artboards == 0 && has_abdd {
                artboards = 1;
            }
            info.artboard_count = artboards;
        }
    }

    Some(info)
}

// ----------------------------------------------------------------------------
// Pure-Rust Cycle-Safe `bplist00` Parser (Procreate `Document.archive`)
// ----------------------------------------------------------------------------

#[derive(Debug, Clone)]
#[allow(dead_code)]
enum BplistVal {
    Null,
    Bool(bool),
    Int(i64),
    Real(f64),
    Str(String),
    Uid(u64),
    Array(Vec<BplistVal>),
    Dict(Vec<(String, BplistVal)>),
}

struct BplistParser<'a> {
    data: &'a [u8],
    offset_int_size: usize,
    object_ref_size: usize,
    num_objects: usize,
    offset_table_offset: usize,
}

impl<'a> BplistParser<'a> {
    fn new(data: &'a [u8]) -> Option<Self> {
        if data.len() < 40 || &data[0..8] != b"bplist00" {
            return None;
        }
        let tr = &data[data.len() - 32..];
        let offset_int_size = tr[6] as usize;
        let object_ref_size = tr[7] as usize;
        if !matches!(offset_int_size, 1 | 2 | 4 | 8) || !matches!(object_ref_size, 1 | 2 | 4 | 8) {
            return None;
        }
        let num_objects = u64::from_be_bytes(tr[8..16].try_into().ok()?) as usize;
        let offset_table_offset = u64::from_be_bytes(tr[24..32].try_into().ok()?) as usize;
        if num_objects == 0 || num_objects > 65_536 {
            return None;
        }
        let table_bytes = num_objects.checked_mul(offset_int_size)?;
        let table_end = offset_table_offset.checked_add(table_bytes)?;
        if table_end > data.len() - 32 {
            return None;
        }
        Some(Self {
            data,
            offset_int_size,
            object_ref_size,
            num_objects,
            offset_table_offset,
        })
    }

    fn read_be_uint(&self, off: usize, size: usize) -> Option<u64> {
        let s = self.data.get(off..off.checked_add(size)?)?;
        let mut v = 0u64;
        for &b in s {
            v = (v << 8) | (b as u64);
        }
        Some(v)
    }

    fn object_offset(&self, idx: usize) -> Option<usize> {
        if idx >= self.num_objects {
            return None;
        }
        let pos = self.offset_table_offset.checked_add(idx.checked_mul(self.offset_int_size)?)?;
        let off = self.read_be_uint(pos, self.offset_int_size)? as usize;
        if off >= 8 && off < self.offset_table_offset {
            Some(off)
        } else {
            None
        }
    }

    fn read_len(&self, marker_low: u8, pos: usize) -> Option<(usize, usize)> {
        if marker_low != 0x0F {
            return Some((marker_low as usize, pos));
        }
        let int_marker = *self.data.get(pos)?;
        if (int_marker >> 4) != 0x01 {
            return None;
        }
        let byte_len = 1usize.checked_shl((int_marker & 0x0F) as u32)?;
        if byte_len > 8 {
            return None;
        }
        let v = self.read_be_uint(pos + 1, byte_len)? as usize;
        Some((v, pos + 1 + byte_len))
    }

    fn parse_object(
        &self,
        idx: usize,
        depth: usize,
        visiting: &mut HashSet<usize>,
        visits: &mut usize,
    ) -> Option<BplistVal> {
        const MAX_BPLIST_VISITS: usize = 8192;
        if depth > 16 || *visits >= MAX_BPLIST_VISITS || !visiting.insert(idx) {
            return None;
        }
        *visits += 1;
        let res = self.parse_object_inner(idx, depth, visiting, visits);
        visiting.remove(&idx);
        res
    }

    fn parse_object_inner(
        &self,
        idx: usize,
        depth: usize,
        visiting: &mut HashSet<usize>,
        visits: &mut usize,
    ) -> Option<BplistVal> {
        let off = self.object_offset(idx)?;
        let marker = *self.data.get(off)?;
        let hi = marker >> 4;
        let lo = marker & 0x0F;
        match hi {
            0x0 => match lo {
                0x0 => Some(BplistVal::Null),
                0x8 => Some(BplistVal::Bool(false)),
                0x9 => Some(BplistVal::Bool(true)),
                _ => Some(BplistVal::Null),
            },
            0x1 => {
                let sz = 1usize.checked_shl(lo as u32)?;
                if sz > 8 {
                    return None;
                }
                let raw = self.read_be_uint(off + 1, sz)?;
                Some(BplistVal::Int(raw as i64))
            }
            0x2 => {
                let sz = 1usize.checked_shl(lo as u32)?;
                match sz {
                    4 => {
                        let s = self.data.get(off + 1..off + 5)?;
                        Some(BplistVal::Real(f32::from_be_bytes([s[0], s[1], s[2], s[3]]) as f64))
                    }
                    8 => {
                        let s = self.data.get(off + 1..off + 9)?;
                        Some(BplistVal::Real(f64::from_be_bytes([
                            s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7],
                        ])))
                    }
                    _ => None,
                }
            }
            0x4 => {
                // Binary data: skip payload cleanly
                let (len, data_start) = self.read_len(lo, off + 1)?;
                let _ = self.data.get(data_start..data_start.checked_add(len)?)?;
                Some(BplistVal::Null)
            }
            0x5 => {
                let (len, s_start) = self.read_len(lo, off + 1)?;
                if len > 256 * 1024 {
                    return None;
                }
                let raw = self.data.get(s_start..s_start.checked_add(len)?)?;
                Some(BplistVal::Str(String::from_utf8_lossy(raw).into_owned()))
            }
            0x6 => {
                let (units, s_start) = self.read_len(lo, off + 1)?;
                let byte_len = units.checked_mul(2)?;
                if byte_len > 256 * 1024 {
                    return None;
                }
                let raw = self.data.get(s_start..s_start.checked_add(byte_len)?)?;
                Some(BplistVal::Str(decode_utf16be(raw)))
            }
            0x8 => {
                let sz = (lo as usize) + 1;
                if sz > 8 {
                    return None;
                }
                let uid = self.read_be_uint(off + 1, sz)?;
                Some(BplistVal::Uid(uid))
            }
            0xA => {
                let (cnt, arr_start) = self.read_len(lo, off + 1)?;
                if cnt > 4096 {
                    return None;
                }
                let mut out = Vec::with_capacity(cnt.min(256));
                for i in 0..cnt {
                    if *visits >= 8192 {
                        break;
                    }
                    let ref_off = arr_start.checked_add(i.checked_mul(self.object_ref_size)?)?;
                    let child = self.read_be_uint(ref_off, self.object_ref_size)? as usize;
                    if let Some(v) = self.parse_object(child, depth + 1, visiting, visits) {
                        out.push(v);
                    }
                }
                Some(BplistVal::Array(out))
            }
            0xD => {
                let (cnt, dict_start) = self.read_len(lo, off + 1)?;
                if cnt > 4096 {
                    return None;
                }
                let vals_start = dict_start.checked_add(cnt.checked_mul(self.object_ref_size)?)?;
                let mut out = Vec::with_capacity(cnt.min(64));
                for i in 0..cnt {
                    if *visits >= 8192 {
                        break;
                    }
                    let k_off = dict_start.checked_add(i.checked_mul(self.object_ref_size)?)?;
                    let v_off = vals_start.checked_add(i.checked_mul(self.object_ref_size)?)?;
                    let k_idx = self.read_be_uint(k_off, self.object_ref_size)? as usize;
                    let v_idx = self.read_be_uint(v_off, self.object_ref_size)? as usize;
                    if let Some(BplistVal::Str(k)) =
                        self.parse_object(k_idx, depth + 1, visiting, visits)
                    {
                        if let Some(v) = self.parse_object(v_idx, depth + 1, visiting, visits) {
                            out.push((k, v));
                        }
                    }
                }
                Some(BplistVal::Dict(out))
            }
            _ => Some(BplistVal::Null),
        }
    }

    fn parse_top(&self) -> Option<BplistVal> {
        let tr = &self.data[self.data.len() - 32..];
        let top_idx = u64::from_be_bytes(tr[16..24].try_into().ok()?) as usize;
        let mut visiting = HashSet::new();
        let mut visits = 0usize;
        self.parse_object(top_idx, 0, &mut visiting, &mut visits)
    }
}

fn bplist_dict_get<'a>(val: &'a BplistVal, key: &str) -> Option<&'a BplistVal> {
    if let BplistVal::Dict(entries) = val {
        for (k, v) in entries {
            if k == key {
                return Some(v);
            }
        }
    }
    None
}

fn parse_cgsize_braced(s: &str) -> Option<(u32, u32)> {
    let trimmed = s.trim().trim_start_matches('{').trim_end_matches('}');
    let (a, b) = trimmed.split_once(',')?;
    let wf: f64 = a.trim().parse().ok()?;
    let hf: f64 = b.trim().parse().ok()?;
    if wf.is_finite() && hf.is_finite() && wf > 0.0 && hf > 0.0 {
        Some((wf.round() as u32, hf.round() as u32))
    } else {
        None
    }
}

#[derive(Debug, Default)]
struct ProcreateArchiveMeta {
    width: Option<u32>,
    height: Option<u32>,
    layer_count: Option<usize>,
    video_enabled: bool,
}

fn resolve_bplist<'a>(objects: &'a [BplistVal], v: &'a BplistVal) -> Option<&'a BplistVal> {
    match v {
        BplistVal::Uid(u) => objects.get(*u as usize),
        other => Some(other),
    }
}

fn parse_procreate_document_archive(data: &[u8]) -> Option<ProcreateArchiveMeta> {
    let parser = BplistParser::new(data)?;
    let top = parser.parse_top()?;
    let objects = match bplist_dict_get(&top, "$objects")? {
        BplistVal::Array(arr) => arr,
        _ => return None,
    };
    let root_uid = bplist_dict_get(&top, "$top")
        .and_then(|t| bplist_dict_get(t, "root"))
        .and_then(|v| match v {
            BplistVal::Uid(u) => Some(*u as usize),
            _ => None,
        })
        .unwrap_or(1);
    let root = objects.get(root_uid)?;

    let mut out = ProcreateArchiveMeta::default();
    if let Some(sz_val) = bplist_dict_get(root, "size").and_then(|v| resolve_bplist(objects, v)) {
        if let BplistVal::Str(ref s) = sz_val {
            if let Some((w, h)) = parse_cgsize_braced(s) {
                out.width = Some(w);
                out.height = Some(h);
            }
        }
    }
    if let Some(layers_val) = bplist_dict_get(root, "layers").and_then(|v| resolve_bplist(objects, v)) {
        match layers_val {
            BplistVal::Array(arr) => out.layer_count = Some(arr.len()),
            BplistVal::Dict(_) => {
                if let Some(BplistVal::Array(ns_objs)) = bplist_dict_get(layers_val, "NS.objects") {
                    out.layer_count = Some(ns_objs.len());
                }
            }
            _ => {}
        }
    }
    if let Some(BplistVal::Bool(ve)) = bplist_dict_get(root, "videoEnabled") {
        out.video_enabled = *ve;
    }
    Some(out)
}

fn parse_png_ihdr_dims(bytes: &[u8]) -> Option<(u32, u32)> {
    if bytes.len() >= 24 && &bytes[0..8] == b"\x89PNG\r\n\x1a\n" && &bytes[12..16] == b"IHDR" {
        let w = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
        let h = u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]);
        if w > 0 && h > 0 {
            return Some((w, h));
        }
    }
    None
}

// ----------------------------------------------------------------------------
// OpenEXR (`76 2F 31 01`) & Radiance HDR (`#?RADIANCE` / `#?RGBE`) Probes
// ----------------------------------------------------------------------------

#[derive(Debug, Default)]
pub(crate) struct ExrHeaderInfo {
    pub(crate) width: Option<u32>,
    pub(crate) height: Option<u32>,
    channel_count: usize,
    layer_count: usize,
    has_alpha: bool,
    has_envmap: bool,
    envmap_mode: Option<u8>,
    is_multipart: bool,
    is_tiled: bool,
}

fn read_cstr_at(buf: &[u8], pos: &mut usize) -> Option<String> {
    let start = *pos;
    let rel_nul = buf.get(start..)?.iter().position(|&b| b == 0)?;
    let s = String::from_utf8_lossy(&buf[start..start + rel_nul]).into_owned();
    *pos = start + rel_nul + 1;
    Some(s)
}

pub(crate) fn parse_exr_header_bytes(bytes: &[u8]) -> Option<ExrHeaderInfo> {
    if bytes.len() < 16 || &bytes[0..4] != &[0x76, 0x2F, 0x31, 0x01] {
        return None;
    }
    let ver_flags = u32::from_le_bytes([bytes[4], bytes[5], bytes[6], bytes[7]]);
    let mut info = ExrHeaderInfo {
        is_tiled: (ver_flags & 0x0200) != 0,
        is_multipart: (ver_flags & 0x1000) != 0,
        ..Default::default()
    };

    let limit = bytes.len().min(MAX_EXR_HEADER_BYTES);
    let mut pos = 8usize;
    let mut attrs = 0usize;
    while pos < limit && attrs < 256 {
        attrs += 1;
        let name = read_cstr_at(&bytes[..limit], &mut pos)?;
        if name.is_empty() {
            break;
        }
        let attr_type = read_cstr_at(&bytes[..limit], &mut pos)?;
        if pos + 4 > limit {
            break;
        }
        let sz = u32::from_le_bytes([bytes[pos], bytes[pos + 1], bytes[pos + 2], bytes[pos + 3]]) as usize;
        pos += 4;
        if pos.checked_add(sz).is_none_or(|e| e > limit) {
            break;
        }
        let val = &bytes[pos..pos + sz];
        pos += sz;

        if name == "dataWindow" && attr_type == "box2i" && val.len() >= 16 {
            let x0 = i32::from_le_bytes([val[0], val[1], val[2], val[3]]);
            let y0 = i32::from_le_bytes([val[4], val[5], val[6], val[7]]);
            let x1 = i32::from_le_bytes([val[8], val[9], val[10], val[11]]);
            let y1 = i32::from_le_bytes([val[12], val[13], val[14], val[15]]);
            let w = (x1 as i64) - (x0 as i64) + 1;
            let h = (y1 as i64) - (y0 as i64) + 1;
            if w > 0 && h > 0 && w <= u32::MAX as i64 && h <= u32::MAX as i64 {
                info.width = Some(w as u32);
                info.height = Some(h as u32);
            }
        } else if name == "channels" && attr_type == "chlist" {
            let mut cpos = 0usize;
            let mut layers: HashSet<String> = HashSet::new();
            while cpos < val.len() {
                if val[cpos] == 0 {
                    break;
                }
                let Some(cname) = read_cstr_at(val, &mut cpos) else {
                    break;
                };
                if cpos + 16 > val.len() {
                    break;
                }
                cpos += 16;
                info.channel_count += 1;
                if cname.eq_ignore_ascii_case("a") || cname.ends_with(".A") || cname.ends_with(".a") {
                    info.has_alpha = true;
                }
                let layer = match cname.rsplit_once('.') {
                    Some((l, _)) => l.to_string(),
                    None => String::new(),
                };
                layers.insert(layer);
            }
            info.layer_count = layers.len();
        } else if name == "envmap" && !val.is_empty() {
            info.has_envmap = true;
            info.envmap_mode = Some(val[0]);
        }
    }
    Some(info)
}

pub(crate) fn parse_radiance_hdr_dims(bytes: &[u8]) -> Option<(u32, u32)> {
    if bytes.len() < 16 || (!bytes.starts_with(b"#?RADIANCE") && !bytes.starts_with(b"#?RGBE")) {
        return None;
    }
    let slice = &bytes[..bytes.len().min(4096)];
    let text = String::from_utf8_lossy(slice);
    let mut after_blank = false;
    for line in text.lines() {
        let trimmed = line.trim();
        if !after_blank {
            if trimmed.is_empty() {
                after_blank = true;
            }
            continue;
        }
        // Resolution line: e.g. `-Y 1024 +X 2048`
        let parts: Vec<&str> = trimmed.split_whitespace().collect();
        if parts.len() == 4 {
            let a = parts[0];
            let av = parts[1].parse::<u32>().ok()?;
            let b = parts[2];
            let bv = parts[3].parse::<u32>().ok()?;
            let (w, h) = if (a == "-Y" || a == "+Y") && (b == "+X" || b == "-X") {
                (bv, av)
            } else if (a == "-X" || a == "+X") && (b == "+Y" || b == "-Y") {
                (av, bv)
            } else {
                return None;
            };
            if w > 0 && h > 0 {
                return Some((w, h));
            }
        }
        break;
    }
    None
}

fn filename_hints_hdri(file_name: Option<&str>) -> bool {
    let Some(name) = file_name else {
        return false;
    };
    let low = name.to_ascii_lowercase();
    low.contains("hdri")
        || low.contains("envmap")
        || low.contains("_env")
        || low.contains("-env")
        || low.contains("equirect")
        || low.contains("latlong")
        || low.contains("skydome")
        || low.contains("ibl")
        || low.contains("360")
}

// ----------------------------------------------------------------------------
// Phase 0 `.json` 4-Way Content Sniffer
// ----------------------------------------------------------------------------


fn scan_design_tokens_node(
    val: &Value,
    depth: usize,
    nodes_visited: &mut usize,
    dtcg_tokens: &mut usize,
    typed_tokens: &mut usize,
    token_types: &mut HashSet<String>,
    sample_colors: &mut Vec<String>,
) {
    if depth > 12 || *nodes_visited >= 2048 {
        return;
    }
    *nodes_visited += 1;
    let Some(obj) = val.as_object() else {
        return;
    };
    if let Some(v) = obj.get("$value") {
        *dtcg_tokens += 1;
        if let Some(t) = obj.get("$type").and_then(Value::as_str) {
            *typed_tokens += 1;
            if token_types.len() < 16 {
                token_types.insert(t.to_ascii_lowercase());
            }
        }
        if let Some(s) = v.as_str() {
            let trimmed = s.trim();
            if trimmed.starts_with('#')
                && (trimmed.len() == 4 || trimmed.len() == 7 || trimmed.len() == 9)
                && sample_colors.len() < 16
            {
                sample_colors.push(trimmed.to_string());
            }
        }
        return;
    }
    for (k, child) in obj {
        if k.starts_with('$') {
            continue;
        }
        scan_design_tokens_node(
            child,
            depth + 1,
            nodes_visited,
            dtcg_tokens,
            typed_tokens,
            token_types,
            sample_colors,
        );
        if *nodes_visited >= 2048 {
            break;
        }
    }
}


pub(crate) fn probe_json_content_v3(bytes: &[u8], out: &mut MediaMetaProbeV3) {
    let slice = if bytes.len() > MAX_JSON_SNIFF_BYTES {
        &bytes[..MAX_JSON_SNIFF_BYTES]
    } else {
        bytes
    };
    let text = match std::str::from_utf8(slice) {
        Ok(s) => s,
        Err(_) => return,
    };
    let trimmed = text.trim_start_matches('\u{feff}').trim();
    if trimmed.is_empty() {
        return;
    }

    let Ok(val) = serde_json::from_str::<Value>(trimmed) else {
        // Still record as code snippet json
        out.domain = AssetDomain::TextCode;
        out.subtype = AssetSubtype::CodeSnippet;
        out.card_grammar = CardGrammar::CodeSnippet;
        out.traits |= trait_bits::CODE_SNIPPET | trait_bits::READABLE_TEXT;
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.code_lang = Some("json".to_string());
        return;
    };

    if let Some(obj) = val.as_object() {
        // 1. Lottie JSON (7 required keys: v, fr, ip, op, w, h, layers)
        let is_lottie = obj.get("v").and_then(Value::as_str).is_some_and(|s| !s.is_empty())
            && obj.get("fr").and_then(Value::as_f64).is_some_and(|f| f.is_finite() && f > 0.0)
            && obj.get("ip").and_then(Value::as_f64).is_some_and(f64::is_finite)
            && obj.get("op").and_then(Value::as_f64).is_some_and(f64::is_finite)
            && obj.get("w").and_then(Value::as_f64).is_some_and(|w| w.is_finite() && w > 0.0)
            && obj.get("h").and_then(Value::as_f64).is_some_and(|h| h.is_finite() && h > 0.0)
            && obj.get("layers").and_then(Value::as_array).is_some();
        if is_lottie {
            let v = obj["v"].as_str().unwrap_or("");
            let fr = obj["fr"].as_f64().unwrap_or(30.0);
            let ip = obj["ip"].as_f64().unwrap_or(0.0);
            let op = obj["op"].as_f64().unwrap_or(ip);
            let w = obj["w"].as_f64().unwrap_or(0.0).round().clamp(1.0, 65_536.0) as u32;
            let h = obj["h"].as_f64().unwrap_or(0.0).round().clamp(1.0, 65_536.0) as u32;
            let layers = obj["layers"].as_array().map(|a| a.len()).unwrap_or(0);
            let span_frames = (op - ip).max(0.0);
            let frames = (span_frames.max(1.0).round() as u32).max(1);
            let duration_sec = if fr > 0.0 && span_frames > 0.0 {
                Some(((span_frames / fr) * 1000.0).round() / 1000.0)
            } else {
                None
            };
            out.domain = AssetDomain::MotionVideo;
            out.subtype = AssetSubtype::InteractiveMotion;
            out.card_grammar = CardGrammar::VisualCanvas;
            out.traits = (out.traits & !(trait_bits::CODE_SNIPPET | trait_bits::READABLE_TEXT))
                | trait_bits::ANIMATED
                | trait_bits::INTERACTIVE_MOTION
                | trait_bits::SANDBOX_ACTIVE;
            out.width = Some(w);
            out.height = Some(h);
            out.duration_sec = duration_sec;
            out.base.frame_count = frames;
            if frames > 1 {
                out.base.media_flags |= MEDIA_FLAG_ANIMATED;
            }
            let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
            dm.meta_json = Some(
                json!({
                    "format": "lottie",
                    "version": v,
                    "width": w,
                    "height": h,
                    "fps": fr,
                    "frames": frames,
                    "duration": duration_sec,
                    "layers": layers,
                })
                .to_string(),
            );
            return;
        }

        // 2. ComfyUI Workflow UI Graph (`nodes` array + `links` array) or ComfyUI API Prompt (`class_type` + `inputs`)
        let is_comfy_ui_graph = obj.get("nodes").and_then(Value::as_array).is_some()
            && obj.get("links").and_then(Value::as_array).is_some();
        let is_comfy_api = !is_comfy_ui_graph
            && !obj.is_empty()
            && obj.values().take(16).any(|v| {
                v.as_object().is_some_and(|n| {
                    n.get("class_type").and_then(Value::as_str).is_some()
                        && n.get("inputs").and_then(Value::as_object).is_some()
                })
            });
        if is_comfy_ui_graph || is_comfy_api {
            if is_comfy_api {
                if let Some(ai) = parse_comfyui_prompt_json(trimmed, None) {
                    if !ai.prompt.is_empty() {
                        out.extracted_text = Some(truncate_utf8_prefix(&ai.prompt, 4096));
                    }
                    out.base.ai = Some(ai);
                    out.base.media_flags |= MEDIA_FLAG_HAS_AI;
                }
            } else {
                out.base.ai = Some(AiMeta {
                    generator: Some("comfyui".to_string()),
                    workflow_json: Some(trimmed.to_string()),
                    ..Default::default()
                });
                out.base.media_flags |= MEDIA_FLAG_HAS_AI;
            }
            out.domain = AssetDomain::CreativeAi;
            out.subtype = AssetSubtype::WorkflowGraph;
            out.card_grammar = CardGrammar::CodeSnippet;
            out.traits = (out.traits & !trait_bits::CODE_SNIPPET)
                | trait_bits::WORKFLOW_GRAPH
                | trait_bits::HAS_AI_META
                | trait_bits::READABLE_TEXT;
            let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
            dm.code_lang = Some("json".to_string());
            let topo = extract_comfyui_topology(obj, is_comfy_ui_graph);
            dm.meta_json = Some(topo.to_string());
            return;
        }

        // 3. Sprite Sheet / Texture Atlas (`frames` obj/arr + `meta.image` string)
        let sprite_image = obj
            .get("meta")
            .and_then(Value::as_object)
            .and_then(|m| m.get("image"))
            .and_then(Value::as_str)
            .and_then(sanitize_rel_reference_path);
        let sprite_frames = obj.get("frames").and_then(|f| match f {
            Value::Object(m) if !m.is_empty() => Some(m.len()),
            Value::Array(a) if !a.is_empty() => Some(a.len()),
            _ => None,
        });
        if let (Some(img_rel), Some(fc)) = (sprite_image, sprite_frames) {
            out.domain = AssetDomain::Visual2d;
            out.subtype = AssetSubtype::SpriteAtlas;
            out.card_grammar = CardGrammar::VisualCanvas;
            out.traits = (out.traits & !(trait_bits::CODE_SNIPPET | trait_bits::READABLE_TEXT))
                | trait_bits::SPRITE_SHEET;
            if fc > 1 {
                out.traits |= trait_bits::ANIMATED;
                out.base.frame_count = fc.min(u32::MAX as usize) as u32;
                out.base.media_flags |= MEDIA_FLAG_ANIMATED;
            }
            if let Some(sz) = obj.get("meta").and_then(|m| m.get("size")).and_then(Value::as_object) {
                if let (Some(w), Some(h)) = (
                    sz.get("w").and_then(Value::as_u64),
                    sz.get("h").and_then(Value::as_u64),
                ) {
                    if w > 0 && h > 0 {
                        out.width = Some(w.min(u32::MAX as u64) as u32);
                        out.height = Some(h.min(u32::MAX as u64) as u32);
                    }
                }
            }
            let hint = out.compound_hint.get_or_insert_with(CompoundHint::default);
            hint.referenced_rel_paths.push(img_rel.clone());
            let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
            dm.meta_json = Some(
                json!({
                    "format": "sprite_atlas",
                    "image": img_rel,
                    "frameCount": fc,
                })
                .to_string(),
            );
            return;
        }

        // 4. W3C Design Tokens (`$value` + `$type`)
        let mut visited = 0usize;
        let mut dtcg_tokens = 0usize;
        let mut typed_tokens = 0usize;
        let mut token_types = HashSet::new();
        let mut sample_colors = Vec::new();
        scan_design_tokens_node(
            &val,
            0,
            &mut visited,
            &mut dtcg_tokens,
            &mut typed_tokens,
            &mut token_types,
            &mut sample_colors,
        );
        let schema_is_tokens = obj
            .get("$schema")
            .and_then(Value::as_str)
            .is_some_and(|s| s.to_ascii_lowercase().contains("token"));
        if (dtcg_tokens >= 1 && (typed_tokens >= 1 || schema_is_tokens)) || dtcg_tokens >= 2 {
            out.domain = AssetDomain::CreativeAi;
            out.subtype = AssetSubtype::DesignTokens;
            out.card_grammar = CardGrammar::SwatchAtom;
            out.traits = (out.traits & !trait_bits::CODE_SNIPPET)
                | trait_bits::DESIGN_TOKENS
                | trait_bits::PALETTE_SWATCH
                | trait_bits::READABLE_TEXT;
            let mut types_sorted: Vec<String> = token_types.into_iter().collect();
            types_sorted.sort();
            let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
            dm.code_lang = Some("json".to_string());
            dm.meta_json = Some(
                json!({
                    "format": "design_tokens",
                    "tokenCount": dtcg_tokens,
                    "types": types_sorted,
                    "sampleColors": sample_colors,
                })
                .to_string(),
            );
            out.extracted_text = Some(truncate_utf8_prefix(trimmed, 4096));
            return;
        }
    }

    // 5. Fallback: Plain JSON -> D7 CodeSnippet
    out.domain = AssetDomain::TextCode;
    out.subtype = AssetSubtype::CodeSnippet;
    out.card_grammar = CardGrammar::CodeSnippet;
    out.traits |= trait_bits::CODE_SNIPPET | trait_bits::READABLE_TEXT;
    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    dm.code_lang = Some("json".to_string());
    out.extracted_text = Some(truncate_utf8_prefix(trimmed, 4096));
}

// ----------------------------------------------------------------------------
// Phase 1 D1 ZIP-based & Binary Plane Probes (Procreate / Sketch / Fig / Krita / CSP / Aseprite)
// ----------------------------------------------------------------------------

pub(crate) fn probe_zip_design_container<R: Read + Seek>(
    r: &mut R,
    ext_low: &str,
    out: &mut MediaMetaProbeV3,
) {
    let Ok(idx) = ZipArchiveIndex::from_reader(r) else {
        return;
    };

    // Procreate (`.procreate`): QuickLook/Thumbnail.png + Document.archive (bplist00) + video/* Timelapse
    let has_doc_archive = idx.find_ignore_case("Document.archive").is_some();
    if ext_low == "procreate" || has_doc_archive {
        out.domain = AssetDomain::Visual2d;
        out.subtype = AssetSubtype::IllustrationSource;
        out.card_grammar = CardGrammar::VisualCanvas;
        out.traits |= trait_bits::HAS_ALPHA;

        if let Some(thumb) = idx
            .find_ignore_case("QuickLook/Thumbnail.png")
            .or_else(|| idx.find_ignore_case("Thumbnail.png"))
            .cloned()
        {
            out.embedded_preview = Some(EmbeddedPreviewLoc::ZipEntry {
                entry: thumb.name.clone(),
                mime: Some("image/png".to_string()),
                uncompressed_size: Some(thumb.uncompressed_size),
            });
            if thumb.uncompressed_size <= MAX_ZIP_META_BYTES as u64 {
                if let Ok(tb) = idx.read_entry_from_reader(r, &thumb, MAX_ZIP_META_BYTES) {
                    if let Some((tw, th)) = parse_png_ihdr_dims(&tb) {
                        out.width = Some(tw);
                        out.height = Some(th);
                    }
                }
            }
        }

        let has_video_dir = idx.entries().iter().any(|e| {
            let low = e.name.to_ascii_lowercase();
            low.starts_with("video/") && e.uncompressed_size > 0
        });
        if has_video_dir {
            out.traits |= trait_bits::HAS_TIMELAPSE;
        }

        let mut layer_count: Option<usize> = None;
        if let Some(doc_entry) = idx.find_ignore_case("Document.archive").cloned() {
            if let Ok(doc_bytes) = idx.read_entry_from_reader(r, &doc_entry, MAX_ZIP_META_BYTES) {
                if let Some(pm) = parse_procreate_document_archive(&doc_bytes) {
                    if pm.width.is_some() && pm.height.is_some() {
                        out.width = pm.width;
                        out.height = pm.height;
                    }
                    layer_count = pm.layer_count;
                }
            }
        }

        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.meta_json = Some(
            json!({
                "format": "procreate",
                "layerCount": layer_count,
                "hasTimelapse": has_video_dir,
            })
            .to_string(),
        );
        return;
    }

    // Krita (`.kra`): mergedimage.png / preview.png + maindoc.xml
    if ext_low == "kra" || idx.find_ignore_case("maindoc.xml").is_some() {
        out.domain = AssetDomain::Visual2d;
        out.subtype = AssetSubtype::IllustrationSource;
        out.card_grammar = CardGrammar::VisualCanvas;
        out.traits |= trait_bits::HAS_ALPHA;

        if let Some(prev) = idx
            .find_ignore_case("mergedimage.png")
            .or_else(|| idx.find_ignore_case("preview.png"))
        {
            out.embedded_preview = Some(EmbeddedPreviewLoc::ZipEntry {
                entry: prev.name.clone(),
                mime: Some("image/png".to_string()),
                uncompressed_size: Some(prev.uncompressed_size),
            });
        }
        if let Some(doc_entry) = idx.find_ignore_case("maindoc.xml").cloned() {
            if let Ok(xml_bytes) = idx.read_entry_from_reader(r, &doc_entry, MAX_ZIP_META_BYTES) {
                let xml = String::from_utf8_lossy(&xml_bytes);
                if let Some(img_pos) = xml.find("<IMAGE") {
                    let rest = &xml[img_pos..];
                    if let Some(gt) = rest.find('>') {
                        let tag = &rest[..gt];
                        let extract_attr = |attr: &str| -> Option<String> {
                            let needle = format!("{attr}=\"");
                            let s = tag.find(&needle)? + needle.len();
                            let e = tag[s..].find('"')?;
                            Some(tag[s..s + e].to_string())
                        };
                        if let (Some(ws), Some(hs)) = (extract_attr("width"), extract_attr("height")) {
                            if let (Ok(w), Ok(h)) = (ws.parse::<u32>(), hs.parse::<u32>()) {
                                if w > 0 && h > 0 {
                                    out.width = Some(w);
                                    out.height = Some(h);
                                }
                            }
                        }
                        if let Some(cs) = extract_attr("colorspacename") {
                            if cs.to_ascii_uppercase().contains("CMYK") {
                                out.traits |= trait_bits::CMYK_PRINT;
                            }
                        }
                    }
                }
            }
        }
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.meta_json = Some(json!({ "format": "krita" }).to_string());
        return;
    }

    // Sketch (`.sketch`) & Figma local (`.fig`)
    if ext_low == "sketch"
        || ext_low == "fig"
        || idx.find_ignore_case("previews/preview.png").is_some()
        || idx.find_ignore_case("canvas.fig").is_some()
    {
        out.domain = AssetDomain::Visual2d;
        out.subtype = AssetSubtype::DesignSource;
        out.card_grammar = CardGrammar::VisualCanvas;
        out.traits |= trait_bits::HAS_ALPHA;

        if let Some(prev) = idx
            .find_ignore_case("previews/preview.png")
            .or_else(|| idx.find_ignore_case("thumbnail.png"))
            .or_else(|| idx.find_ignore_case("preview.png"))
            .cloned()
        {
            out.embedded_preview = Some(EmbeddedPreviewLoc::ZipEntry {
                entry: prev.name.clone(),
                mime: Some("image/png".to_string()),
                uncompressed_size: Some(prev.uncompressed_size),
            });
            if prev.uncompressed_size <= MAX_ZIP_META_BYTES as u64 {
                if let Ok(pb) = idx.read_entry_from_reader(r, &prev, MAX_ZIP_META_BYTES) {
                    if let Some((pw, ph)) = parse_png_ihdr_dims(&pb) {
                        out.width = Some(pw);
                        out.height = Some(ph);
                    }
                }
            }
        }

        let mut page_count = 0usize;
        let mut artboard_count = 0usize;
        let mut fonts: Vec<String> = Vec::new();
        let is_fig = ext_low == "fig" || idx.find_ignore_case("canvas.fig").is_some();

        if let Some(meta_entry) = idx.find_ignore_case("meta.json").cloned() {
            if let Ok(mb) = idx.read_entry_from_reader(r, &meta_entry, MAX_ZIP_META_BYTES) {
                if let Ok(Value::Object(mobj)) = serde_json::from_slice::<Value>(&mb) {
                    if let Some(Value::Object(pages)) = mobj.get("pagesAndArtboards") {
                        page_count = pages.len();
                        for pval in pages.values() {
                            if let Some(ab) = pval.get("artboards").and_then(Value::as_object) {
                                artboard_count += ab.len();
                            }
                        }
                    }
                    if let Some(farr) = mobj.get("fonts").and_then(Value::as_array) {
                        for fv in farr.iter().take(64) {
                            if let Some(fs) = fv.as_str() {
                                let clean = fs.trim();
                                if !clean.is_empty() {
                                    fonts.push(clean.to_string());
                                }
                            }
                        }
                    }
                }
            }
        }

        let total_boards = artboard_count.max(page_count);
        if total_boards >= 2 {
            out.traits |= trait_bits::MULTI_ARTBOARD;
        }
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        if total_boards > 0 {
            dm.page_count = Some(total_boards as i64);
        }
        dm.meta_json = Some(
            json!({
                "format": if is_fig { "fig" } else { "sketch" },
                "pages": page_count,
                "artboards": artboard_count,
                "fonts": fonts,
            })
            .to_string(),
        );
    }
}

/// Scan bounded prefix of a Clip Studio Paint (`.clip`) file for an embedded valid PNG preview.
pub(crate) fn probe_clip_embedded_png<R: Read + Seek>(r: &mut R, out: &mut MediaMetaProbeV3) {
    if r.seek(SeekFrom::Start(0)).is_err() {
        return;
    }
    let mut buf = vec![0u8; MAX_CLIP_SCAN_BYTES];
    let mut n = 0usize;
    while n < buf.len() {
        match r.read(&mut buf[n..]) {
            Ok(0) => break,
            Ok(k) => n += k,
            Err(_) => break,
        }
    }
    let data = &buf[..n];
    const PNG_SIG: &[u8; 8] = b"\x89PNG\r\n\x1a\n";
    let mut search_from = 0usize;
    while let Some(rel) = data[search_from..].windows(8).position(|w| w == PNG_SIG) {
        let start = search_from + rel;
        if let Some((w, h)) = parse_png_ihdr_dims(&data[start..]) {
            // Walk PNG chunks cleanly to locate exact `IEND` boundary
            let mut pos = start + 8;
            let mut found_end: Option<usize> = None;
            let mut chunks = 0usize;
            while pos + 12 <= data.len() && chunks < 4096 {
                chunks += 1;
                let clen = u32::from_be_bytes([data[pos], data[pos + 1], data[pos + 2], data[pos + 3]]) as usize;
                let ctype = &data[pos + 4..pos + 8];
                let Some(next) = pos.checked_add(12).and_then(|v| v.checked_add(clen)) else {
                    break;
                };
                if next > data.len() {
                    break;
                }
                if ctype == b"IEND" {
                    found_end = Some(next);
                    break;
                }
                pos = next;
            }
            if let Some(end) = found_end {
                let png_len = (end - start) as u64;
                if png_len >= 32 && png_len <= 16 * 1024 * 1024 {
                    out.width = Some(w);
                    out.height = Some(h);
                    out.base.raw_preview_offset = Some(start as u64);
                    out.base.raw_preview_len = Some(png_len);
                    out.embedded_preview = Some(EmbeddedPreviewLoc::ByteRange {
                        offset: start as u64,
                        length: png_len,
                        mime: Some("image/png".to_string()),
                    });
                    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
                    dm.meta_json = Some(json!({ "format": "clip" }).to_string());
                    return;
                }
            }
        }
        search_from = start + 8;
    }
}

/// Probe Aseprite (`0xA5E0` at offset 4..6) vs Adobe Swatch Exchange (`ASEF` at 0..4).
pub(crate) fn probe_ase_or_aseprite_bytes(bytes: &[u8], out: &mut MediaMetaProbeV3) {
    if bytes.len() >= 12 && &bytes[0..4] == b"ASEF" {
        super::creative_tools::probe_ase_swatch_bytes(bytes, out);
        return;
    }
    if bytes.len() >= 16 && u16::from_le_bytes([bytes[4], bytes[5]]) == 0xA5E0 {
        let frames = u16::from_le_bytes([bytes[6], bytes[7]]) as u32;
        let w = u16::from_le_bytes([bytes[8], bytes[9]]) as u32;
        let h = u16::from_le_bytes([bytes[10], bytes[11]]) as u32;
        let depth = u16::from_le_bytes([bytes[12], bytes[13]]);
        out.domain = AssetDomain::Visual2d;
        out.subtype = AssetSubtype::PixelArt;
        out.card_grammar = CardGrammar::VisualCanvas;
        out.traits = (out.traits & !trait_bits::PALETTE_SWATCH)
            | trait_bits::PIXEL_ART
            | trait_bits::HAS_ALPHA;
        if w > 0 && h > 0 {
            out.width = Some(w);
            out.height = Some(h);
        }
        out.base.frame_count = frames.max(1);
        if frames > 1 {
            out.traits |= trait_bits::ANIMATED;
            out.base.media_flags |= MEDIA_FLAG_ANIMATED;
        }
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.meta_json = Some(
            json!({
                "format": "aseprite",
                "frames": frames.max(1),
                "colorDepth": depth,
            })
            .to_string(),
        );
    }
}

/// Probe dotLottie (`.lottie`) ZIP archive: parses `manifest.json` and the primary animation JSON
/// (`animations/<id>.json` or `a/<id>.json`) to extract `w/h/fps/duration/layers` and optional preview.
pub(crate) fn probe_dotlottie_zip<R: Read + Seek>(r: &mut R, out: &mut MediaMetaProbeV3) {
    let Ok(idx) = ZipArchiveIndex::from_reader(r) else {
        return;
    };
    out.domain = AssetDomain::MotionVideo;
    out.subtype = AssetSubtype::InteractiveMotion;
    out.card_grammar = CardGrammar::VisualCanvas;
    out.traits |= trait_bits::ANIMATED
        | trait_bits::INTERACTIVE_MOTION
        | trait_bits::SANDBOX_ACTIVE;

    let mut primary_anim_id: Option<String> = None;
    let mut anim_count: usize = 0;
    let mut author: Option<String> = None;
    let mut generator: Option<String> = None;

    if let Some(m_entry) = idx.find_ignore_case("manifest.json").cloned() {
        if let Ok(mb) = idx.read_entry_from_reader(r, &m_entry, MAX_ZIP_META_BYTES) {
            if let Ok(Value::Object(mobj)) = serde_json::from_slice::<Value>(&mb) {
                author = mobj.get("author").and_then(Value::as_str).map(|s| s.to_string());
                generator = mobj.get("generator").and_then(Value::as_str).map(|s| s.to_string());
                if let Some(arr) = mobj.get("animations").and_then(Value::as_array) {
                    anim_count = arr.len();
                    for item in arr {
                        if let Some(id) = item.get("id").and_then(Value::as_str) {
                            let clean = id.trim();
                            if !clean.is_empty() {
                                primary_anim_id = Some(clean.to_string());
                                break;
                            }
                        }
                    }
                }
            }
        }
    }

    // Locate animation JSON entry (dotLottie v1: `animations/<id>.json`, v2: `a/<id>.json`)
    let anim_entry = primary_anim_id
        .as_deref()
        .and_then(|id| {
            idx.find_ignore_case(&format!("animations/{id}.json"))
                .or_else(|| idx.find_ignore_case(&format!("a/{id}.json")))
                .or_else(|| idx.find_ignore_case(&format!("{id}.json")))
                .cloned()
        })
        .or_else(|| {
            idx.entries()
                .iter()
                .find(|e| {
                    let low = e.name.to_ascii_lowercase();
                    low.ends_with(".json")
                        && !low.ends_with("manifest.json")
                        && (low.starts_with("animations/") || low.starts_with("a/"))
                })
                .cloned()
        })
        .or_else(|| {
            idx.entries()
                .iter()
                .find(|e| {
                    let low = e.name.to_ascii_lowercase();
                    low.ends_with(".json") && low != "manifest.json"
                })
                .cloned()
        });

    if let Some(ae) = anim_entry {
        if let Ok(ab) = idx.read_entry_from_reader(r, &ae, MAX_JSON_SNIFF_BYTES) {
            probe_json_content_v3(&ab, out);
        }
    }

    // Optional preview thumbnail inside dotLottie package
    if let Some(prev) = idx
        .find_ignore_case("preview.png")
        .or_else(|| idx.find_ignore_case("thumbnail.png"))
        .or_else(|| idx.find_ignore_case("images/preview.png"))
        .cloned()
    {
        out.embedded_preview = Some(EmbeddedPreviewLoc::ZipEntry {
            entry: prev.name,
            mime: Some("image/png".to_string()),
            uncompressed_size: Some(prev.uncompressed_size),
        });
    }

    // Tag format as `dotlottie` while preserving w/h/fps/frames/duration/layers
    let mut extra = serde_json::Map::new();
    extra.insert("format".to_string(), json!("dotlottie"));
    if anim_count > 0 {
        extra.insert("animationCount".to_string(), json!(anim_count));
    }
    if let Some(id) = primary_anim_id {
        extra.insert("animationId".to_string(), json!(id));
    }
    if let Some(a) = author {
        extra.insert("author".to_string(), json!(a));
    }
    if let Some(g) = generator {
        extra.insert("generator".to_string(), json!(g));
    }
    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

pub(crate) fn apply_exr_probe_v3(bytes: &[u8], file_name: Option<&str>, out: &mut MediaMetaProbeV3) {
    let Some(exr) = parse_exr_header_bytes(bytes) else {
        return;
    };
    out.width = exr.width;
    out.height = exr.height;
    let aspect_2_to_1 = match (exr.width, exr.height) {
        (Some(w), Some(h)) if w > 0 && h > 0 => ((w as f64 / h as f64) - 2.0).abs() < 0.08,
        _ => false,
    };
    let is_single_layer = exr.layer_count <= 1 && !exr.is_multipart;
    let is_hdri = exr.has_envmap
        || (is_single_layer && exr.channel_count <= 4 && aspect_2_to_1 && filename_hints_hdri(file_name));

    if is_hdri {
        out.domain = AssetDomain::Spatial3d;
        out.subtype = AssetSubtype::HdriEnv;
        out.card_grammar = CardGrammar::VisualCanvas;
        out.traits = (out.traits & !trait_bits::MULTILAYER_EXR)
            | trait_bits::HDR
            | trait_bits::WIDE_GAMUT
            | trait_bits::HDRI_360;
    } else {
        out.domain = AssetDomain::Visual2d;
        out.subtype = AssetSubtype::ExrMultilayer;
        out.card_grammar = CardGrammar::VisualCanvas;
        out.traits = (out.traits & !trait_bits::HDRI_360) | trait_bits::HDR | trait_bits::WIDE_GAMUT;
        if exr.channel_count > 4 || exr.layer_count > 1 || exr.is_multipart {
            out.traits |= trait_bits::MULTILAYER_EXR;
        }
    }
    if exr.has_alpha {
        out.traits |= trait_bits::HAS_ALPHA;
        out.base.media_flags |= MEDIA_FLAG_HAS_ALPHA;
    }
    out.base.media_flags |= MEDIA_FLAG_HDR | MEDIA_FLAG_WIDE_GAMUT;
    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    let mut exr_extra = serde_json::Map::new();
    exr_extra.insert("format".to_string(), json!("exr"));
    exr_extra.insert("channels".to_string(), json!(exr.channel_count));
    exr_extra.insert("layers".to_string(), json!(exr.layer_count));
    exr_extra.insert("hasEnvmap".to_string(), json!(exr.has_envmap));
    exr_extra.insert("envmapMode".to_string(), json!(exr.envmap_mode));
    exr_extra.insert("isMultipart".to_string(), json!(exr.is_multipart));
    exr_extra.insert("isTiled".to_string(), json!(exr.is_tiled));
    exr_extra.insert("isHdri".to_string(), json!(is_hdri));
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), exr_extra);
}

pub(crate) fn apply_psd_probe_v3(info: &PsdProbeInfo, out: &mut MediaMetaProbeV3) {
    out.domain = AssetDomain::Visual2d;
    out.subtype = AssetSubtype::DesignSource;
    out.card_grammar = CardGrammar::VisualCanvas;
    if info.width > 0 && info.height > 0 {
        out.width = Some(info.width);
        out.height = Some(info.height);
    }
    if info.color_mode == 4 {
        out.traits |= trait_bits::CMYK_PRINT;
    }
    if info.depth == 32 {
        out.traits |= trait_bits::HDR;
    }
    if info.artboard_count >= 2 {
        out.traits |= trait_bits::MULTI_ARTBOARD;
    }
    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    if info.artboard_count > 0 {
        dm.page_count = Some(info.artboard_count as i64);
    }
    let mut psd_extra = serde_json::Map::new();
    psd_extra.insert("format".to_string(), json!(if info.is_psb { "psb" } else { "psd" }));
    psd_extra.insert("channels".to_string(), json!(info.channels));
    psd_extra.insert("depth".to_string(), json!(info.depth));
    psd_extra.insert("colorMode".to_string(), json!(info.color_mode));
    psd_extra.insert("dpi".to_string(), json!(info.dpi));
    psd_extra.insert("layerCount".to_string(), json!(info.layer_count));
    psd_extra.insert("artboards".to_string(), json!(info.artboard_count));
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), psd_extra);
}

#[cfg(test)]
mod bplist_dag_tests {
    use super::*;

    #[test]
    fn bplist_billion_laughs_dag_capped_by_visit_budget() {
        // Construct a 15-level bplist00 DAG where each level is an array of 4 refs to the next level.
        // Without a visit budget, traversing this DAG requires 4^14 = 268,435,456 visits.
        let levels = 15usize; // 0..14 arrays + 15 leaf string = 16 objects
        let num_objects = levels + 1;
        let mut data = b"bplist00".to_vec();
        let mut offsets: Vec<u16> = Vec::with_capacity(num_objects);

        for lvl in 0..levels {
            offsets.push(data.len() as u16);
            data.push(0xA4); // array of 4 elements
            let child = (lvl + 1) as u8;
            data.extend_from_slice(&[child, child, child, child]);
        }
        // Leaf object (idx = levels): ASCII string "x"
        offsets.push(data.len() as u16);
        data.push(0x51);
        data.push(b'x');

        let offset_table_offset = data.len() as u64;
        for off in &offsets {
            data.extend_from_slice(&off.to_be_bytes());
        }

        // 32-byte bplist00 trailer
        let mut trailer = [0u8; 32];
        trailer[6] = 2; // offset_int_size = 2 bytes
        trailer[7] = 1; // object_ref_size = 1 byte
        trailer[8..16].copy_from_slice(&(num_objects as u64).to_be_bytes());
        trailer[16..24].copy_from_slice(&0u64.to_be_bytes()); // top_object = 0
        trailer[24..32].copy_from_slice(&offset_table_offset.to_be_bytes());
        data.extend_from_slice(&trailer);

        let parser = BplistParser::new(&data).expect("valid bplist00 header/trailer");
        let started = std::time::Instant::now();
        let _val = parser.parse_top();
        assert!(
            started.elapsed().as_secs() < 2,
            "bplist00 DAG parse must be bounded by visit budget"
        );
    }
}
