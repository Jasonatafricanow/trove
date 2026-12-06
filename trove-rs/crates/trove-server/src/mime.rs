//! MIME lookup (SSoT via `trove_types::ext_to_mime`) and magic-header sniffing.

use std::path::Path;

const NON_MP4_FTYP_BRANDS: &[&[u8; 4]] = &[
    b"heic", b"heix", b"hevc", b"hevx", b"heim", b"heis", b"hevm", b"hevs", b"mif1", b"msf1",
    b"mif2", b"avif", b"avis", b"M4A ", b"M4B ", b"f4a ", b"f4b ",
];

pub fn guess_mime_from_path(path: &Path) -> &'static str {
    let ext = path.extension().and_then(|s| s.to_str()).unwrap_or("");
    trove_types::ext_to_mime(ext)
}

pub fn sniff_mime(head: &[u8], fallback: &'static str) -> &'static str {
    if head.len() >= 12 && &head[0..4] == b"RIFF" && &head[8..12] == b"WEBP" {
        return "image/webp";
    }
    if head.len() >= 8 && &head[0..8] == b"\x89PNG\r\n\x1a\n" {
        return "image/png";
    }
    if head.len() >= 3 && head[0] == 0xFF && head[1] == 0xD8 && head[2] == 0xFF {
        return "image/jpeg";
    }
    if head.len() >= 4 && &head[0..4] == b"GIF8" {
        return "image/gif";
    }
    if head.len() >= 2 && &head[0..2] == b"BM" {
        return "image/bmp";
    }
    if head.len() >= 12 && &head[4..8] == b"ftyp" {
        let brand: [u8; 4] = [head[8], head[9], head[10], head[11]];
        if !NON_MP4_FTYP_BRANDS.contains(&&brand) {
            return "video/mp4";
        }
    }
    if head.len() >= 4 && &head[0..4] == b"%PDF" {
        return "application/pdf";
    }
    fallback
}
