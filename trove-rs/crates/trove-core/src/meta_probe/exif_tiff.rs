//! Pure-Rust TIFF / EXIF IFD parser (IFD0, ExifIFD, GPSIFD, SubIFDs, Apple MakerNote, XMP).

use chrono::{FixedOffset, NaiveDateTime, TimeZone, Utc};
use std::io::{Read, Seek, SeekFrom};

use crate::imageio::apply_exif_orientation;

use super::ai::{extract_ai_from_xmp_text, parse_ai_from_any_text, parse_comfyui_prompt_json};
use super::image::parse_icc_profile_name;
use super::io::{
    clean_whitespace, combine_make_model, decode_utf16_heuristic, read_u16_e, read_u32_e,
    MAX_IFD_ENTRIES, MAX_TAG_VALUE_BYTES,
};
use super::{AiMeta, ExifMeta};

#[derive(Default)]
pub(crate) struct TiffIfd0 {
    pub(crate) width: Option<u32>,
    pub(crate) height: Option<u32>,
    pub(crate) orientation: Option<u16>,
}

/// Fast IFD0 dimensions + orientation parser from an in-memory TIFF byte slice (shared with `asset.rs`).
pub(crate) fn parse_tiff_ifd0_slice(data: &[u8]) -> Option<TiffIfd0> {
    if data.len() < 8 {
        return None;
    }
    let le = match &data[0..2] {
        b"II" => true,
        b"MM" => false,
        _ => return None,
    };
    if read_u16_e(data, 2, le)? != 42 {
        return None;
    }
    let ifd_off = read_u32_e(data, 4, le)? as usize;
    let count = read_u16_e(data, ifd_off, le)? as usize;
    let mut info = TiffIfd0::default();
    for i in 0..count.min(MAX_IFD_ENTRIES) {
        let e = ifd_off.checked_add(2)?.checked_add(i * 12)?;
        if e + 12 > data.len() {
            break;
        }
        let tag = read_u16_e(data, e, le)?;
        let typ = read_u16_e(data, e + 2, le)?;
        if read_u32_e(data, e + 4, le)? < 1 {
            continue;
        }
        let val = match typ {
            3 => read_u16_e(data, e + 8, le).map(|v| v as u32),
            4 => read_u32_e(data, e + 8, le),
            _ => None,
        };
        match tag {
            0x0100 => info.width = val,
            0x0101 => info.height = val,
            0x0112 => info.orientation = val.map(|v| v as u16),
            _ => {}
        }
        if info.width.is_some() && info.height.is_some() && info.orientation.is_some() {
            break;
        }
    }
    Some(info)
}

/// Fast standalone TIFF dimensions parser by seeking directly to IFD0 (shared with `asset.rs`).
pub(crate) fn parse_tiff_ifd0_dims_reader<R: Read + Seek>(r: &mut R, head: &[u8]) -> (u32, u32) {
    if head.len() < 8 {
        return (0, 0);
    }
    let le = match &head[0..2] {
        b"II" => true,
        b"MM" => false,
        _ => return (0, 0),
    };
    if read_u16_e(head, 2, le) != Some(42) {
        return (0, 0);
    }
    let Some(ifd_off) = read_u32_e(head, 4, le) else {
        return (0, 0);
    };
    if r.seek(SeekFrom::Start(ifd_off as u64)).is_err() {
        return (0, 0);
    }
    let mut cnt_buf = [0u8; 2];
    if r.read_exact(&mut cnt_buf).is_err() {
        return (0, 0);
    }
    let count = read_u16_e(&cnt_buf, 0, le).unwrap_or(0) as usize;
    let max_entries = count.min(MAX_IFD_ENTRIES);
    let mut entries = vec![0u8; max_entries * 12];
    let mut read_total = 0usize;
    while read_total < entries.len() {
        match r.read(&mut entries[read_total..]) {
            Ok(0) => break,
            Ok(k) => read_total += k,
            Err(_) => break,
        }
    }
    let mut width = 0u32;
    let mut height = 0u32;
    let mut orientation = None;
    for chunk in entries[..read_total].chunks_exact(12) {
        let tag = read_u16_e(chunk, 0, le).unwrap_or(0);
        let typ = read_u16_e(chunk, 2, le).unwrap_or(0);
        if read_u32_e(chunk, 4, le).unwrap_or(0) < 1 {
            continue;
        }
        let val = match typ {
            3 => read_u16_e(chunk, 8, le).map(|v| v as u32),
            4 => read_u32_e(chunk, 8, le),
            _ => None,
        };
        match tag {
            0x0100 => if let Some(v) = val { width = v; },
            0x0101 => if let Some(v) = val { height = v; },
            0x0112 => orientation = val.map(|v| v as u16),
            _ => {}
        }
        if width > 0 && height > 0 && orientation.is_some() {
            break;
        }
    }
    if width > 0 && height > 0 {
        apply_exif_orientation(width, height, orientation)
    } else {
        (0, 0)
    }
}

