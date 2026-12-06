//! Pure-Rust OpenType / TrueType / TTC / WOFF / WOFF2 font header probe.

use std::io::{Read, Seek, SeekFrom};

use super::io::{decode_utf16be, inflate_zlib, read_exact_bounded_at};
use super::{FontAxisSpec, FontProbeMeta, MediaMetaProbe};

const MAX_FONT_TABLE_BYTES: usize = 4 * 1024 * 1024;
const MAX_WOFF2_STREAM_BYTES: usize = 32 * 1024 * 1024;

/// W3C WOFF 2.0 Known Table Tags (Section 5.1, Table 1, indices 0..=62).
const WOFF2_KNOWN_TAGS: [[u8; 4]; 63] = [
    *b"cmap", *b"head", *b"hhea", *b"hmtx", *b"maxp", *b"name", *b"OS/2", *b"post", *b"cvt ",
    *b"fpgm", *b"glyf", *b"loca", *b"prep", *b"CFF ", *b"VORG", *b"EBDT", *b"EBLC", *b"gasp",
    *b"hdmx", *b"kern", *b"LTSH", *b"PCLT", *b"VDMX", *b"vhea", *b"vmtx", *b"BASE", *b"GDEF",
    *b"GPOS", *b"GSUB", *b"EBSC", *b"JSTF", *b"MATH", *b"CBDT", *b"CBLC", *b"COLR", *b"CPAL",
    *b"SVG ", *b"sbix", *b"acnt", *b"avar", *b"bdat", *b"bloc", *b"bsln", *b"cvar", *b"fdsc",
    *b"feat", *b"fmtx", *b"fvar", *b"gvar", *b"hsty", *b"just", *b"lcar", *b"mort", *b"morx",
    *b"opbd", *b"prop", *b"trak", *b"Zapf", *b"Silf", *b"Glat", *b"Gloc", *b"Feat", *b"Sill",
];

fn read_uint_base128(data: &[u8], pos: &mut usize) -> Option<u32> {
    let mut accum: u32 = 0;
    for i in 0..5 {
        let b = *data.get(*pos)?;
        *pos += 1;
        // Leading zero bytes are disallowed by WOFF2 spec.
        if i == 0 && b == 0x80 {
            return None;
        }
        // Prevent u32 overflow before shifting.
        if (accum & 0xFE00_0000) != 0 {
            return None;
        }
        accum = (accum << 7) | u32::from(b & 0x7F);
        if (b & 0x80) == 0 {
            return Some(accum);
        }
    }
    None
}

fn read_255_uint16(data: &[u8], pos: &mut usize) -> Option<u16> {
    let code = *data.get(*pos)?;
    *pos += 1;
    match code {
        253 => {
            let b0 = *data.get(*pos)?;
            let b1 = *data.get(*pos + 1)?;
            *pos += 2;
            Some(u16::from_be_bytes([b0, b1]))
        }
        254 => {
            let v = *data.get(*pos)?;
            *pos += 1;
            Some(u16::from(v) + 506)
        }
        255 => {
            let v = *data.get(*pos)?;
            *pos += 1;
            Some(u16::from(v) + 253)
        }
        other => Some(u16::from(other)),
    }
}

#[cfg(target_os = "macos")]
mod macos_brotli {
    use std::ffi::c_void;

    const COMPRESSION_BROTLI: u32 = 0xB02;

    #[link(name = "compression")]
    extern "C" {
        fn compression_decode_buffer(
            dst_buffer: *mut u8,
            dst_size: usize,
            src_buffer: *const u8,
            src_size: usize,
            scratch_buffer: *mut c_void,
            algorithm: u32,
        ) -> usize;

        #[cfg(test)]
        fn compression_encode_buffer(
            dst_buffer: *mut u8,
            dst_size: usize,
            src_buffer: *const u8,
            src_size: usize,
            scratch_buffer: *mut c_void,
            algorithm: u32,
        ) -> usize;
    }

    pub(super) fn decompress_brotli(src: &[u8], expected_len: usize, max_len: usize) -> Option<Vec<u8>> {
        if src.is_empty() || expected_len == 0 || expected_len > max_len {
            return None;
        }
        let cap = expected_len.saturating_add(64).min(max_len);
        let mut dst = vec![0u8; cap];
        let out_len = unsafe {
            compression_decode_buffer(
                dst.as_mut_ptr(),
                dst.len(),
                src.as_ptr(),
                src.len(),
                std::ptr::null_mut(),
                COMPRESSION_BROTLI,
            )
        };
        if out_len == 0 || out_len > dst.len() {
            return None;
        }
        dst.truncate(out_len);
        Some(dst)
    }

