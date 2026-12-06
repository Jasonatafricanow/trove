//! Shared unit-test fixtures and synthetic binary helpers for `trove-core`.

use std::path::PathBuf;
use std::time::{SystemTime, UNIX_EPOCH};

pub(crate) fn unique_temp_path(prefix: &str, suffix: &str) -> PathBuf {
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_nanos();
    std::env::temp_dir().join(format!("{prefix}_{}_{nanos}{suffix}", std::process::id()))
}

pub(crate) fn make_folder(id: &str, name: &str) -> trove_store::FolderCreate {
    trove_store::FolderCreate {
        id: id.into(),
        parent_id: None,
        name: name.into(),
        description: String::new(),
        icon: String::new(),
        icon_color: String::new(),
        source: "virtual".into(),
        fs_rel_dir: None,
        sort_order: 0,
        order_by: "GLOBAL".into(),
        sort_increase: true,
        ai_indexing_allowed: true,
        mcp_visible: true,
        cloud_ai_allowed: false,
        blueprint_json: None,
        extra_json: None,
    }
}

pub(crate) fn make_asset_row(id: &str, name: &str, ext: &str) -> trove_store::AssetRow {
    trove_store::AssetRow {
        id: id.into(),
        root_id: "managed".into(),
        rel_path: trove_store::managed_media_rel_path(id, name, ext),
        fs_dev: None,
        fs_ino: None,
        content_prefix_sha1: None,
        content_sha256: None,
        name: name.into(),
        ext: ext.into(),
        mime: None,
        width: None,
        height: None,
        size_bytes: 1024,
        duration_sec: None,
        btime_ms: 1000,
        mtime_ms: 1000,
        file_mtime_ns: 0,
        star: 0,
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
    }
}

pub(crate) fn make_upsert(asset: trove_store::AssetRow) -> trove_store::AssetUpsert {
    trove_store::AssetUpsert {
        asset,
        folder_ids: Vec::new(),
        tags: Vec::new(),
        shadow_tags: Vec::new(),
        exif: None,
        ai_meta: None,
        ocr: None,
        person_ids: Vec::new(),
    }
}

pub(crate) fn make_box(typ: &[u8; 4], body: &[u8]) -> Vec<u8> {
    let sz = (8 + body.len()) as u32;
    let mut out = Vec::with_capacity(sz as usize);
    out.extend_from_slice(&sz.to_be_bytes());
    out.extend_from_slice(typ);
    out.extend_from_slice(body);
    out
}

pub(crate) fn adler32(data: &[u8]) -> u32 {
    const MOD: u32 = 65521;
    let (mut s1, mut s2) = (1u32, 0u32);
    for &b in data {
        s1 = (s1 + b as u32) % MOD;
        s2 = (s2 + s1) % MOD;
    }
    (s2 << 16) | s1
}

/// Build an uncompressed 24-bit bottom-up Windows BMP image from a `(x, y) -> [r, g, b]` generator.
pub(crate) fn build_bmp24(w: u32, h: u32, mut pixel_rgb: impl FnMut(u32, u32) -> [u8; 3]) -> Vec<u8> {
    let row_stride = ((w as usize * 3) + 3) & !3;
    let px_bytes = row_stride * h as usize;
    let file_size = 54 + px_bytes;
    let mut out = Vec::with_capacity(file_size);
    out.extend_from_slice(b"BM");
    out.extend_from_slice(&(file_size as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&54u32.to_le_bytes());
    out.extend_from_slice(&40u32.to_le_bytes());
    out.extend_from_slice(&(w as i32).to_le_bytes());
    out.extend_from_slice(&(h as i32).to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&24u16.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&(px_bytes as u32).to_le_bytes());
    out.extend_from_slice(&[0u8; 16]);
    let mut row = vec![0u8; row_stride];
    for y in 0..h {
        row.fill(0);
        for x in 0..w {
            let [r, g, b] = pixel_rgb(x, y);
            let i = x as usize * 3;
            row[i] = b;
            row[i + 1] = g;
            row[i + 2] = r;
        }
        out.extend_from_slice(&row);
    }
    out
}

/// Non-monotonic diagonal wave grayscale BMP for dHash & near-duplicate clustering tests.
pub(crate) fn build_wave_bmp(w: u32, h: u32, bias: i16, invert: bool) -> Vec<u8> {
    build_bmp24(w, h, |x, y| {
        let fx = x as f64 / w as f64;
        let fy = y as f64 / h as f64;
        let wave = ((fx * 9.0 + fy * 3.0).sin() * 90.0 + (fy * 7.0).cos() * 40.0 + 128.0) as i16;
        let v = (if invert { 255 - wave } else { wave } + bias).clamp(0, 255) as u8;
        [v, v, v]
    })
}