// TIFF / EXIF tag IDs
pub(super) const TAG_IMAGE_DESCRIPTION: u16 = 0x010E;
pub(super) const TAG_MAKE: u16 = 0x010F;
pub(super) const TAG_MODEL: u16 = 0x0110;
pub(super) const TAG_ORIENTATION: u16 = 0x0112;
pub(super) const TAG_DATETIME: u16 = 0x0132;
pub(super) const TAG_SUB_IFDS: u16 = 0x014A;
pub(super) const TAG_JPEG_INTERCHANGE_FORMAT: u16 = 0x0201;
pub(super) const TAG_JPEG_INTERCHANGE_FORMAT_LENGTH: u16 = 0x0202;
pub(super) const TAG_XMP: u16 = 0x02BC;
pub(super) const TAG_EXPOSURE_TIME: u16 = 0x829A;
pub(super) const TAG_FNUMBER: u16 = 0x829D;
pub(super) const TAG_EXIF_IFD: u16 = 0x8769;
pub(super) const TAG_ICC_PROFILE: u16 = 0x8773;
pub(super) const TAG_GPS_IFD: u16 = 0x8825;
pub(super) const TAG_ISO: u16 = 0x8827;
pub(super) const TAG_REI: u16 = 0x8832; // RecommendedExposureIndex
pub(super) const TAG_DATETIME_ORIGINAL: u16 = 0x9003;
pub(super) const TAG_CREATE_DATE: u16 = 0x9004;
pub(super) const TAG_OFFSET_TIME: u16 = 0x9010;
pub(super) const TAG_OFFSET_TIME_ORIGINAL: u16 = 0x9011;
pub(super) const TAG_OFFSET_TIME_DIGITIZED: u16 = 0x9012;
pub(super) const TAG_SHUTTER_SPEED_VALUE: u16 = 0x9201;
pub(super) const TAG_APERTURE_VALUE: u16 = 0x9202;
pub(super) const TAG_FOCAL_LENGTH: u16 = 0x920A;
pub(super) const TAG_MAKER_NOTE: u16 = 0x927C;
pub(super) const TAG_USER_COMMENT: u16 = 0x9286;
pub(super) const TAG_COLOR_SPACE: u16 = 0xA001;
pub(super) const TAG_LENS_MAKE: u16 = 0xA433;
pub(super) const TAG_LENS_MODEL: u16 = 0xA434;
pub(super) const TAG_DNG_VERSION: u16 = 0xC612;

// GPS tags
const TAG_GPS_LAT_REF: u16 = 0x0001;
const TAG_GPS_LAT: u16 = 0x0002;
const TAG_GPS_LON_REF: u16 = 0x0003;
const TAG_GPS_LON: u16 = 0x0004;


struct TiffReader<'a> {
    buf: &'a [u8],
    le: bool,
}

impl<'a> TiffReader<'a> {
    fn new(buf: &'a [u8]) -> Option<Self> {
        if buf.len() < 8 {
            return None;
        }
        let le = match &buf[0..2] {
            b"II" => true,
            b"MM" => false,
            _ => return None,
        };
        let r = Self { buf, le };
        let magic = r.u16_at(2)?;
        // Standard TIFF (42), Olympus ORF ("IIRO" 0x4F52 / "IIRS" 0x5352 / "MMOR" 0x4F52)
        if !matches!(magic, 42 | 0x4F52 | 0x5352) {
            return None;
        }
        Some(r)
    }

    #[inline]
    fn u16_at(&self, off: usize) -> Option<u16> {
        let s = self.buf.get(off..off + 2)?;
        Some(if self.le {
            u16::from_le_bytes([s[0], s[1]])
        } else {
            u16::from_be_bytes([s[0], s[1]])
        })
    }

    #[inline]
    fn u32_at(&self, off: usize) -> Option<u32> {
        let s = self.buf.get(off..off + 4)?;
        Some(if self.le {
            u32::from_le_bytes([s[0], s[1], s[2], s[3]])
        } else {
            u32::from_be_bytes([s[0], s[1], s[2], s[3]])
        })
    }

