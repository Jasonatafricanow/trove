//! Shared binary I/O, bounded readers, text/XML helpers, and `flate2`-backed zlib inflation
//! used across all `meta_probe` submodules, `nfo_probe`, `video`, `asset`, and `phash`.

use flate2::read::ZlibDecoder;
use serde_json::Value;
use std::io::{Read, Seek, SeekFrom};

pub(crate) const MAX_ZLIB_OUTPUT_BYTES: usize = 4 * 1024 * 1024;
pub(crate) const MAX_CHUNK_PAYLOAD_BYTES: usize = 4 * 1024 * 1024;
pub(crate) const MAX_IFD_ENTRIES: usize = 512;
pub(crate) const MAX_TAG_VALUE_BYTES: usize = 262_144;
pub(crate) const MAX_EXTRACTED_TEXT_BYTES: usize = 256 * 1024;

#[inline]
pub(crate) fn read_u16_e(b: &[u8], off: usize, le: bool) -> Option<u16> {
    let s = b.get(off..off + 2)?;
    Some(if le {
        u16::from_le_bytes([s[0], s[1]])
    } else {
        u16::from_be_bytes([s[0], s[1]])
    })
}

#[inline]
pub(crate) fn read_u32_e(b: &[u8], off: usize, le: bool) -> Option<u32> {
    let s = b.get(off..off + 4)?;
    Some(if le {
        u32::from_le_bytes([s[0], s[1], s[2], s[3]])
    } else {
        u32::from_be_bytes([s[0], s[1], s[2], s[3]])
    })
}

pub(crate) trait ByteSource {
    fn total_len(&self) -> u64;
    fn read_range(&mut self, start: u64, end: u64) -> Option<Vec<u8>>;
}

pub(crate) struct ReaderSource<'a, R: Read + Seek> {
    pub(crate) r: &'a mut R,
    pub(crate) len: u64,
}

impl<'a, R: Read + Seek> ReaderSource<'a, R> {
    pub(crate) fn new(r: &'a mut R, len: u64) -> Self {
        Self { r, len }
    }
}

impl<'a, R: Read + Seek> ByteSource for ReaderSource<'a, R> {
    fn total_len(&self) -> u64 {
        self.len
    }
    fn read_range(&mut self, start: u64, end: u64) -> Option<Vec<u8>> {
        if end <= start || end > self.len || (end - start) > MAX_CHUNK_PAYLOAD_BYTES as u64 {
            return None;
        }
        self.r.seek(SeekFrom::Start(start)).ok()?;
        let mut buf = vec![0u8; (end - start) as usize];
        self.r.read_exact(&mut buf).ok()?;
        Some(buf)
    }
}

pub(crate) fn read_bounded_prefix<R: Read + Seek>(r: &mut R, max_bytes: usize) -> Vec<u8> {
    if r.seek(SeekFrom::Start(0)).is_err() {
        return Vec::new();
    }
    let mut out = Vec::with_capacity(max_bytes.min(65_536));
    let mut take = r.take(max_bytes as u64);
    let _ = take.read_to_end(&mut out);
    out
}

pub(crate) fn read_exact_bounded_at<R: Read + Seek>(
    r: &mut R,
    offset: u64,
    len: usize,
    max_len: usize,
) -> Option<Vec<u8>> {
    if len == 0 || len > max_len {
        return None;
    }
    r.seek(SeekFrom::Start(offset)).ok()?;
    let mut buf = vec![0u8; len];
    r.read_exact(&mut buf).ok()?;
    Some(buf)
}

/// RFC 1950 (zlib) + RFC 1951 (DEFLATE) decompressor backed by `flate2` with strict output cap.
pub(crate) fn inflate_zlib(input: &[u8], max_out: usize) -> Result<Vec<u8>, &'static str> {
    if input.len() < 6 {
        return Err("zlib stream too short");
    }
    let cmf = input[0];
    let flg = input[1];
    if (cmf & 0x0F) != 8 || (cmf >> 4) > 7 {
        return Err("unsupported zlib compression method");
    }
    if ((cmf as u16) * 256 + (flg as u16)) % 31 != 0 {
        return Err("invalid zlib header checksum");
    }
    if (flg & 0x20) != 0 {
        return Err("preset zlib dictionary not supported");
    }
    let dec = ZlibDecoder::new(input);
    let mut limited = dec.take((max_out as u64).saturating_add(1));
    let mut out = Vec::with_capacity(max_out.min(65_536));
    limited
        .read_to_end(&mut out)
        .map_err(|_| "zlib inflate failed")?;
    if out.len() > max_out {
        return Err("zlib output exceeded limit");
    }
    Ok(out)
}

pub(crate) fn decode_latin1(bytes: &[u8]) -> String {
    if let Ok(s) = std::str::from_utf8(bytes) {
        return s.to_string();
    }
    bytes.iter().map(|&b| b as char).collect()
}

pub(crate) fn decode_utf16be(raw: &[u8]) -> String {
    let mut units = Vec::with_capacity(raw.len() / 2);
    for chunk in raw.chunks_exact(2) {
        let u = u16::from_be_bytes([chunk[0], chunk[1]]);
        if u == 0 {
            break;
        }
        units.push(u);
    }
    String::from_utf16_lossy(&units)
}