    #[cfg(test)]
    pub(super) fn compress_brotli(src: &[u8]) -> Option<Vec<u8>> {
        let cap = src.len().saturating_add(4096);
        let mut dst = vec![0u8; cap];
        let out_len = unsafe {
            compression_encode_buffer(
                dst.as_mut_ptr(),
                dst.len(),
                src.as_ptr(),
                src.len(),
                std::ptr::null_mut(),
                COMPRESSION_BROTLI,
            )
        };
        if out_len == 0 || out_len > dst.len() {
            return None;
        }
        dst.truncate(out_len);
        Some(dst)
    }
}

#[cfg(not(target_os = "macos"))]
mod macos_brotli {
    pub(super) fn decompress_brotli(_src: &[u8], _expected_len: usize, _max_len: usize) -> Option<Vec<u8>> {
        None
    }
}

#[cfg(all(test, target_os = "macos"))]
pub(crate) fn test_compress_brotli(src: &[u8]) -> Option<Vec<u8>> {
    macos_brotli::compress_brotli(src)
}

fn inflate_woff1_table(comp: &[u8], orig_len: usize) -> Option<Vec<u8>> {
    if orig_len == 0 || orig_len > MAX_FONT_TABLE_BYTES {
        return None;
    }
    if comp.len() == orig_len {
        return Some(comp.to_vec());
    }
    if comp.len() > orig_len {
        return None;
    }
    let out = inflate_zlib(comp, orig_len).ok()?;
    (out.len() == orig_len).then_some(out)
}

#[derive(Default)]
struct FontTables {
    format: Option<String>,
    face_count: u16,
    name: Option<Vec<u8>>,
    os2: Option<Vec<u8>>,
    fvar: Option<Vec<u8>>,
    cmap: Option<Vec<u8>>,
}