    fn type_size(typ: u16) -> Option<usize> {
        match typ {
            1 | 2 | 6 | 7 => Some(1),
            3 | 8 => Some(2),
            4 | 9 | 11 => Some(4),
            5 | 10 | 12 => Some(8),
            _ => None,
        }
    }

    fn raw_slice(&self, field_off: usize, typ: u16, count: u32) -> Option<&'a [u8]> {
        let elem_sz = Self::type_size(typ)?;
        let total = (count as usize).checked_mul(elem_sz)?;
        if total == 0 || total > MAX_TAG_VALUE_BYTES {
            return None;
        }
        if total <= 4 {
            self.buf.get(field_off..field_off + total)
        } else {
            let val_off = self.u32_at(field_off)? as usize;
            let end = val_off.checked_add(total)?;
            self.buf.get(val_off..end)
        }
    }

    fn read_ascii(&self, field_off: usize, typ: u16, count: u32) -> Option<String> {
        if typ != 2 && typ != 7 && typ != 1 {
            return None;
        }
        let raw = self.raw_slice(field_off, typ, count)?;
        let nul = raw.iter().position(|&b| b == 0).unwrap_or(raw.len());
        let text = String::from_utf8_lossy(&raw[..nul]);
        clean_whitespace(&text)
    }

    fn read_u32(&self, field_off: usize, typ: u16, count: u32) -> Option<u32> {
        let raw = self.raw_slice(field_off, typ, count)?;
        match typ {
            1 => Some(raw[0] as u32),
            3 if raw.len() >= 2 => Some(if self.le {
                u16::from_le_bytes([raw[0], raw[1]]) as u32
            } else {
                u16::from_be_bytes([raw[0], raw[1]]) as u32
            }),
            4 if raw.len() >= 4 => Some(if self.le {
                u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]])
            } else {
                u32::from_be_bytes([raw[0], raw[1], raw[2], raw[3]])
            }),
            _ => None,
        }
    }

    fn read_rational(&self, field_off: usize, typ: u16, count: u32) -> Option<f64> {
        let raw = self.raw_slice(field_off, typ, count)?;
        match typ {
            5 if raw.len() >= 8 => {
                let num = if self.le {
                    u32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]])
                } else {
                    u32::from_be_bytes([raw[0], raw[1], raw[2], raw[3]])
                };
                let den = if self.le {
                    u32::from_le_bytes([raw[4], raw[5], raw[6], raw[7]])
                } else {
                    u32::from_be_bytes([raw[4], raw[5], raw[6], raw[7]])
                };
                if den == 0 {
                    None
                } else {
                    Some(num as f64 / den as f64)
                }
            }
            10 if raw.len() >= 8 => {
                let num = if self.le {
                    i32::from_le_bytes([raw[0], raw[1], raw[2], raw[3]])
                } else {
                    i32::from_be_bytes([raw[0], raw[1], raw[2], raw[3]])
                };
                let den = if self.le {
                    i32::from_le_bytes([raw[4], raw[5], raw[6], raw[7]])
                } else {
                    i32::from_be_bytes([raw[4], raw[5], raw[6], raw[7]])
                };
                if den == 0 {
                    None
                } else {
                    Some(num as f64 / den as f64)
                }
            }
            3 | 4 => self.read_u32(field_off, typ, count).map(|v| v as f64),
            _ => None,
        }
    }

    fn read_gps_dms(&self, field_off: usize, typ: u16, count: u32) -> Option<f64> {
        if count < 3 || (typ != 5 && typ != 10) {
            return None;
        }
        let raw = self.raw_slice(field_off, typ, count)?;
        if raw.len() < 24 {
            return None;
        }
        let mut parts = [0.0f64; 3];
        for (i, slot) in parts.iter_mut().enumerate() {
            let base = i * 8;
            let (num, den) = if typ == 5 {
                let n = if self.le {
                    u32::from_le_bytes([raw[base], raw[base + 1], raw[base + 2], raw[base + 3]])
                } else {
                    u32::from_be_bytes([raw[base], raw[base + 1], raw[base + 2], raw[base + 3]])
                };
                let d = if self.le {
                    u32::from_le_bytes([raw[base + 4], raw[base + 5], raw[base + 6], raw[base + 7]])
                } else {
                    u32::from_be_bytes([raw[base + 4], raw[base + 5], raw[base + 6], raw[base + 7]])
                };
                (n as f64, d as f64)
            } else {
                let n = if self.le {
                    i32::from_le_bytes([raw[base], raw[base + 1], raw[base + 2], raw[base + 3]])
                } else {
                    i32::from_be_bytes([raw[base], raw[base + 1], raw[base + 2], raw[base + 3]])
                };
                let d = if self.le {
                    i32::from_le_bytes([raw[base + 4], raw[base + 5], raw[base + 6], raw[base + 7]])
                } else {
                    i32::from_be_bytes([raw[base + 4], raw[base + 5], raw[base + 6], raw[base + 7]])
                };
                (n as f64, d as f64)
            };
            if den == 0.0 {
                return None;
            }
            *slot = num / den;
        }
        let deg = parts[0] + parts[1] / 60.0 + parts[2] / 3600.0;
        if deg.is_finite() { Some(deg) } else { None }
    }

    fn read_user_comment(&self, field_off: usize, typ: u16, count: u32) -> Option<String> {
        let raw = self.raw_slice(field_off, typ, count)?;
        if raw.len() <= 8 {
            return None;
        }
        let text = if raw.starts_with(b"ASCII\0\0\0") {
            let body = &raw[8..];
            let end = body.iter().position(|&b| b == 0).unwrap_or(body.len());
            String::from_utf8_lossy(&body[..end]).into_owned()
        } else if raw.starts_with(b"UNICODE\0") {
            let body = &raw[8..];
            decode_utf16_heuristic(body, self.le)
        } else if raw.starts_with(&[0, 0, 0, 0, 0, 0, 0, 0]) {
            let body = &raw[8..];
            let end = body.iter().position(|&b| b == 0).unwrap_or(body.len());
            String::from_utf8_lossy(&body[..end]).into_owned()
        } else {
            let end = raw.iter().position(|&b| b == 0).unwrap_or(raw.len());
            String::from_utf8_lossy(&raw[..end]).into_owned()
        };
        let trimmed = text.trim();
        if trimmed.is_empty() {
            None
        } else {
            Some(trimmed.to_string())
        }
    }

    fn walk_ifd<F: FnMut(u16, u16, u32, usize)>(&self, ifd_off: usize, mut f: F) {
        let Some(count) = self.u16_at(ifd_off) else {
            return;
        };
        let n = (count as usize).min(MAX_IFD_ENTRIES);
        for i in 0..n {
            let Some(entry_off) = ifd_off.checked_add(2).and_then(|v| v.checked_add(i * 12)) else {
                break;
            };
            if entry_off + 12 > self.buf.len() {
                break;
            }
            let Some(tag) = self.u16_at(entry_off) else { break };
            let Some(typ) = self.u16_at(entry_off + 2) else { break };
            let Some(cnt) = self.u32_at(entry_off + 4) else { break };
            f(tag, typ, cnt, entry_off + 8);
        }
    }
}


