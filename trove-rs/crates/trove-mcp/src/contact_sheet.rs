//! Pure-Rust + macOS Apple `ImageIO`/`CoreGraphics` 4×4 contact-sheet generator for
//! `item_contact_sheet` (1..=16 MCP-visible items with `#1..#N` crisp overlay badges).
//!
//! Zero third-party image crates:
//! - On macOS, decodes any ImageIO-supported format (JPEG/PNG/HEIC/WebP/BMP/TIFF/RAW/GIF/AVIF)
//!   with EXIF orientation into an RGBA8 `CGBitmapContext` and encodes compact JPEG/PNG via
//!   `CGImageDestination`.
//! - Renders crisp `#1..#16` corner badges directly onto the RGBA8 canvas via a built-in 5×7
//!   bitmap glyph table (zero font/CoreText runtime dependencies, works in any headless sandbox).
//! - Defense-in-depth `NO_MCP` privacy guard: refuses any hidden item before touching disk.

use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine as _;
use std::path::Path;
use trove_core::ItemRecord;

pub const MAX_CONTACT_SHEET_ITEMS: usize = 16;
pub const DEFAULT_CELL_SIZE: u32 = 256;
pub const MIN_CELL_SIZE: u32 = 64;
pub const MAX_CELL_SIZE: u32 = 384;
const CELL_GAP: u32 = 8;

#[derive(Debug, Clone)]
pub struct ContactSheetTile {
    pub index: usize,
    pub label: String,
    pub id: String,
    pub has_image: bool,
}

#[derive(Debug, Clone)]
pub struct EncodedContactSheet {
    pub mime_type: &'static str,
    pub base64_data: String,
    pub width: u32,
    pub height: u32,
    pub columns: u32,
    pub rows: u32,
    pub cell_size: u32,
    pub byte_len: usize,
    pub tiles: Vec<ContactSheetTile>,
}

/// 5×7 monochrome pixel font for `#` and digits `0`..`9` (each u8 holds 5 MSB-aligned bits in bits 4..0).
fn glyph_5x7(ch: char) -> [u8; 7] {
    match ch {
        '#' => [
            0b01010,
            0b01010,
            0b11111,
            0b01010,
            0b11111,
            0b01010,
            0b01010,
        ],
        '0' => [
            0b01110,
            0b10001,
            0b10011,
            0b10101,
            0b11001,
            0b10001,
            0b01110,
        ],
        '1' => [
            0b00100,
            0b01100,
            0b00100,
            0b00100,
            0b00100,
            0b00100,
            0b01110,
        ],
        '2' => [
            0b01110,
            0b10001,
            0b00001,
            0b00110,
            0b01000,
            0b10000,
            0b11111,
        ],
        '3' => [
            0b11110,
            0b00001,
            0b00001,
            0b01110,
            0b00001,
            0b00001,
            0b11110,
        ],
        '4' => [
            0b00010,
            0b00110,
            0b01010,
            0b10010,
            0b11111,
            0b00010,
            0b00010,
        ],
        '5' => [
            0b11111,
            0b10000,
            0b11110,
            0b00001,
            0b00001,
            0b10001,
            0b01110,
        ],
        '6' => [
            0b01110,
            0b10000,
            0b11110,
            0b10001,
            0b10001,
            0b10001,
            0b01110,
        ],
        '7' => [
            0b11111,
            0b00001,
            0b00010,
            0b00100,
            0b01000,
            0b01000,
            0b01000,
        ],
        '8' => [
            0b01110,
            0b10001,
            0b10001,
            0b01110,
            0b10001,
            0b10001,
            0b01110,
        ],
        '9' => [
            0b01110,
            0b10001,
            0b10001,
            0b01111,
            0b00001,
            0b00010,
            0b01100,
        ],
        _ => [0; 7],
    }
}