fn load_font_tables<R: Read + Seek>(r: &mut R) -> Option<FontTables> {
    r.seek(SeekFrom::Start(0)).ok()?;
    let mut hdr = [0u8; 48];
    let n = r.read(&mut hdr).ok()?;
    if n < 12 {
        return None;
    }
    let sig = &hdr[0..4];
    let mut tables = FontTables::default();

    // WOFF 2.0 (`wOF2`): parse header, table directory, optional TTC CollectionHeader,
    // and decompress the Brotli table stream (via macOS libcompression) to extract
    // `name`, `OS/2`, `fvar`, and `cmap` tables.
    if sig == b"wOF2" {
        if n < 48 {
            return None;
        }
        tables.format = Some("woff2".to_string());
        tables.face_count = 1;

        let flavor = &hdr[4..8];
        let _woff_length = u32::from_be_bytes([hdr[8], hdr[9], hdr[10], hdr[11]]) as usize;
        let num_tables = u16::from_be_bytes([hdr[12], hdr[13]]) as usize;
        let total_sfnt_size = u32::from_be_bytes([hdr[16], hdr[17], hdr[18], hdr[19]]) as usize;
        let total_compressed_size = u32::from_be_bytes([hdr[20], hdr[21], hdr[22], hdr[23]]) as usize;

        if num_tables == 0 || num_tables > 512 {
            return Some(tables);
        }

        // Read bounded table directory + optional CollectionHeader region starting at offset 48.
        let dir_probe_cap = (num_tables * 16 + 4096).min(128 * 1024);
        let mut dir_buf = Vec::with_capacity(dir_probe_cap.min(8192));
        if r.seek(SeekFrom::Start(48)).is_ok() {
            let mut take = r.take(dir_probe_cap as u64);
            let _ = take.read_to_end(&mut dir_buf);
        }

        let mut pos = 0usize;
        let mut entries: Vec<([u8; 4], usize, bool)> = Vec::with_capacity(num_tables);
        let mut total_uncomp: usize = 0;
        let mut dir_ok = true;
        for _ in 0..num_tables {
            let Some(&flags) = dir_buf.get(pos) else {
                dir_ok = false;
                break;
            };
            pos += 1;
            let known_idx = (flags & 0x3F) as usize;
            let xform_ver = (flags >> 6) & 0x03;
            let tag: [u8; 4] = if known_idx == 63 {
                if pos + 4 > dir_buf.len() {
                    dir_ok = false;
                    break;
                }
                let t = [dir_buf[pos], dir_buf[pos + 1], dir_buf[pos + 2], dir_buf[pos + 3]];
                pos += 4;
                t
            } else {
                WOFF2_KNOWN_TAGS[known_idx]
            };

            let Some(orig_len) = read_uint_base128(&dir_buf, &mut pos) else {
                dir_ok = false;
                break;
            };
            let has_xform_len = if known_idx == 10 || known_idx == 11 {
                // glyf / loca: transform version 0 is transformed; 3 is null transform
                xform_ver == 0
            } else {
                // all other tables: transform version 0 is null transform
                xform_ver != 0
            };
            let stream_len = if has_xform_len {
                let Some(xl) = read_uint_base128(&dir_buf, &mut pos) else {
                    dir_ok = false;
                    break;
                };
                xl as usize
            } else {
                orig_len as usize
            };
            total_uncomp = total_uncomp.saturating_add(stream_len);
            entries.push((tag, stream_len, !has_xform_len));
        }

        if !dir_ok {
            return Some(tables);
        }

        // Parse CollectionHeader when flavor == "ttcf" to get real face_count and advance to Brotli stream.
        if flavor == b"ttcf" {
            if pos + 4 <= dir_buf.len() {
                pos += 4; // version
                if let Some(num_fonts) = read_255_uint16(&dir_buf, &mut pos) {
                    if num_fonts > 0 {
                        tables.face_count = num_fonts;
                    }
                    let mut coll_ok = true;
                    for _ in 0..num_fonts {
                        let Some(ft_cnt) = read_255_uint16(&dir_buf, &mut pos) else {
                            coll_ok = false;
                            break;
                        };
                        if pos + 4 > dir_buf.len() {
                            coll_ok = false;
                            break;
                        }
                        pos += 4; // font flavor
                        for _ in 0..ft_cnt {
                            if read_255_uint16(&dir_buf, &mut pos).is_none() {
                                coll_ok = false;
                                break;
                            }
                        }
                        if !coll_ok {
                            break;
                        }
                    }
                    if !coll_ok {
                        return Some(tables);
                    }
                }
            }
        }

        let stream_offset = 48u64.saturating_add(pos as u64);
        let expected_stream_len = total_uncomp.max(total_sfnt_size.min(MAX_WOFF2_STREAM_BYTES));
        if total_compressed_size > 0
            && total_compressed_size <= MAX_WOFF2_STREAM_BYTES
            && total_uncomp > 0
            && total_uncomp <= MAX_WOFF2_STREAM_BYTES
        {
            if let Some(comp_buf) =
                read_exact_bounded_at(r, stream_offset, total_compressed_size, MAX_WOFF2_STREAM_BYTES)
            {
                if let Some(raw_stream) =
                    macos_brotli::decompress_brotli(&comp_buf, expected_stream_len, MAX_WOFF2_STREAM_BYTES)
                {
                    let mut off = 0usize;
                    for (tag, len, untransformed) in entries {
                        let Some(end) = off.checked_add(len) else {
                            break;
                        };
                        if end > raw_stream.len() {
                            break;
                        }
                        if untransformed && len <= MAX_FONT_TABLE_BYTES {
                            match &tag {
                                b"name" => tables.name = Some(raw_stream[off..end].to_vec()),
                                b"OS/2" => tables.os2 = Some(raw_stream[off..end].to_vec()),
                                b"fvar" => tables.fvar = Some(raw_stream[off..end].to_vec()),
                                b"cmap" => tables.cmap = Some(raw_stream[off..end].to_vec()),
                                _ => {}
                            }
                        }
                        off = end;
                    }
                }
            }
        }
        return Some(tables);
    }

    // WOFF 1.0 (`wOFF`) — inflate ONLY `name`, `OS/2`, `fvar`, `cmap`
    if sig == b"wOFF" {
        if n < 44 {
            return None;
        }
        let num_tables = u16::from_be_bytes([hdr[12], hdr[13]]) as usize;
        if num_tables == 0 || num_tables > 256 {
            return None;
        }
        tables.format = Some("woff".to_string());
        tables.face_count = 1;
        let dir_bytes = read_exact_bounded_at(r, 44, num_tables * 20, 64 * 1024)?;
        for i in 0..num_tables {
            let e = &dir_bytes[i * 20..(i + 1) * 20];
            let tag = &e[0..4];
            if !matches!(tag, b"name" | b"OS/2" | b"fvar" | b"cmap") {
                continue;
            }
            let off = u32::from_be_bytes([e[4], e[5], e[6], e[7]]) as u64;
            let comp_len = u32::from_be_bytes([e[8], e[9], e[10], e[11]]) as usize;
            let orig_len = u32::from_be_bytes([e[12], e[13], e[14], e[15]]) as usize;
            if comp_len == 0 || orig_len == 0 || comp_len > MAX_FONT_TABLE_BYTES || orig_len > MAX_FONT_TABLE_BYTES {
                continue;
            }
            let Some(comp_buf) = read_exact_bounded_at(r, off, comp_len, MAX_FONT_TABLE_BYTES) else {
                continue;
            };
            let Some(raw) = inflate_woff1_table(&comp_buf, orig_len) else {
                continue;
            };
            match tag {
                b"name" => tables.name = Some(raw),
                b"OS/2" => tables.os2 = Some(raw),
                b"fvar" => tables.fvar = Some(raw),
                b"cmap" => tables.cmap = Some(raw),
                _ => {}
            }
        }
        return Some(tables);
    }

    // TTC/OTC (`ttcf`) or standalone SFNT (`00010000`, `OTTO`, `true`, `typ1`)
    let sfnt_off = if sig == b"ttcf" {
        if n < 16 {
            return None;
        }
        let num_fonts = u32::from_be_bytes([hdr[8], hdr[9], hdr[10], hdr[11]]);
        if num_fonts == 0 {
            return None;
        }
        tables.format = Some("ttc".to_string());
        tables.face_count = num_fonts.min(u16::MAX as u32) as u16;
        u32::from_be_bytes([hdr[12], hdr[13], hdr[14], hdr[15]]) as u64
    } else if sig == &[0x00, 0x01, 0x00, 0x00] || sig == b"true" || sig == b"typ1" {
        tables.format = Some("ttf".to_string());
        tables.face_count = 1;
        0u64
    } else if sig == b"OTTO" {
        tables.format = Some("otf".to_string());
        tables.face_count = 1;
        0u64
    } else {
        return None;
    };

    let sfnt_hdr = read_exact_bounded_at(r, sfnt_off, 12, 12)?;
    let num_tables = u16::from_be_bytes([sfnt_hdr[4], sfnt_hdr[5]]) as usize;
    if num_tables == 0 || num_tables > 256 {
        return Some(tables);
    }
    let dir_bytes = read_exact_bounded_at(r, sfnt_off.saturating_add(12), num_tables * 16, 64 * 1024)?;
    for i in 0..num_tables {
        let e = &dir_bytes[i * 16..(i + 1) * 16];
        let tag = &e[0..4];
        if !matches!(tag, b"name" | b"OS/2" | b"fvar" | b"cmap") {
            continue;
        }
        let off = u32::from_be_bytes([e[8], e[9], e[10], e[11]]) as u64;
        let len = u32::from_be_bytes([e[12], e[13], e[14], e[15]]) as usize;
        let Some(raw) = read_exact_bounded_at(r, off, len, MAX_FONT_TABLE_BYTES) else {
            continue;
        };
        match tag {
            b"name" => tables.name = Some(raw),
            b"OS/2" => tables.os2 = Some(raw),
            b"fvar" => tables.fvar = Some(raw),
            b"cmap" => tables.cmap = Some(raw),
            _ => {}
        }
    }
    Some(tables)
}