pub(crate) fn parse_exif_datetime_ms(dt_str: &str, offset_str: Option<&str>) -> Option<i64> {
    let cleaned = dt_str.trim();
    if cleaned.len() < 19 || !cleaned.as_bytes()[..19].is_ascii() {
        return None;
    }
    // EXIF format: "YYYY:MM:DD HH:MM:SS" (also allow '-' date separators)
    let prefix = &cleaned[..19];
    let normalized = format!(
        "{}-{}-{} {}",
        &prefix[0..4],
        &prefix[5..7],
        &prefix[8..10],
        &prefix[11..19]
    );
    let naive = NaiveDateTime::parse_from_str(&normalized, "%Y-%m-%d %H:%M:%S").ok()?;
    if let Some(off) = offset_str.map(str::trim).filter(|s| !s.is_empty()) {
        if off == "Z" || off == "z" {
            return Some(Utc.from_utc_datetime(&naive).timestamp_millis());
        }
        if let Some(fo) = parse_tz_offset(off) {
            if let Some(dt) = fo.from_local_datetime(&naive).single() {
                return Some(dt.timestamp_millis());
            }
        }
    }
    Some(Utc.from_utc_datetime(&naive).timestamp_millis())
}

fn parse_tz_offset(s: &str) -> Option<FixedOffset> {
    if !s.is_ascii() {
        return None;
    }
    let b = s.as_bytes();
    if b.len() < 5 {
        return None;
    }
    let sign = match b[0] {
        b'+' => 1,
        b'-' => -1,
        _ => return None,
    };
    let rest = &s[1..];
    let (h_str, m_str) = if let Some((h, m)) = rest.split_once(':') {
        (h, m)
    } else if rest.len() >= 4 {
        (&rest[0..2], &rest[2..4])
    } else {
        return None;
    };
    let h: i32 = h_str.parse().ok()?;
    let m: i32 = m_str.parse().ok()?;
    if h > 23 || m > 59 {
        return None;
    }
    let secs = sign * (h * 3600 + m * 60);
    FixedOffset::east_opt(secs)
}