#[inline]
fn blend_pixel(buf: &mut [u8], canvas_w: u32, canvas_h: u32, x: u32, y: u32, rgba: [u8; 4]) {
    if x >= canvas_w || y >= canvas_h {
        return;
    }
    let idx = ((y as usize) * (canvas_w as usize) + (x as usize)) * 4;
    if idx + 3 >= buf.len() {
        return;
    }
    let a = rgba[3] as u32;
    if a == 255 {
        buf[idx] = rgba[0];
        buf[idx + 1] = rgba[1];
        buf[idx + 2] = rgba[2];
        buf[idx + 3] = 255;
    } else if a > 0 {
        let inv = 255 - a;
        buf[idx] = ((rgba[0] as u32 * a + buf[idx] as u32 * inv + 127) / 255) as u8;
        buf[idx + 1] = ((rgba[1] as u32 * a + buf[idx + 1] as u32 * inv + 127) / 255) as u8;
        buf[idx + 2] = ((rgba[2] as u32 * a + buf[idx + 2] as u32 * inv + 127) / 255) as u8;
        buf[idx + 3] = 255;
    }
}

fn fill_rect_rgba(
    buf: &mut [u8],
    canvas_w: u32,
    canvas_h: u32,
    x0: u32,
    y0: u32,
    w: u32,
    h: u32,
    rgba: [u8; 4],
) {
    let x1 = x0.saturating_add(w).min(canvas_w);
    let y1 = y0.saturating_add(h).min(canvas_h);
    for y in y0..y1 {
        for x in x0..x1 {
            blend_pixel(buf, canvas_w, canvas_h, x, y, rgba);
        }
    }
}

fn draw_badge(
    buf: &mut [u8],
    canvas_w: u32,
    canvas_h: u32,
    cell_x: u32,
    cell_y: u32,
    cell_size: u32,
    label: &str,
) {
    let scale: u32 = if cell_size >= 192 { 2 } else { 1 };
    let pad_x: u32 = 4 * scale;
    let pad_y: u32 = 3 * scale;
    let char_w: u32 = 5 * scale;
    let char_h: u32 = 7 * scale;
    let char_gap: u32 = scale;
    let chars: Vec<char> = label.chars().collect();
    let text_w = if chars.is_empty() {
        0
    } else {
        chars.len() as u32 * char_w + (chars.len() as u32 - 1) * char_gap
    };
    let box_w = text_w + pad_x * 2;
    let box_h = char_h + pad_y * 2;
    let bx = cell_x + 4;
    let by = cell_y + 4;

    // Dark translucent pill background + crisp 1px white/gray border
    fill_rect_rgba(buf, canvas_w, canvas_h, bx, by, box_w, box_h, [12, 12, 16, 220]);
    fill_rect_rgba(buf, canvas_w, canvas_h, bx, by, box_w, 1, [240, 240, 245, 200]);
    fill_rect_rgba(
        buf,
        canvas_w,
        canvas_h,
        bx,
        by + box_h.saturating_sub(1),
        box_w,
        1,
        [240, 240, 245, 200],
    );
    fill_rect_rgba(buf, canvas_w, canvas_h, bx, by, 1, box_h, [240, 240, 245, 200]);
    fill_rect_rgba(
        buf,
        canvas_w,
        canvas_h,
        bx + box_w.saturating_sub(1),
        by,
        1,
        box_h,
        [240, 240, 245, 200],
    );

    // Draw label glyphs in pure white
    let mut cx = bx + pad_x;
    let cy = by + pad_y;
    for ch in chars {
        let rows = glyph_5x7(ch);
        for (ry, bits) in rows.iter().enumerate() {
            for rx in 0..5u32 {
                if (bits & (1 << (4 - rx))) != 0 {
                    fill_rect_rgba(
                        buf,
                        canvas_w,
                        canvas_h,
                        cx + rx * scale,
                        cy + ry as u32 * scale,
                        scale,
                        scale,
                        [255, 255, 255, 255],
                    );
                }
            }
        }
        cx += char_w + char_gap;
    }
}

fn draw_placeholder_cross(
    buf: &mut [u8],
    canvas_w: u32,
    canvas_h: u32,
    cell_x: u32,
    cell_y: u32,
    cell_size: u32,
) {
    let margin = (cell_size / 5).max(8);
    let span = cell_size.saturating_sub(margin * 2);
    for i in 0..span {
        blend_pixel(
            buf,
            canvas_w,
            canvas_h,
            cell_x + margin + i,
            cell_y + margin + i,
            [90, 90, 102, 255],
        );
        blend_pixel(
            buf,
            canvas_w,
            canvas_h,
            cell_x + margin + span - 1 - i,
            cell_y + margin + i,
            [90, 90, 102, 255],
        );
    }
}