fn classify_font_license(lic_desc: &str, lic_url: &str, copyright: &str) -> (Option<String>, bool) {
    let combined = format!("{lic_desc}\n{lic_url}\n{copyright}");
    let low = combined.to_ascii_lowercase();
    if low.trim().is_empty() {
        return (None, false);
    }
    if low.contains("open font license")
        || low.contains("scripts.sil.org/ofl")
        || low.contains("sil ofl")
        || low.contains("ofl-1.")
        || low.contains("ofl 1.")
        || low.contains("openfontlicense")
    {
        return (Some("OFL-1.1".to_string()), true);
    }
    if low.contains("apache license")
        || low.contains("apache-2")
        || low.contains("apache.org/licenses")
    {
        return (Some("Apache-2.0".to_string()), true);
    }
    if low.contains("mit license")
        || low.contains("opensource.org/licenses/mit")
        || low.contains("permission is hereby granted, free of charge")
    {
        return (Some("MIT".to_string()), true);
    }
    if low.contains("public domain") || low.contains("cc0") || low.contains("unlicense") {
        return (Some("Public-Domain".to_string()), true);
    }
    if low.contains("gnu general public license")
        || (low.contains("gpl") && low.contains("font exception"))
    {
        return (Some("GPL".to_string()), true);
    }
    if low.contains("personal use only")
        || low.contains("for personal use")
        || low.contains("non-commercial")
        || low.contains("noncommercial")
        || low.contains("not for commercial")
        || combined.contains("仅限个人")
        || combined.contains("个人非商用")
        || combined.contains("禁止商用")
        || combined.contains("不可商用")
    {
        return (Some("Personal-Only".to_string()), false);
    }
    if low.contains("ubuntu font licence")
        || low.contains("free for commercial")
        || low.contains("commercial use allowed")
        || low.contains("free for personal and commercial")
        || combined.contains("免费商用")
        || combined.contains("可商用")
        || combined.contains("全媒体免费")
    {
        return (Some("Free-Commercial".to_string()), true);
    }
    if !lic_desc.trim().is_empty() || !copyright.trim().is_empty() {
        return (Some("Proprietary".to_string()), false);
    }
    (None, false)
}