#[derive(Debug, Default)]
pub(crate) struct TiffParseResult {
    pub(crate) exif: Option<ExifMeta>,
    pub(crate) user_comment: Option<String>,
    pub(crate) image_description: Option<String>,
    comfy_prompt: Option<String>,
    comfy_workflow: Option<String>,
    pub(crate) xmp_text: Option<String>,
    pub(crate) color_profile: Option<String>,
    pub(crate) apple_content_id: Option<String>,
    pub(crate) is_raw: bool,
    pub(crate) raw_preview_offset: Option<u64>,
    pub(crate) raw_preview_len: Option<u64>,
}

/// Extract Apple Live Photo `ContentIdentifier` UUID from EXIF MakerNote (`0x927C`).
/// Supports standard iOS layout (`"Apple iOS\0"` + 2B version + `"MM"/"II"` + IFD tag `0x0011`,
/// offsets relative to byte 0 of MakerNote) and TIFF-headed Apple MakerNote.
pub(crate) fn parse_apple_makernote_content_id(raw: &[u8]) -> Option<String> {
    if raw.len() < 26 || !raw.starts_with(b"Apple iOS\0") {
        return None;
    }
    let (le, ifd_off) = if raw.len() >= 16 && (&raw[12..14] == b"MM" || &raw[12..14] == b"II") {
        (&raw[12..14] == b"II", 14usize)
    } else if raw.len() >= 14 && (&raw[10..12] == b"MM" || &raw[10..12] == b"II") {
        (&raw[10..12] == b"II", 12usize)
    } else {
        return None;
    };
    let read_u16 = |off: usize| -> Option<u16> {
        let s = raw.get(off..off + 2)?;
        Some(if le {
            u16::from_le_bytes([s[0], s[1]])
        } else {
            u16::from_be_bytes([s[0], s[1]])
        })
    };
    let read_u32 = |off: usize| -> Option<u32> {
        let s = raw.get(off..off + 4)?;
        Some(if le {
            u32::from_le_bytes([s[0], s[1], s[2], s[3]])
        } else {
            u32::from_be_bytes([s[0], s[1], s[2], s[3]])
        })
    };
    let count = (read_u16(ifd_off)? as usize).min(256);
    for i in 0..count {
        let e = ifd_off.checked_add(2)?.checked_add(i * 12)?;
        if e + 12 > raw.len() {
            break;
        }
        let tag = read_u16(e)?;
        if tag != 0x0011 {
            continue;
        }
        let typ = read_u16(e + 2)?;
        let cnt = read_u32(e + 4)? as usize;
        if (typ != 2 && typ != 7 && typ != 1) || cnt == 0 || cnt > 256 {
            continue;
        }
        let val_bytes = if cnt <= 4 {
            raw.get(e + 8..e + 8 + cnt)?
        } else {
            let off = read_u32(e + 8)? as usize;
            let end = off.checked_add(cnt)?;
            raw.get(off..end)?
        };
        let nul = val_bytes.iter().position(|&b| b == 0).unwrap_or(val_bytes.len());
        let s = String::from_utf8_lossy(&val_bytes[..nul]).trim().to_string();
        if s.len() >= 8 {
            return Some(s);
        }
    }
    None
}

pub(crate) fn extract_content_id_from_xmp(xmp: &str) -> Option<String> {
    for pat in [
        "ContentIdentifier=\"",
        "contentIdentifier=\"",
        "<apple-fi:ContentIdentifier>",
        "<ContentIdentifier>",
    ] {
        if let Some(pos) = xmp.find(pat) {
            let rest = &xmp[pos + pat.len()..];
            let end_ch = if pat.ends_with('"') { '"' } else { '<' };
            if let Some(e) = rest.find(end_ch) {
                let s = rest[..e].trim();
                if s.len() >= 8 && s.len() <= 128 {
                    return Some(s.to_string());
                }
            }
        }
    }
    None
}