/// Blit an RGBA8 tile centered with aspect-fit inside `(cell_x, cell_y, cell_size, cell_size)`.
fn blit_rgba_fit(
    canvas: &mut [u8],
    canvas_w: u32,
    canvas_h: u32,
    cell_x: u32,
    cell_y: u32,
    cell_size: u32,
    src_rgba: &[u8],
    src_w: u32,
    src_h: u32,
) {
    if src_w == 0 || src_h == 0 || cell_size == 0 {
        return;
    }
    let scale = (cell_size as f64 / src_w as f64)
        .min(cell_size as f64 / src_h as f64)
        .min(1.0);
    let dst_w = ((src_w as f64 * scale).round() as u32).clamp(1, cell_size);
    let dst_h = ((src_h as f64 * scale).round() as u32).clamp(1, cell_size);
    let ox = cell_x + (cell_size - dst_w) / 2;
    let oy = cell_y + (cell_size - dst_h) / 2;

    for dy in 0..dst_h {
        let sy = ((dy as u64 * src_h as u64) / dst_h as u64).min(src_h as u64 - 1) as usize;
        for dx in 0..dst_w {
            let sx = ((dx as u64 * src_w as u64) / dst_w as u64).min(src_w as u64 - 1) as usize;
            let sidx = (sy * src_w as usize + sx) * 4;
            if sidx + 3 < src_rgba.len() {
                blend_pixel(
                    canvas,
                    canvas_w,
                    canvas_h,
                    ox + dx,
                    oy + dy,
                    [
                        src_rgba[sidx],
                        src_rgba[sidx + 1],
                        src_rgba[sidx + 2],
                        src_rgba[sidx + 3],
                    ],
                );
            }
        }
    }
}

/// Minimal 24-bit / 32-bit uncompressed BMP decoder fallback (ensures contact sheets work on
/// non-macOS CI too when ImageIO is unavailable).
fn decode_bmp_rgba(path: &Path) -> Option<(Vec<u8>, u32, u32)> {
    let raw = std::fs::read(path).ok()?;
    if raw.len() < 54 || &raw[0..2] != b"BM" {
        return None;
    }
    let offset = u32::from_le_bytes([raw[10], raw[11], raw[12], raw[13]]) as usize;
    let w = i32::from_le_bytes([raw[18], raw[19], raw[20], raw[21]]);
    let h_signed = i32::from_le_bytes([raw[22], raw[23], raw[24], raw[25]]);
    let bpp = u16::from_le_bytes([raw[28], raw[29]]);
    let comp = u32::from_le_bytes([raw[30], raw[31], raw[32], raw[33]]);
    if comp != 0 || w <= 0 || h_signed == 0 || !matches!(bpp, 24 | 32) {
        return None;
    }
    let top_down = h_signed < 0;
    let h = h_signed.unsigned_abs();
    let wu = w as u32;
    if wu > 8192 || h > 8192 {
        return None;
    }
    let bytes_pp = (bpp / 8) as usize;
    let stride = ((wu as usize * bytes_pp) + 3) & !3;
    if offset.checked_add(stride.checked_mul(h as usize)?)? > raw.len() {
        return None;
    }
    let mut out = vec![255u8; wu as usize * h as usize * 4];
    for y in 0..h as usize {
        let src_row = if top_down { y } else { h as usize - 1 - y };
        let row_off = offset + src_row * stride;
        for x in 0..wu as usize {
            let p = row_off + x * bytes_pp;
            let d = (y * wu as usize + x) * 4;
            out[d] = raw[p + 2];
            out[d + 1] = raw[p + 1];
            out[d + 2] = raw[p];
            out[d + 3] = if bytes_pp == 4 { raw[p + 3] } else { 255 };
        }
    }
    Some((out, wu, h))
}