pub(crate) fn decode_utf16_heuristic(body: &[u8], default_le: bool) -> String {
    if body.len() < 2 {
        return String::new();
    }
    let (use_le, start) = if body.starts_with(&[0xFF, 0xFE]) {
        (true, 2)
    } else if body.starts_with(&[0xFE, 0xFF]) {
        (false, 2)
    } else {
        let sample = &body[..body.len().min(64)];
        let even_z = sample.iter().step_by(2).filter(|&&b| b == 0).count();
        let odd_z = sample.iter().skip(1).step_by(2).filter(|&&b| b == 0).count();
        if even_z > odd_z + 2 {
            (false, 0)
        } else if odd_z > even_z + 2 {
            (true, 0)
        } else {
            (default_le, 0)
        }
    };
    let slice = &body[start..];
    let mut units = Vec::with_capacity(slice.len() / 2);
    for pair in slice.chunks_exact(2) {
        let u = if use_le {
            u16::from_le_bytes([pair[0], pair[1]])
        } else {
            u16::from_be_bytes([pair[0], pair[1]])
        };
        if u == 0 {
            break;
        }
        units.push(u);
    }
    String::from_utf16_lossy(&units)
}

pub(crate) fn clean_whitespace(s: &str) -> Option<String> {
    let mut out = String::with_capacity(s.len());
    let mut prev_ws = true;
    for ch in s.chars() {
        if ch == '\0' {
            continue;
        }
        if ch.is_whitespace() {
            if !prev_ws {
                out.push(' ');
                prev_ws = true;
            }
        } else {
            out.push(ch);
            prev_ws = false;
        }
    }
    let t = out.trim();
    (!t.is_empty()).then(|| t.to_string())
}

pub(crate) fn combine_make_model(make: Option<String>, model: Option<String>) -> Option<String> {
    match (make, model) {
        (Some(mk), Some(md)) => {
            if md.to_ascii_lowercase().starts_with(&mk.to_ascii_lowercase()) {
                Some(md)
            } else {
                Some(format!("{mk} {md}"))
            }
        }
        (Some(mk), None) => Some(mk),
        (None, Some(md)) => Some(md),
        (None, None) => None,
    }
}

pub(crate) fn sanitize_rel_reference_path(raw: &str) -> Option<String> {
    let trimmed = raw.trim().trim_matches('"').trim_matches('\'');
    if trimmed.is_empty() || trimmed.len() > 260 {
        return None;
    }
    if trimmed.starts_with('/')
        || trimmed.starts_with('\\')
        || trimmed.contains("://")
        || (trimmed.len() >= 2 && trimmed.as_bytes()[1] == b':')
    {
        return None;
    }
    let normalized = trimmed.replace('\\', "/");
    let mut parts = Vec::new();
    for seg in normalized.split('/') {
        if seg.is_empty() || seg == "." {
            continue;
        }
        if seg == ".." || seg.contains('\0') {
            return None;
        }
        parts.push(seg);
    }
    if parts.is_empty() {
        None
    } else {
        Some(parts.join("/"))
    }
}

pub(crate) fn push_unique_ref(refs: &mut Vec<String>, raw: &str) {
    if let Some(clean) = sanitize_rel_reference_path(raw) {
        if !refs.iter().any(|x| x.eq_ignore_ascii_case(&clean)) && refs.len() < 128 {
            refs.push(clean);
        }
    }
}

pub(crate) fn truncate_utf8_prefix(s: &str, max_bytes: usize) -> String {
    if s.len() <= max_bytes {
        return s.to_string();
    }
    let mut end = max_bytes;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    s[..end].to_string()
}

pub(crate) fn merge_meta_json_fields(
    existing: Option<String>,
    extra: serde_json::Map<String, Value>,
) -> Option<String> {
    if extra.is_empty() {
        return existing;
    }
    let mut map = existing
        .as_deref()
        .and_then(|s| serde_json::from_str::<Value>(s).ok())
        .and_then(|v| match v {
            Value::Object(m) => Some(m),
            _ => None,
        })
        .unwrap_or_default();
    for (k, v) in extra {
        map.insert(k, v);
    }
    Some(Value::Object(map).to_string())
}

/// Decode the 5 standard XML entities (`amp`, `lt`, `gt`, `quot`, `apos`), `nbsp`, and
/// numeric character references (`&#...;` / `&#x...;`). NEVER resolves custom/external entities.
#[inline]
pub(crate) fn decode_xml_entity(ent: &str) -> Option<char> {
    match ent {
        "amp" => Some('&'),
        "lt" => Some('<'),
        "gt" => Some('>'),
        "quot" => Some('"'),
        "apos" => Some('\''),
        "nbsp" => Some(' '),
        _ if ent.starts_with("#x") || ent.starts_with("#X") => {
            u32::from_str_radix(&ent[2..], 16).ok().and_then(char::from_u32)
        }
        _ if ent.starts_with('#') => ent[1..].parse::<u32>().ok().and_then(char::from_u32),
        _ => None,
    }
}

/// Zero-allocation ASCII case-insensitive substring search in `haystack[start..]`
/// where `needle_lower` is already ASCII lowercase. Returns offset relative to `haystack`.
#[inline]
pub(crate) fn find_ascii_ci(haystack: &[u8], start: usize, needle_lower: &[u8]) -> Option<usize> {
    let nlen = needle_lower.len();
    if nlen == 0 {
        return Some(start);
    }
    let slice = haystack.get(start..)?;
    if slice.len() < nlen {
        return None;
    }
    let first = needle_lower[0];
    let limit = slice.len() - nlen;
    let mut i = 0usize;
    while i <= limit {
        if slice[i].to_ascii_lowercase() == first
            && slice[i..i + nlen]
                .iter()
                .zip(needle_lower.iter())
                .all(|(a, b)| a.to_ascii_lowercase() == *b)
        {
            return Some(start + i);
        }
        i += 1;
    }
    None
}