pub(crate) fn parse_tiff_full(tiff: &[u8]) -> TiffParseResult {
    let mut out = TiffParseResult::default();
    let Some(r) = TiffReader::new(tiff) else {
        return out;
    };
    if tiff.len() >= 4 && matches!(&tiff[0..4], b"IIRO" | b"IIRS" | b"MMOR") {
        out.is_raw = true;
    }
    let Some(ifd0_off) = r.u32_at(4).map(|v| v as usize) else {
        return out;
    };

    let mut make: Option<String> = None;
    let mut model: Option<String> = None;
    let mut lens_make: Option<String> = None;
    let mut lens_model: Option<String> = None;
    let mut orientation: Option<u16> = None;
    let mut dt_ifd0: Option<String> = None;
    let mut dt_orig: Option<String> = None;
    let mut dt_create: Option<String> = None;
    let mut tz_off: Option<String> = None;
    let mut tz_off_orig: Option<String> = None;
    let mut tz_off_dig: Option<String> = None;
    let mut iso: Option<f64> = None;
    let mut rei: Option<f64> = None;
    let mut aperture: Option<f64> = None;
    let mut aperture_apex: Option<f64> = None;
    let mut shutter_sec: Option<f64> = None;
    let mut shutter_apex: Option<f64> = None;
    let mut focal_length: Option<f64> = None;
    let mut color_space: Option<String> = None;
    let mut exif_ifd_off: Option<usize> = None;
    let mut gps_ifd_off: Option<usize> = None;
    let mut sub_ifds: Vec<usize> = Vec::new();
    let mut best_jpeg_off: Option<u64> = None;
    let mut best_jpeg_len: u64 = 0;

    let mut check_ifd0_jpeg_off: Option<u64> = None;
    let mut check_ifd0_jpeg_len: Option<u64> = None;

    r.walk_ifd(ifd0_off, |tag, typ, cnt, foff| match tag {
        TAG_IMAGE_DESCRIPTION => {
            if let Some(raw_desc) = r.read_ascii(foff, typ, cnt) {
                if let Some(rest) = raw_desc.strip_prefix("Prompt:") {
                    out.comfy_prompt = Some(rest.trim().to_string());
                } else if let Some(rest) = raw_desc.strip_prefix("Workflow:") {
                    out.comfy_workflow = Some(rest.trim().to_string());
                } else {
                    out.image_description = Some(raw_desc);
                }
            }
        }
        TAG_MAKE => {
            if let Some(raw_make) = r.read_ascii(foff, typ, cnt) {
                if let Some(rest) = raw_make.strip_prefix("Prompt:") {
                    out.comfy_prompt = Some(rest.trim().to_string());
                } else if let Some(rest) = raw_make.strip_prefix("Workflow:") {
                    out.comfy_workflow = Some(rest.trim().to_string());
                } else {
                    make = Some(raw_make);
                }
            }
        }
        TAG_MODEL => {
            if let Some(raw_model) = r.read_ascii(foff, typ, cnt) {
                if let Some(rest) = raw_model.strip_prefix("Prompt:") {
                    out.comfy_prompt = Some(rest.trim().to_string());
                } else if let Some(rest) = raw_model.strip_prefix("Workflow:") {
                    out.comfy_workflow = Some(rest.trim().to_string());
                } else {
                    model = Some(raw_model);
                }
            }
        }
        TAG_ORIENTATION => {
            if let Some(v) = r.read_u32(foff, typ, cnt) {
                if (1..=8).contains(&v) {
                    orientation = Some(v as u16);
                }
            }
        }
        TAG_DATETIME => dt_ifd0 = r.read_ascii(foff, typ, cnt),
        TAG_EXIF_IFD => exif_ifd_off = r.read_u32(foff, typ, cnt).map(|v| v as usize),
        TAG_GPS_IFD => gps_ifd_off = r.read_u32(foff, typ, cnt).map(|v| v as usize),
        TAG_DNG_VERSION => out.is_raw = true,
        TAG_JPEG_INTERCHANGE_FORMAT => check_ifd0_jpeg_off = r.read_u32(foff, typ, cnt).map(|v| v as u64),
        TAG_JPEG_INTERCHANGE_FORMAT_LENGTH => check_ifd0_jpeg_len = r.read_u32(foff, typ, cnt).map(|v| v as u64),
        TAG_SUB_IFDS => {
            if let Some(raw) = r.raw_slice(foff, typ, cnt) {
                for ch in raw.chunks_exact(4).take(8) {
                    let off = if r.le {
                        u32::from_le_bytes([ch[0], ch[1], ch[2], ch[3]])
                    } else {
                        u32::from_be_bytes([ch[0], ch[1], ch[2], ch[3]])
                    } as usize;
                    if off > 0 && off < tiff.len() {
                        sub_ifds.push(off);
                    }
                }
            }
        }
        TAG_XMP => {
            if let Some(raw) = r.raw_slice(foff, typ, cnt) {
                let s = String::from_utf8_lossy(raw).trim_matches('\0').to_string();
                if !s.is_empty() {
                    out.xmp_text = Some(s);
                }
            }
        }
        TAG_ICC_PROFILE => {
            if let Some(raw) = r.raw_slice(foff, typ, cnt) {
                if let Some(cp) = parse_icc_profile_name(raw) {
                    out.color_profile = Some(cp);
                }
            }
        }
        _ => {}
    });

    if let (Some(off), Some(len)) = (check_ifd0_jpeg_off, check_ifd0_jpeg_len) {
        if len > best_jpeg_len {
            best_jpeg_off = Some(off);
            best_jpeg_len = len;
        }
    }

    // Check SubIFDs and IFD1 for largest embedded JPEG preview (common in DNG/NEF/ARW/CR2/ORF)
    if let Some(count0) = r.u16_at(ifd0_off) {
        let next_ptr_off = ifd0_off.saturating_add(2).saturating_add((count0 as usize).min(MAX_IFD_ENTRIES) * 12);
        if let Some(ifd1) = r.u32_at(next_ptr_off).map(|v| v as usize) {
            if ifd1 > 0 && ifd1 < tiff.len() {
                sub_ifds.push(ifd1);
            }
        }
    }
    for sub in sub_ifds {
        let mut s_off = None;
        let mut s_len = None;
        r.walk_ifd(sub, |tag, typ, cnt, foff| match tag {
            TAG_JPEG_INTERCHANGE_FORMAT => s_off = r.read_u32(foff, typ, cnt).map(|v| v as u64),
            TAG_JPEG_INTERCHANGE_FORMAT_LENGTH => s_len = r.read_u32(foff, typ, cnt).map(|v| v as u64),
            _ => {}
        });
        if let (Some(off), Some(len)) = (s_off, s_len) {
            if len > best_jpeg_len {
                best_jpeg_off = Some(off);
                best_jpeg_len = len;
            }
        }
    }
    if best_jpeg_len > 0 {
        out.raw_preview_offset = best_jpeg_off;
        out.raw_preview_len = Some(best_jpeg_len);
    }

    if let Some(eoff) = exif_ifd_off {
        r.walk_ifd(eoff, |tag, typ, cnt, foff| match tag {
            TAG_ISO => {
                if let Some(v) = r.read_u32(foff, typ, cnt) {
                    if v > 0 && v != 65535 {
                        iso = Some(v as f64);
                    }
                }
            }
            TAG_REI => {
                if let Some(v) = r.read_u32(foff, typ, cnt) {
                    if v > 0 {
                        rei = Some(v as f64);
                    }
                }
            }
            TAG_FNUMBER => {
                if let Some(v) = r.read_rational(foff, typ, cnt) {
                    if v.is_finite() && v > 0.0 {
                        aperture = Some(v);
                    }
                }
            }
            TAG_APERTURE_VALUE => {
                if let Some(v) = r.read_rational(foff, typ, cnt) {
                    if v.is_finite() && (-5.0..=20.0).contains(&v) {
                        aperture_apex = Some(2.0_f64.powf(v / 2.0));
                    }
                }
            }
            TAG_EXPOSURE_TIME => {
                if let Some(v) = r.read_rational(foff, typ, cnt) {
                    if v.is_finite() && v > 0.0 {
                        shutter_sec = Some(v);
                    }
                }
            }
            TAG_SHUTTER_SPEED_VALUE => {
                if let Some(v) = r.read_rational(foff, typ, cnt) {
                    if v.is_finite() && (-15.0..=25.0).contains(&v) {
                        shutter_apex = Some(2.0_f64.powf(-v));
                    }
                }
            }
            TAG_FOCAL_LENGTH => {
                if let Some(v) = r.read_rational(foff, typ, cnt) {
                    if v.is_finite() && v > 0.0 {
                        focal_length = Some(v);
                    }
                }
            }
            TAG_DATETIME_ORIGINAL => dt_orig = r.read_ascii(foff, typ, cnt),
            TAG_CREATE_DATE => dt_create = r.read_ascii(foff, typ, cnt),
            TAG_OFFSET_TIME => tz_off = r.read_ascii(foff, typ, cnt),
            TAG_OFFSET_TIME_ORIGINAL => tz_off_orig = r.read_ascii(foff, typ, cnt),
            TAG_OFFSET_TIME_DIGITIZED => tz_off_dig = r.read_ascii(foff, typ, cnt),
            TAG_COLOR_SPACE => {
                if let Some(v) = r.read_u32(foff, typ, cnt) {
                    color_space = match v {
                        1 => Some("sRGB".to_string()),
                        2 => Some("AdobeRGB".to_string()),
                        65535 => Some("Uncalibrated".to_string()),
                        _ => None,
                    };
                }
            }
            TAG_LENS_MAKE => lens_make = r.read_ascii(foff, typ, cnt),
            TAG_LENS_MODEL => lens_model = r.read_ascii(foff, typ, cnt),
            TAG_MAKER_NOTE => {
                if out.apple_content_id.is_none() {
                    if let Some(raw_mn) = r.raw_slice(foff, typ, cnt) {
                        out.apple_content_id = parse_apple_makernote_content_id(raw_mn);
                    }
                }
            }
            TAG_USER_COMMENT => out.user_comment = r.read_user_comment(foff, typ, cnt),
            _ => {}
        });
    }

    let mut gps_lat: Option<f64> = None;
    let mut gps_lon: Option<f64> = None;
    if let Some(goff) = gps_ifd_off {
        let mut lat_ref: Option<String> = None;
        let mut lon_ref: Option<String> = None;
        let mut lat_val: Option<f64> = None;
        let mut lon_val: Option<f64> = None;
        r.walk_ifd(goff, |tag, typ, cnt, foff| match tag {
            TAG_GPS_LAT_REF => lat_ref = r.read_ascii(foff, typ, cnt),
            TAG_GPS_LAT => lat_val = r.read_gps_dms(foff, typ, cnt),
            TAG_GPS_LON_REF => lon_ref = r.read_ascii(foff, typ, cnt),
            TAG_GPS_LON => lon_val = r.read_gps_dms(foff, typ, cnt),
            _ => {}
        });
        if let Some(mut v) = lat_val {
            if lat_ref.as_deref().is_some_and(|s| s.eq_ignore_ascii_case("S")) {
                v = -v.abs();
            }
            gps_lat = Some(v);
        }
        if let Some(mut v) = lon_val {
            if lon_ref.as_deref().is_some_and(|s| s.eq_ignore_ascii_case("W")) {
                v = -v.abs();
            }
            gps_lon = Some(v);
        }
    }

    let camera = combine_make_model(make, model);
    let lens = combine_make_model(lens_make, lens_model);
    let taken_at_ms = dt_orig
        .as_deref()
        .and_then(|d| parse_exif_datetime_ms(d, tz_off_orig.as_deref().or(tz_off.as_deref())))
        .or_else(|| {
            dt_create
                .as_deref()
                .and_then(|d| parse_exif_datetime_ms(d, tz_off_dig.as_deref().or(tz_off.as_deref())))
        })
        .or_else(|| {
            dt_ifd0
                .as_deref()
                .and_then(|d| parse_exif_datetime_ms(d, tz_off.as_deref()))
        });

    let exif = ExifMeta {
        camera,
        lens,
        iso: iso.or(rei),
        aperture: aperture.or(aperture_apex),
        focal_length,
        shutter_sec: shutter_sec.or(shutter_apex),
        taken_at_ms,
        orientation,
        color_space,
        gps_lat,
        gps_lon,
    };
    if !exif.is_empty() {
        out.exif = Some(exif);
    }
    if out.apple_content_id.is_none() {
        if let Some(ref xmp) = out.xmp_text {
            out.apple_content_id = extract_content_id_from_xmp(xmp);
        }
    }
    out
}