/// Build a 4×4 (or adaptive `cols × rows`) contact sheet for `1..=16` MCP-visible items with
/// `#1..#N` corner badges.
pub fn render_contact_sheet(
    records: &[&ItemRecord],
    requested_cols: Option<u32>,
    requested_cell_size: u32,
    prefer_png: bool,
) -> Result<EncodedContactSheet, String> {
    if records.is_empty() || records.len() > MAX_CONTACT_SHEET_ITEMS {
        return Err(format!(
            "item_contact_sheet 需要 1..={MAX_CONTACT_SHEET_ITEMS} 个条目 ID（收到 {}）",
            records.len()
        ));
    }

    // Defense-in-depth NO_MCP check before touching any disk file.
    for rec in records {
        if rec.no_mcp() {
            return Err(format!("条目不存在：{}", rec.id));
        }
    }

    let n = records.len() as u32;
    let default_cols = if n == 1 {
        1
    } else if n <= 4 {
        2
    } else if n <= 9 {
        3
    } else {
        4
    };
    let cols = requested_cols.unwrap_or(default_cols).clamp(1, 4).min(n);
    let rows = n.div_ceil(cols);
    let cell_size = requested_cell_size.clamp(MIN_CELL_SIZE, MAX_CELL_SIZE);

    let canvas_w = CELL_GAP + cols * (cell_size + CELL_GAP);
    let canvas_h = CELL_GAP + rows * (cell_size + CELL_GAP);
    let buf_len = (canvas_w as usize)
        .checked_mul(canvas_h as usize)
        .and_then(|p| p.checked_mul(4))
        .ok_or_else(|| "拼板画布尺寸溢出".to_string())?;

    // Neutral dark canvas (#18181B)
    let mut canvas = vec![0u8; buf_len];
    for px in canvas.chunks_exact_mut(4) {
        px[0] = 24;
        px[1] = 24;
        px[2] = 27;
        px[3] = 255;
    }

    let mut tiles: Vec<ContactSheetTile> = Vec::with_capacity(records.len());

    for (idx, rec) in records.iter().enumerate() {
        let c = (idx as u32) % cols;
        let r = (idx as u32) / cols;
        let cell_x = CELL_GAP + c * (cell_size + CELL_GAP);
        let cell_y = CELL_GAP + r * (cell_size + CELL_GAP);

        // Tile background (#27272A)
        fill_rect_rgba(
            &mut canvas,
            canvas_w,
            canvas_h,
            cell_x,
            cell_y,
            cell_size,
            cell_size,
            [39, 39, 42, 255],
        );

        let candidates: [Option<&Path>; 2] = [
            rec.thumb.as_deref().filter(|p| p.is_file()),
            rec.original.as_deref().filter(|p| p.is_file()),
        ];

        let mut decoded_ok = false;
        for cand in candidates.into_iter().flatten() {
            if trove_core::platform::is_cloud_evicted_path(cand) {
                continue;
            }
            #[cfg(target_os = "macos")]
            {
                if let Ok((rgba, w, h)) = macos_sheet::decode_thumb_rgba(cand, cell_size) {
                    blit_rgba_fit(
                        &mut canvas,
                        canvas_w,
                        canvas_h,
                        cell_x,
                        cell_y,
                        cell_size,
                        &rgba,
                        w,
                        h,
                    );
                    decoded_ok = true;
                    break;
                }
            }
            if let Some((rgba, w, h)) = decode_bmp_rgba(cand) {
                blit_rgba_fit(
                    &mut canvas,
                    canvas_w,
                    canvas_h,
                    cell_x,
                    cell_y,
                    cell_size,
                    &rgba,
                    w,
                    h,
                );
                decoded_ok = true;
                break;
            }
        }

        if !decoded_ok {
            draw_placeholder_cross(&mut canvas, canvas_w, canvas_h, cell_x, cell_y, cell_size);
        }

        let label = format!("#{}", idx + 1);
        draw_badge(
            &mut canvas,
            canvas_w,
            canvas_h,
            cell_x,
            cell_y,
            cell_size,
            &label,
        );

        tiles.push(ContactSheetTile {
            index: idx + 1,
            label,
            id: rec.id.clone(),
            has_image: decoded_ok,
        });
    }

    let (encoded_bytes, mime_type) = encode_rgba_canvas(&canvas, canvas_w, canvas_h, prefer_png)?;
    let byte_len = encoded_bytes.len();
    let base64_data = B64.encode(&encoded_bytes);

    Ok(EncodedContactSheet {
        mime_type,
        base64_data,
        width: canvas_w,
        height: canvas_h,
        columns: cols,
        rows,
        cell_size,
        byte_len,
        tiles,
    })
}