fn cmap_format4_has_glyph(sub: &[u8], cp: u32) -> bool {
    if cp > 0xFFFF || sub.len() < 16 {
        return false;
    }
    let seg_count_x2 = u16::from_be_bytes([sub[6], sub[7]]) as usize;
    if seg_count_x2 < 2 || (seg_count_x2 & 1) != 0 {
        return false;
    }
    let seg_count = seg_count_x2 / 2;
    let end_off = 14usize;
    let start_off = end_off + seg_count_x2 + 2;
    let delta_off = start_off + seg_count_x2;
    let range_off = delta_off + seg_count_x2;
    if range_off + seg_count_x2 > sub.len() {
        return false;
    }
    let cp16 = cp as u16;
    // Binary search endCode[0..seg_count] for first endCode >= cp16
    let mut lo = 0usize;
    let mut hi = seg_count;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let p = end_off + mid * 2;
        let end_code = u16::from_be_bytes([sub[p], sub[p + 1]]);
        if end_code < cp16 {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if lo >= seg_count {
        return false;
    }
    let start_p = start_off + lo * 2;
    let start_code = u16::from_be_bytes([sub[start_p], sub[start_p + 1]]);
    if cp16 < start_code {
        return false;
    }
    let delta_p = delta_off + lo * 2;
    let id_delta = u16::from_be_bytes([sub[delta_p], sub[delta_p + 1]]);
    let ro_p = range_off + lo * 2;
    let id_range_off = u16::from_be_bytes([sub[ro_p], sub[ro_p + 1]]) as usize;
    let glyph_id = if id_range_off == 0 {
        cp16.wrapping_add(id_delta)
    } else {
        let g_off = ro_p
            .saturating_add(id_range_off)
            .saturating_add(((cp16 - start_code) as usize).saturating_mul(2));
        if g_off + 2 > sub.len() {
            return false;
        }
        let raw_gid = u16::from_be_bytes([sub[g_off], sub[g_off + 1]]);
        if raw_gid == 0 {
            0
        } else {
            raw_gid.wrapping_add(id_delta)
        }
    };
    glyph_id != 0
}

fn cmap_format12_has_glyph(sub: &[u8], cp: u32) -> bool {
    if sub.len() < 16 {
        return false;
    }
    let num_groups = u32::from_be_bytes([sub[12], sub[13], sub[14], sub[15]]) as usize;
    let max_groups = (sub.len() - 16) / 12;
    let n = num_groups.min(max_groups);
    if n == 0 {
        return false;
    }
    let mut lo = 0usize;
    let mut hi = n;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let p = 16 + mid * 12;
        let end_cp = u32::from_be_bytes([sub[p + 4], sub[p + 5], sub[p + 6], sub[p + 7]]);
        if end_cp < cp {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    if lo >= n {
        return false;
    }
    let p = 16 + lo * 12;
    let start_cp = u32::from_be_bytes([sub[p], sub[p + 1], sub[p + 2], sub[p + 3]]);
    let end_cp = u32::from_be_bytes([sub[p + 4], sub[p + 5], sub[p + 6], sub[p + 7]]);
    let start_gid = u32::from_be_bytes([sub[p + 8], sub[p + 9], sub[p + 10], sub[p + 11]]);
    if cp < start_cp || cp > end_cp {
        return false;
    }
    start_gid.saturating_add(cp - start_cp) != 0
}

/// Detect exact SC/TC/JP/KR CJK glyph coverage bitmask from OpenType `cmap` Format 4/12.
/// Bits: `bit0 = SC`, `bit1 = TC`, `bit2 = JP`, `bit3 = KR`.
fn cmap_detect_cjk_mask(cmap: &[u8]) -> u8 {
    if cmap.len() < 4 {
        return 0;
    }
    let num_tables = u16::from_be_bytes([cmap[2], cmap[3]]) as usize;
    let mut fmt12_sub: Option<&[u8]> = None;
    let mut fmt4_sub: Option<&[u8]> = None;
    for i in 0..num_tables.min(64) {
        let r = 4 + i * 8;
        if r + 8 > cmap.len() {
            break;
        }
        let pid = u16::from_be_bytes([cmap[r], cmap[r + 1]]);
        let eid = u16::from_be_bytes([cmap[r + 2], cmap[r + 3]]);
        let sub_off = u32::from_be_bytes([cmap[r + 4], cmap[r + 5], cmap[r + 6], cmap[r + 7]]) as usize;
        if sub_off + 4 > cmap.len() {
            continue;
        }
        // Only Unicode-encoded subtables (Platform 0 Unicode or Platform 3 Windows Unicode)
        if !((pid == 3 && (eid == 1 || eid == 10)) || pid == 0) {
            continue;
        }
        let sub = &cmap[sub_off..];
        let fmt = u16::from_be_bytes([sub[0], sub[1]]);
        if fmt == 12 && fmt12_sub.is_none() {
            fmt12_sub = Some(sub);
        } else if fmt == 4 && fmt4_sub.is_none() {
            fmt4_sub = Some(sub);
        }
    }

    let has_cp = |cp: u32| -> bool {
        if let Some(s12) = fmt12_sub {
            if cmap_format12_has_glyph(s12, cp) {
                return true;
            }
        }
        if let Some(s4) = fmt4_sub {
            if cmap_format4_has_glyph(s4, cp) {
                return true;
            }
        }
        false
    };

    // High-signal script-distinctive probe characters (require >= 2 hits per script)
    const SC_PROBES: &[u32] = &[0x56FD, 0x4F53, 0x8BF4, 0x53D1, 0x4E1C, 0x8FD9]; // 国体说发东这
    const TC_PROBES: &[u32] = &[0x570B, 0x9AD4, 0x8AAA, 0x767C, 0x6771, 0x9019]; // 國體說發東這
    const JP_PROBES: &[u32] = &[0x3042, 0x3044, 0x306E, 0x30A2, 0x30AB, 0x30F3]; // あいのアカン
    const KR_PROBES: &[u32] = &[0xAC00, 0xB098, 0xB2E4, 0xD55C, 0xAE00, 0xC774]; // 가나다한글이

    let mut mask = 0u8;
    if SC_PROBES.iter().filter(|&&c| has_cp(c)).count() >= 2 {
        mask |= 1 << 0;
    }
    if TC_PROBES.iter().filter(|&&c| has_cp(c)).count() >= 2 {
        mask |= 1 << 1;
    }
    if JP_PROBES.iter().filter(|&&c| has_cp(c)).count() >= 2 {
        mask |= 1 << 2;
    }
    if KR_PROBES.iter().filter(|&&c| has_cp(c)).count() >= 2 {
        mask |= 1 << 3;
    }
    mask
}

fn classify_font_style(
    panose: Option<[u8; 10]>,
    s_family_class: Option<u16>,
    family: Option<&str>,
    subfamily: Option<&str>,
) -> Option<String> {
    if let Some(p) = panose {
        if p[3] == 9 {
            return Some("mono".to_string());
        }
        if p[0] == 3 {
            return Some("script".to_string());
        }
        if p[0] == 4 || p[0] == 5 {
            return Some("display".to_string());
        }
        if (2..=10).contains(&p[1]) {
            return Some("serif".to_string());
        }
        if (11..=15).contains(&p[1]) {
            return Some("sans".to_string());
        }
    }
    if let Some(sfc) = s_family_class {
        match sfc >> 8 {
            1..=5 | 7 => return Some("serif".to_string()),
            8 => return Some("sans".to_string()),
            9 => return Some("display".to_string()),
            10 => return Some("script".to_string()),
            _ => {}
        }
    }
    let combined = format!(
        "{} {}",
        family.unwrap_or(""),
        subfamily.unwrap_or("")
    );
    let low = combined.to_ascii_lowercase();
    if low.contains("mono") || low.contains("code") || low.contains("console") || low.contains("courier") {
        Some("mono".to_string())
    } else if low.contains("sans") || low.contains("gothic") || low.contains("grotesk") || low.contains("hei") || combined.contains("黑") {
        Some("sans".to_string())
    } else if low.contains("serif") || low.contains("song") || low.contains("ming") || combined.contains("宋") || combined.contains("明") {
        Some("serif".to_string())
    } else if low.contains("script") || low.contains("hand") || low.contains("brush") || low.contains("cursive") || combined.contains("楷") || combined.contains("行书") {
        Some("script".to_string())
    } else if low.contains("display") || low.contains("poster") || low.contains("headline") {
        Some("display".to_string())
    } else {
        None
    }
}

fn parse_font_tables(tables: FontTables) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    let mut meta = FontProbeMeta {
        format: tables.format,
        face_count: tables.face_count,
        ..Default::default()
    };

    // 1. `name` table: NameID 16->1 Typographic Family, 17->2 Subfamily, Chinese langID, License 13/14/0
    let mut fam_en: Option<(u8, String)> = None;
    let mut fam_zh: Option<(u8, String)> = None;
    let mut fam_any: Option<(u8, String)> = None;
    let mut sub_en: Option<(u8, String)> = None;
    let mut sub_zh: Option<(u8, String)> = None;
    let mut sub_any: Option<(u8, String)> = None;
    let mut lic_desc = String::new();
    let mut lic_url = String::new();
    let mut copyright = String::new();

    if let Some(ref tbl) = tables.name {
        if tbl.len() >= 6 {
            let count = u16::from_be_bytes([tbl[2], tbl[3]]) as usize;
            let str_off = u16::from_be_bytes([tbl[4], tbl[5]]) as usize;
            for i in 0..count.min(1024) {
                let r = 6 + i * 12;
                if r + 12 > tbl.len() {
                    break;
                }
                let pid = u16::from_be_bytes([tbl[r], tbl[r + 1]]);
                let lid = u16::from_be_bytes([tbl[r + 4], tbl[r + 5]]);
                let nid = u16::from_be_bytes([tbl[r + 6], tbl[r + 7]]);
                if !matches!(nid, 0 | 1 | 2 | 13 | 14 | 16 | 17) {
                    continue;
                }
                let slen = u16::from_be_bytes([tbl[r + 8], tbl[r + 9]]) as usize;
                let soff = str_off.saturating_add(u16::from_be_bytes([tbl[r + 10], tbl[r + 11]]) as usize);
                if slen == 0 || soff.checked_add(slen).is_none_or(|e| e > tbl.len()) {
                    continue;
                }
                let raw = &tbl[soff..soff + slen];
                let text = if pid == 3 || pid == 0 {
                    decode_utf16be(raw)
                } else {
                    String::from_utf8_lossy(raw).into_owned()
                };
                let clean = text.trim_matches('\0').trim().to_string();
                if clean.is_empty() {
                    continue;
                }

                let is_en = (pid == 3 && lid == 0x0409) || (pid == 1 && lid == 0) || (pid == 0 && lid == 0);
                let is_zh_sc = (pid == 3 && lid == 0x0804) || (pid == 1 && lid == 33);
                let is_zh = is_zh_sc
                    || (pid == 3 && matches!(lid, 0x0404 | 0x0C04 | 0x1004 | 0x1404))
                    || (pid == 1 && lid == 19);

                let typographic_bonus: u8 = if nid == 16 || nid == 17 { 10 } else { 0 };
                let plat_score: u8 = if pid == 3 { 3 } else if pid == 0 { 2 } else { 1 };

                let update_slot = |slot: &mut Option<(u8, String)>, prio: u8, val: &str| {
                    if slot.as_ref().is_none_or(|(p, _)| prio > *p) {
                        *slot = Some((prio, val.to_string()));
                    }
                };

                match nid {
                    16 | 1 => {
                        if is_en {
                            update_slot(&mut fam_en, typographic_bonus + plat_score, &clean);
                        }
                        if is_zh {
                            let zh_bonus = if is_zh_sc { 2 } else { 1 };
                            update_slot(&mut fam_zh, typographic_bonus + plat_score + zh_bonus, &clean);
                        }
                        update_slot(&mut fam_any, typographic_bonus + plat_score, &clean);
                    }
                    17 | 2 => {
                        if is_en {
                            update_slot(&mut sub_en, typographic_bonus + plat_score, &clean);
                        }
                        if is_zh {
                            let zh_bonus = if is_zh_sc { 2 } else { 1 };
                            update_slot(&mut sub_zh, typographic_bonus + plat_score + zh_bonus, &clean);
                        }
                        update_slot(&mut sub_any, typographic_bonus + plat_score, &clean);
                    }
                    13 => {
                        if lic_desc.is_empty() || (pid == 3 && lid == 0x0409) {
                            lic_desc = clean;
                        }
                    }
                    14 => {
                        if lic_url.is_empty() || (pid == 3 && lid == 0x0409) {
                            lic_url = clean;
                        }
                    }
                    0 => {
                        if copyright.is_empty() || (pid == 3 && lid == 0x0409) {
                            copyright = clean;
                        }
                    }
                    _ => {}
                }
            }
        }
    }

    meta.family_en = fam_en.map(|x| x.1);
    meta.family_zh = fam_zh.map(|x| x.1);
    meta.family = meta
        .family_en
        .clone()
        .or_else(|| meta.family_zh.clone())
        .or_else(|| fam_any.map(|x| x.1));
    meta.subfamily = sub_en
        .map(|x| x.1)
        .or_else(|| sub_zh.map(|x| x.1))
        .or_else(|| sub_any.map(|x| x.1));

    let (lic, comm_ok) = classify_font_license(&lic_desc, &lic_url, &copyright);
    meta.license = lic;
    meta.commercial_ok = comm_ok;

    // 2. `OS/2` table: Weight, Italic, PANOSE, sFamilyClass, legacy UnicodeRange fallback
    let mut panose: Option<[u8; 10]> = None;
    let mut s_family_class: Option<u16> = None;
    let mut os2_has_cjk_fallback = false;
    if let Some(ref os2) = tables.os2 {
        if os2.len() >= 6 {
            let w = u16::from_be_bytes([os2[4], os2[5]]);
            if (1..=1000).contains(&w) {
                meta.weight_class = Some(w);
            }
        }
        if os2.len() >= 42 {
            s_family_class = Some(u16::from_be_bytes([os2[30], os2[31]]));
            let mut p = [0u8; 10];
            p.copy_from_slice(&os2[32..42]);
            if p.iter().any(|&b| b != 0) {
                panose = Some(p);
            }
        }
        if os2.len() >= 58 {
            let range2 = u32::from_be_bytes([os2[46], os2[47], os2[48], os2[49]]);
            if (range2 & (1u32 << 27)) != 0 || (range2 & (1u32 << 16)) != 0 {
                os2_has_cjk_fallback = true;
            }
        }
        if os2.len() >= 64 {
            let fs_sel = u16::from_be_bytes([os2[62], os2[63]]);
            if (fs_sel & 0x0001) != 0 || (fs_sel & 0x0200) != 0 {
                meta.is_italic = true;
            }
        }
    }
    if !meta.is_italic {
        if let Some(ref sub) = meta.subfamily {
            let low = sub.to_ascii_lowercase();
            if low.contains("italic") || low.contains("oblique") {
                meta.is_italic = true;
            }
        }
    }
    meta.style_class = classify_font_style(
        panose,
        s_family_class,
        meta.family.as_deref(),
        meta.subfamily.as_deref(),
    );

    // 3. `cmap` table: authoritative Format 4/12 SC/TC/JP/KR glyph probe
    if let Some(ref cmap) = tables.cmap {
        let mask = cmap_detect_cjk_mask(cmap);
        meta.cjk_mask = mask;
        meta.has_cjk = mask != 0;
    } else {
        meta.has_cjk = os2_has_cjk_fallback;
    }

    // 4. `fvar` table: variable font axes (`tag`, `min`, `default`, `max`)
    if let Some(ref tbl) = tables.fvar {
        if tbl.len() >= 16 {
            meta.is_variable = true;
            let axes_off = u16::from_be_bytes([tbl[4], tbl[5]]) as usize;
            let axis_cnt = u16::from_be_bytes([tbl[8], tbl[9]]) as usize;
            let axis_sz = u16::from_be_bytes([tbl[10], tbl[11]]) as usize;
            if axis_sz >= 20 {
                let fixed_to_f64 = |b: &[u8]| -> f64 {
                    let raw = i32::from_be_bytes([b[0], b[1], b[2], b[3]]);
                    ((raw as f64 / 65536.0) * 100.0).round() / 100.0
                };
                for i in 0..axis_cnt.min(16) {
                    let p = axes_off.saturating_add(i * axis_sz);
                    if p + 16 <= tbl.len() {
                        if let Ok(tag) = std::str::from_utf8(&tbl[p..p + 4]) {
                            meta.axes.push(tag.to_string());
                            meta.axes_detail.push(FontAxisSpec {
                                tag: tag.to_string(),
                                min: fixed_to_f64(&tbl[p + 4..p + 8]),
                                default: fixed_to_f64(&tbl[p + 8..p + 12]),
                                max: fixed_to_f64(&tbl[p + 12..p + 16]),
                            });
                        }
                    }
                }
            }
        }
    }

    out.font = Some(meta);
    out
}


pub(crate) fn probe_font_reader<R: Read + Seek>(r: &mut R) -> MediaMetaProbe {
    match load_font_tables(r) {
        Some(tables) => parse_font_tables(tables),
        None => MediaMetaProbe::default(),
    }
}