pub(crate) fn tiff_result_to_ai(t: &TiffParseResult) -> Option<AiMeta> {
    if t.comfy_prompt.is_some() || t.comfy_workflow.is_some() {
        if let Some(ref p) = t.comfy_prompt {
            if let Some(meta) = parse_comfyui_prompt_json(p, t.comfy_workflow.as_deref()) {
                return Some(meta);
            }
        }
        if let Some(ref wf) = t.comfy_workflow {
            if wf.trim_start().starts_with('{') {
                return Some(AiMeta {
                    generator: Some("comfyui".to_string()),
                    workflow_json: Some(wf.clone()),
                    ..Default::default()
                });
            }
        }
    }
    if let Some(ref uc) = t.user_comment {
        if let Some(meta) = parse_ai_from_any_text(uc) {
            return Some(meta);
        }
    }
    if let Some(ref desc) = t.image_description {
        if let Some(meta) = parse_ai_from_any_text(desc) {
            return Some(meta);
        }
    }
    if let Some(ref xmp) = t.xmp_text {
        if let Some(meta) = extract_ai_from_xmp_text(xmp) {
            return Some(meta);
        }
    }
    None
}

pub(crate) fn xmp_indicates_hdr_gain_map(xmp: &str) -> bool {
    xmp.contains("hdrgm:Version")
        || xmp.contains("HDRGainMapVersion")
        || xmp.contains("GainMapMax")
        || xmp.contains("ns.adobe.com/hdr-gain-map")
}