fn encode_rgba_canvas(
    rgba: &[u8],
    width: u32,
    height: u32,
    prefer_png: bool,
) -> Result<(Vec<u8>, &'static str), String> {
    #[cfg(target_os = "macos")]
    {
        if let Ok(res) = macos_sheet::encode_rgba(rgba, width, height, prefer_png) {
            return Ok(res);
        }
    }
    // Pure-Rust fallback (24-bit BMP) for non-macOS builds without ImageIO.
    let _ = prefer_png;
    let row_stride = ((width as usize * 3) + 3) & !3;
    let px_bytes = row_stride * height as usize;
    let file_size = 54 + px_bytes;
    let mut out = Vec::with_capacity(file_size);
    out.extend_from_slice(b"BM");
    out.extend_from_slice(&(file_size as u32).to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&54u32.to_le_bytes());
    out.extend_from_slice(&40u32.to_le_bytes());
    out.extend_from_slice(&(width as i32).to_le_bytes());
    out.extend_from_slice(&(height as i32).to_le_bytes());
    out.extend_from_slice(&1u16.to_le_bytes());
    out.extend_from_slice(&24u16.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(&(px_bytes as u32).to_le_bytes());
    out.extend_from_slice(&[0u8; 16]);
    let mut row = vec![0u8; row_stride];
    for y in (0..height as usize).rev() {
        for x in 0..width as usize {
            let s = (y * width as usize + x) * 4;
            row[x * 3] = rgba[s + 2];
            row[x * 3 + 1] = rgba[s + 1];
            row[x * 3 + 2] = rgba[s];
        }
        out.extend_from_slice(&row);
    }
    Ok((out, "image/bmp"))
}

#[cfg(target_os = "macos")]
mod macos_sheet {
    use std::ffi::c_void;
    use std::os::unix::ffi::OsStrExt;
    use std::path::Path;

    type CFTypeRef = *const c_void;
    type CFAllocatorRef = *const c_void;
    type CFURLRef = *const c_void;
    type CFStringRef = *const c_void;
    type CFDictionaryRef = *const c_void;
    type CFNumberRef = *const c_void;
    type CFMutableDataRef = *mut c_void;
    type CFDataRef = *const c_void;
    type CFIndex = isize;
    type CGImageSourceRef = *const c_void;
    type CGImageDestinationRef = *mut c_void;
    type CGImageRef = *const c_void;
    type CGColorSpaceRef = *const c_void;
    type CGContextRef = *mut c_void;

    #[repr(C)]
    struct CGPoint {
        x: f64,
        y: f64,
    }
    #[repr(C)]
    struct CGSize {
        width: f64,
        height: f64,
    }
    #[repr(C)]
    struct CGRect {
        origin: CGPoint,
        size: CGSize,
    }

    const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
    const K_CF_NUMBER_INT_TYPE: CFIndex = 9;
    const K_CF_NUMBER_FLOAT64_TYPE: CFIndex = 13;
    const K_CG_IMAGE_ALPHA_PREMULTIPLIED_LAST: u32 = 1;
    const K_CG_IMAGE_ALPHA_NONE_SKIP_LAST: u32 = 5;
    const K_CG_BITMAP_BYTE_ORDER_32_BIG: u32 = 4 << 12;
    const K_CG_INTERPOLATION_HIGH: i32 = 3;

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFBooleanTrue: CFTypeRef;
        static kCFBooleanFalse: CFTypeRef;
        static kCFTypeDictionaryKeyCallBacks: c_void;
        static kCFTypeDictionaryValueCallBacks: c_void;

        fn CFURLCreateFromFileSystemRepresentation(
            allocator: CFAllocatorRef,
            buffer: *const u8,
            buf_len: CFIndex,
            is_directory: u8,
        ) -> CFURLRef;
        fn CFStringCreateWithCString(
            alloc: CFAllocatorRef,
            c_str: *const i8,
            encoding: u32,
        ) -> CFStringRef;
        fn CFNumberCreate(
            allocator: CFAllocatorRef,
            the_type: CFIndex,
            value_ptr: *const c_void,
        ) -> CFNumberRef;
        fn CFDictionaryCreate(
            allocator: CFAllocatorRef,
            keys: *const *const c_void,
            values: *const *const c_void,
            num_values: CFIndex,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> CFDictionaryRef;
        fn CFDataCreateMutable(allocator: CFAllocatorRef, capacity: CFIndex) -> CFMutableDataRef;
        fn CFDataGetLength(the_data: CFDataRef) -> CFIndex;
        fn CFDataGetBytePtr(the_data: CFDataRef) -> *const u8;
        fn CFRelease(cf: CFTypeRef);
    }

    #[link(name = "ImageIO", kind = "framework")]
    extern "C" {
        static kCGImageSourceThumbnailMaxPixelSize: CFStringRef;
        static kCGImageSourceCreateThumbnailFromImageAlways: CFStringRef;
        static kCGImageSourceCreateThumbnailWithTransform: CFStringRef;
        static kCGImageSourceShouldCache: CFStringRef;
        static kCGImageDestinationLossyCompressionQuality: CFStringRef;

        fn CGImageSourceCreateWithURL(
            url: CFURLRef,
            options: CFDictionaryRef,
        ) -> CGImageSourceRef;
        fn CGImageSourceCreateThumbnailAtIndex(
            isrc: CGImageSourceRef,
            index: usize,
            options: CFDictionaryRef,
        ) -> CGImageRef;
        fn CGImageDestinationCreateWithData(
            data: CFMutableDataRef,
            uti: CFStringRef,
            count: usize,
            options: CFDictionaryRef,
        ) -> CGImageDestinationRef;
        fn CGImageDestinationAddImage(
            idst: CGImageDestinationRef,
            image: CGImageRef,
            properties: CFDictionaryRef,
        );
        fn CGImageDestinationFinalize(idst: CGImageDestinationRef) -> u8;
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        fn CGColorSpaceCreateDeviceRGB() -> CGColorSpaceRef;
        fn CGColorSpaceRelease(space: CGColorSpaceRef);
        fn CGImageGetWidth(image: CGImageRef) -> usize;
        fn CGImageGetHeight(image: CGImageRef) -> usize;
        fn CGImageRelease(image: CGImageRef);
        fn CGBitmapContextCreate(
            data: *mut c_void,
            width: usize,
            height: usize,
            bits_per_component: usize,
            bytes_per_row: usize,
            space: CGColorSpaceRef,
            bitmap_info: u32,
        ) -> CGContextRef;
        fn CGBitmapContextCreateImage(c: CGContextRef) -> CGImageRef;
        fn CGContextSetInterpolationQuality(c: CGContextRef, quality: i32);
        fn CGContextDrawImage(c: CGContextRef, rect: CGRect, image: CGImageRef);
        fn CGContextRelease(c: CGContextRef);
    }

    struct CfOwned(CFTypeRef);
    impl CfOwned {
        fn new(ptr: CFTypeRef) -> Option<Self> {
            if ptr.is_null() { None } else { Some(Self(ptr)) }
        }
        fn as_ptr(&self) -> CFTypeRef {
            self.0
        }
    }
    impl Drop for CfOwned {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CFRelease(self.0) };
            }
        }
    }

    struct CgImageOwned(CGImageRef);
    impl Drop for CgImageOwned {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CGImageRelease(self.0) };
            }
        }
    }

    struct CgColorSpaceOwned(CGColorSpaceRef);
    impl Drop for CgColorSpaceOwned {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CGColorSpaceRelease(self.0) };
            }
        }
    }

    struct CgContextOwned(CGContextRef);
    impl Drop for CgContextOwned {
        fn drop(&mut self) {
            if !self.0.is_null() {
                unsafe { CGContextRelease(self.0) };
            }
        }
    }

    pub fn decode_thumb_rgba(path: &Path, max_px: u32) -> Result<(Vec<u8>, u32, u32), String> {
        let raw_bytes = path.as_os_str().as_bytes();
        let url = CfOwned::new(unsafe {
            CFURLCreateFromFileSystemRepresentation(
                std::ptr::null(),
                raw_bytes.as_ptr(),
                raw_bytes.len() as CFIndex,
                0,
            )
        })
        .ok_or_else(|| "invalid file URL".to_string())?;

        let src = CfOwned::new(unsafe { CGImageSourceCreateWithURL(url.as_ptr(), std::ptr::null()) })
            .ok_or_else(|| "CGImageSourceCreateWithURL failed".to_string())?;

        let max_i32 = max_px as i32;
        let max_num = CfOwned::new(unsafe {
            CFNumberCreate(
                std::ptr::null(),
                K_CF_NUMBER_INT_TYPE,
                &max_i32 as *const i32 as *const c_void,
            )
        })
        .ok_or_else(|| "CFNumberCreate failed".to_string())?;

        let keys = unsafe {
            [
                kCGImageSourceThumbnailMaxPixelSize,
                kCGImageSourceCreateThumbnailFromImageAlways,
                kCGImageSourceCreateThumbnailWithTransform,
                kCGImageSourceShouldCache,
            ]
        };
        let vals = unsafe {
            [
                max_num.as_ptr(),
                kCFBooleanTrue,
                kCFBooleanTrue,
                kCFBooleanFalse,
            ]
        };
        let opts = CfOwned::new(unsafe {
            CFDictionaryCreate(
                std::ptr::null(),
                keys.as_ptr(),
                vals.as_ptr(),
                keys.len() as CFIndex,
                &kCFTypeDictionaryKeyCallBacks as *const c_void,
                &kCFTypeDictionaryValueCallBacks as *const c_void,
            )
        })
        .ok_or_else(|| "CFDictionaryCreate failed".to_string())?;

        let img_ptr = unsafe { CGImageSourceCreateThumbnailAtIndex(src.as_ptr(), 0, opts.as_ptr()) };
        if img_ptr.is_null() {
            return Err("CGImageSourceCreateThumbnailAtIndex returned null".to_string());
        }
        let img = CgImageOwned(img_ptr);
        let w = unsafe { CGImageGetWidth(img.0) };
        let h = unsafe { CGImageGetHeight(img.0) };
        if w == 0 || h == 0 || w > 4096 || h > 4096 {
            return Err("invalid decoded thumbnail dimensions".to_string());
        }

        let cs_ptr = unsafe { CGColorSpaceCreateDeviceRGB() };
        if cs_ptr.is_null() {
            return Err("CGColorSpaceCreateDeviceRGB failed".to_string());
        }
        let cs = CgColorSpaceOwned(cs_ptr);

        let mut rgba = vec![0u8; w * h * 4];
        let ctx_ptr = unsafe {
            CGBitmapContextCreate(
                rgba.as_mut_ptr() as *mut c_void,
                w,
                h,
                8,
                w * 4,
                cs.0,
                K_CG_IMAGE_ALPHA_PREMULTIPLIED_LAST | K_CG_BITMAP_BYTE_ORDER_32_BIG,
            )
        };
        if ctx_ptr.is_null() {
            return Err("CGBitmapContextCreate failed".to_string());
        }
        let ctx = CgContextOwned(ctx_ptr);
        let rect = CGRect {
            origin: CGPoint { x: 0.0, y: 0.0 },
            size: CGSize {
                width: w as f64,
                height: h as f64,
            },
        };
        unsafe {
            CGContextSetInterpolationQuality(ctx.0, K_CG_INTERPOLATION_HIGH);
            CGContextDrawImage(ctx.0, rect, img.0);
        }
        // Un-premultiply RGB so alpha compositing onto dark cell background is accurate.
        for px in rgba.chunks_exact_mut(4) {
            let a = px[3] as u32;
            if a > 0 && a < 255 {
                px[0] = ((px[0] as u32 * 255 + a / 2) / a).min(255) as u8;
                px[1] = ((px[1] as u32 * 255 + a / 2) / a).min(255) as u8;
                px[2] = ((px[2] as u32 * 255 + a / 2) / a).min(255) as u8;
            }
        }
        Ok((rgba, w as u32, h as u32))
    }

    fn encode_cgimage(img: CGImageRef, uti_nul: &str, quality: Option<f64>) -> Result<Vec<u8>, String> {
        let cf_data = CfOwned::new(unsafe { CFDataCreateMutable(std::ptr::null(), 0) as CFTypeRef })
            .ok_or_else(|| "alloc CFMutableData failed".to_string())?;
        let cf_uti = CfOwned::new(unsafe {
            CFStringCreateWithCString(
                std::ptr::null(),
                uti_nul.as_ptr() as *const i8,
                K_CF_STRING_ENCODING_UTF8,
            )
        })
        .ok_or_else(|| "alloc UTI CFString failed".to_string())?;
        let dest = CfOwned::new(unsafe {
            CGImageDestinationCreateWithData(
                cf_data.as_ptr() as CFMutableDataRef,
                cf_uti.as_ptr(),
                1,
                std::ptr::null(),
            ) as CFTypeRef
        })
        .ok_or_else(|| "CGImageDestinationCreateWithData failed".to_string())?;

        let q_num = quality.and_then(|q| {
            CfOwned::new(unsafe {
                CFNumberCreate(
                    std::ptr::null(),
                    K_CF_NUMBER_FLOAT64_TYPE,
                    &q as *const f64 as *const c_void,
                )
            })
        });
        let props = q_num.as_ref().and_then(|num| {
            let keys = [unsafe { kCGImageDestinationLossyCompressionQuality }];
            let vals = [num.as_ptr()];
            CfOwned::new(unsafe {
                CFDictionaryCreate(
                    std::ptr::null(),
                    keys.as_ptr(),
                    vals.as_ptr(),
                    1,
                    &kCFTypeDictionaryKeyCallBacks as *const c_void,
                    &kCFTypeDictionaryValueCallBacks as *const c_void,
                )
            })
        });

        unsafe {
            CGImageDestinationAddImage(
                dest.as_ptr() as CGImageDestinationRef,
                img,
                props.as_ref().map(|p| p.as_ptr()).unwrap_or(std::ptr::null()),
            );
            if CGImageDestinationFinalize(dest.as_ptr() as CGImageDestinationRef) == 0 {
                return Err("CGImageDestinationFinalize failed".to_string());
            }
            let len = CFDataGetLength(cf_data.as_ptr() as CFDataRef);
            if len <= 0 {
                return Err("empty encoded contact sheet".to_string());
            }
            let ptr = CFDataGetBytePtr(cf_data.as_ptr() as CFDataRef);
            if ptr.is_null() {
                return Err("null CFData byte pointer".to_string());
            }
            Ok(std::slice::from_raw_parts(ptr, len as usize).to_vec())
        }
    }

    pub fn encode_rgba(
        rgba: &[u8],
        width: u32,
        height: u32,
        prefer_png: bool,
    ) -> Result<(Vec<u8>, &'static str), String> {
        let mut owned = rgba.to_vec();
        let cs_ptr = unsafe { CGColorSpaceCreateDeviceRGB() };
        if cs_ptr.is_null() {
            return Err("CGColorSpaceCreateDeviceRGB failed".to_string());
        }
        let cs = CgColorSpaceOwned(cs_ptr);
        let ctx_ptr = unsafe {
            CGBitmapContextCreate(
                owned.as_mut_ptr() as *mut c_void,
                width as usize,
                height as usize,
                8,
                width as usize * 4,
                cs.0,
                K_CG_IMAGE_ALPHA_NONE_SKIP_LAST | K_CG_BITMAP_BYTE_ORDER_32_BIG,
            )
        };
        if ctx_ptr.is_null() {
            return Err("CGBitmapContextCreate failed".to_string());
        }
        let ctx = CgContextOwned(ctx_ptr);
        let img_ptr = unsafe { CGBitmapContextCreateImage(ctx.0) };
        if img_ptr.is_null() {
            return Err("CGBitmapContextCreateImage failed".to_string());
        }
        let img = CgImageOwned(img_ptr);

        if prefer_png {
            if let Ok(png) = encode_cgimage(img.0, "public.png\0", None) {
                return Ok((png, "image/png"));
            }
        }
        if let Ok(jpg) = encode_cgimage(img.0, "public.jpeg\0", Some(0.84)) {
            return Ok((jpg, "image/jpeg"));
        }
        let png = encode_cgimage(img.0, "public.png\0", None)?;
        Ok((png, "image/png"))
    }
}
