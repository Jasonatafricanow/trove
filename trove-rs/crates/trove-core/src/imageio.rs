//! Shared macOS Apple ImageIO FFI (header dimension probe, downsampled sRGB RGBA thumbnail,
//! 9×8 grayscale dHash decode) and pure-Rust uncompressed BMP fallback decoder.

use std::fs::File;
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

/// Apply EXIF orientation swap (orientations 5..=8 swap width and height).
#[inline]
pub(crate) fn apply_exif_orientation(w: u32, h: u32, orientation: Option<u16>) -> (u32, u32) {
    match orientation {
        Some(5..=8) => (h, w),
        _ => (w, h),
    }
}

/// Pure-Rust uncompressed 24/32-bit BI_RGB BMP decoder returning top-down RGBA8888.
/// When `downsample_target` is `Some(max_side)`, subsamples rows/columns for fast palette extraction;
/// otherwise decodes full resolution up to `(max_dim, max_pixels)`.
pub(crate) fn decode_bmp_rgba(
    path: &Path,
    max_dim: usize,
    max_pixels: usize,
    downsample_target: Option<usize>,
) -> Option<(Vec<u8>, usize, usize)> {
    let mut f = File::open(path).ok()?;
    let mut hdr = [0u8; 54];
    f.read_exact(&mut hdr).ok()?;
    if &hdr[0..2] != b"BM" {
        return None;
    }
    let data_off = u32::from_le_bytes([hdr[10], hdr[11], hdr[12], hdr[13]]) as u64;
    let dib_sz = u32::from_le_bytes([hdr[14], hdr[15], hdr[16], hdr[17]]);
    if dib_sz < 40 {
        return None;
    }
    let w_i = i32::from_le_bytes([hdr[18], hdr[19], hdr[20], hdr[21]]);
    let h_i = i32::from_le_bytes([hdr[22], hdr[23], hdr[24], hdr[25]]);
    let bpp = u16::from_le_bytes([hdr[28], hdr[29]]);
    let comp = u32::from_le_bytes([hdr[30], hdr[31], hdr[32], hdr[33]]);
    if w_i <= 0 || h_i == 0 || comp != 0 || (bpp != 24 && bpp != 32) {
        return None;
    }
    let w = w_i as usize;
    let h = h_i.unsigned_abs() as usize;
    let top_down = h_i < 0;
    if w > max_dim || h > max_dim {
        return None;
    }
    let bytes_per_px = (bpp / 8) as usize;
    let row_stride = ((w * bytes_per_px) + 3) & !3;

    if let Some(target) = downsample_target {
        let step_x = (w / target.max(1)).max(1);
        let step_y = (h / target.max(1)).max(1);
        let out_w = w.div_ceil(step_x);
        let out_h = h.div_ceil(step_y);
        let mut rgba = Vec::with_capacity(out_w * out_h * 4);
        let mut row = vec![0u8; row_stride];
        for sy in (0..h).step_by(step_y) {
            let file_y = if top_down { sy } else { h - 1 - sy };
            let file_off = data_off.checked_add((file_y as u64).checked_mul(row_stride as u64)?)?;
            f.seek(SeekFrom::Start(file_off)).ok()?;
            f.read_exact(&mut row).ok()?;
            for sx in (0..w).step_by(step_x) {
                let p = sx * bytes_per_px;
                let a = if bytes_per_px == 4 { row[p + 3] } else { 255 };
                rgba.extend_from_slice(&[row[p + 2], row[p + 1], row[p], a]);
            }
        }
        return Some((rgba, out_w, out_h));
    }

    if w.checked_mul(h)? > max_pixels {
        return None;
    }
    let mut rgba = vec![0u8; w * h * 4];
    let mut row = vec![0u8; row_stride];
    f.seek(SeekFrom::Start(data_off)).ok()?;
    for file_y in 0..h {
        f.read_exact(&mut row).ok()?;
        let dst_y = if top_down { file_y } else { h - 1 - file_y };
        let dst_row = &mut rgba[dst_y * w * 4..(dst_y + 1) * w * 4];
        for x in 0..w {
            let p = x * bytes_per_px;
            dst_row[x * 4] = row[p + 2];
            dst_row[x * 4 + 1] = row[p + 1];
            dst_row[x * 4 + 2] = row[p];
            dst_row[x * 4 + 3] = if bytes_per_px == 4 { row[p + 3] } else { 255 };
        }
    }
    Some((rgba, w, h))
}

#[cfg(target_os = "macos")]
pub(crate) mod macos {
    use std::ffi::c_void;
    use std::os::unix::ffi::OsStrExt;
    use std::path::Path;

    type CFTypeRef = *const c_void;
    type CFAllocatorRef = *const c_void;
    type CFURLRef = *const c_void;
    type CFStringRef = *const c_void;
    type CFDictionaryRef = *const c_void;
    type CFNumberRef = *const c_void;
    type CFIndex = isize;
    type CGImageSourceRef = *const c_void;
    type CGImageRef = *const c_void;
    type CGColorSpaceRef = *const c_void;
    type CGContextRef = *const c_void;

    const K_CF_NUMBER_INT_TYPE: CFIndex = 9;
    const K_CG_IMAGE_ALPHA_NONE: u32 = 0;
    const K_CG_IMAGE_ALPHA_PREMULTIPLIED_LAST: u32 = 1;
    const K_CG_BITMAP_BYTE_ORDER_32_BIG: u32 = 16384;
    const K_CG_INTERPOLATION_NONE: i32 = 1;
    const K_CG_INTERPOLATION_LOW: i32 = 2;

    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGPoint { x: f64, y: f64 }
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGSize { width: f64, height: f64 }
    #[repr(C)]
    #[derive(Clone, Copy)]
    struct CGRect { origin: CGPoint, size: CGSize }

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
        fn CFNumberCreate(allocator: CFAllocatorRef, the_type: CFIndex, value_ptr: *const c_void) -> CFNumberRef;
        fn CFNumberGetValue(number: CFNumberRef, the_type: CFIndex, value_ptr: *mut c_void) -> u8;
        fn CFDictionaryCreate(
            allocator: CFAllocatorRef,
            keys: *const *const c_void,
            values: *const *const c_void,
            num_values: CFIndex,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> CFDictionaryRef;
        fn CFDictionaryGetValue(the_dict: CFDictionaryRef, key: *const c_void) -> *const c_void;
        fn CFRelease(cf: CFTypeRef);
    }

    #[link(name = "ImageIO", kind = "framework")]
    extern "C" {
        static kCGImageSourceThumbnailMaxPixelSize: CFStringRef;
        static kCGImageSourceCreateThumbnailFromImageAlways: CFStringRef;
        static kCGImageSourceCreateThumbnailWithTransform: CFStringRef;
        static kCGImageSourceShouldCache: CFStringRef;
        static kCGImagePropertyPixelWidth: CFStringRef;
        static kCGImagePropertyPixelHeight: CFStringRef;
        static kCGImagePropertyOrientation: CFStringRef;

        fn CGImageSourceCreateWithURL(url: CFURLRef, options: CFDictionaryRef) -> CGImageSourceRef;
        fn CGImageSourceCreateThumbnailAtIndex(
            isrc: CGImageSourceRef,
            index: usize,
            options: CFDictionaryRef,
        ) -> CGImageRef;
        fn CGImageSourceCreateImageAtIndex(
            isrc: CGImageSourceRef,
            index: usize,
            options: CFDictionaryRef,
        ) -> CGImageRef;
        fn CGImageSourceCopyPropertiesAtIndex(
            isrc: CGImageSourceRef,
            index: usize,
            options: CFDictionaryRef,
        ) -> CFDictionaryRef;
    }

    #[link(name = "CoreGraphics", kind = "framework")]
    extern "C" {
        static kCGColorSpaceSRGB: CFStringRef;

        fn CGColorSpaceCreateWithName(name: CFStringRef) -> CGColorSpaceRef;
        fn CGColorSpaceCreateDeviceRGB() -> CGColorSpaceRef;
        fn CGColorSpaceCreateDeviceGray() -> CGColorSpaceRef;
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
        fn CGContextSetInterpolationQuality(c: CGContextRef, quality: i32);
        fn CGContextDrawImage(c: CGContextRef, rect: CGRect, image: CGImageRef);
        fn CGContextRelease(c: CGContextRef);
    }

    struct CfOwned(CFTypeRef);
    impl CfOwned {
        fn new(ptr: CFTypeRef) -> Option<Self> { (!ptr.is_null()).then(|| Self(ptr)) }
        fn as_ptr(&self) -> CFTypeRef { self.0 }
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

    fn open_source(path: &Path) -> Option<CfOwned> {
        let bytes = path.as_os_str().as_bytes();
        if bytes.is_empty() {
            return None;
        }
        let url = CfOwned::new(unsafe {
            CFURLCreateFromFileSystemRepresentation(
                std::ptr::null(),
                bytes.as_ptr(),
                bytes.len() as CFIndex,
                0,
            )
        })?;
        CfOwned::new(unsafe { CGImageSourceCreateWithURL(url.as_ptr(), std::ptr::null()) })
    }

    fn create_thumb_image(src: &CfOwned, max_dim: i32, fallback_full: bool) -> Option<CgImageOwned> {
        let max_num = CfOwned::new(unsafe {
            CFNumberCreate(std::ptr::null(), K_CF_NUMBER_INT_TYPE, &max_dim as *const i32 as *const c_void)
        })?;
        let keys = unsafe {
            [
                kCGImageSourceThumbnailMaxPixelSize,
                kCGImageSourceCreateThumbnailFromImageAlways,
                kCGImageSourceCreateThumbnailWithTransform,
                kCGImageSourceShouldCache,
            ]
        };
        let vals = unsafe { [max_num.as_ptr(), kCFBooleanTrue, kCFBooleanTrue, kCFBooleanFalse] };
        let opts = CfOwned::new(unsafe {
            CFDictionaryCreate(
                std::ptr::null(),
                keys.as_ptr(),
                vals.as_ptr(),
                keys.len() as CFIndex,
                std::ptr::addr_of!(kCFTypeDictionaryKeyCallBacks),
                std::ptr::addr_of!(kCFTypeDictionaryValueCallBacks),
            )
        })?;
        let mut raw_img = unsafe { CGImageSourceCreateThumbnailAtIndex(src.as_ptr(), 0, opts.as_ptr()) };
        if raw_img.is_null() && fallback_full {
            raw_img = unsafe { CGImageSourceCreateImageAtIndex(src.as_ptr(), 0, std::ptr::null()) };
        }
        (!raw_img.is_null()).then(|| CgImageOwned(raw_img))
    }

    fn dict_get_i32(dict: CFDictionaryRef, key: CFStringRef) -> Option<i32> {
        let val = unsafe { CFDictionaryGetValue(dict, key) };
        if val.is_null() {
            return None;
        }
        let mut out: i32 = 0;
        let ok = unsafe { CFNumberGetValue(val, K_CF_NUMBER_INT_TYPE, &mut out as *mut i32 as *mut c_void) };
        (ok != 0).then_some(out)
    }

    /// Fallback header-only dimension probe via Apple ImageIO (handles RAW/ICO/etc. with EXIF orientation).
    pub(crate) fn probe_dims(path: &Path) -> Option<(u32, u32)> {
        let src = open_source(path)?;
        let props = CfOwned::new(unsafe {
            CGImageSourceCopyPropertiesAtIndex(src.as_ptr(), 0, std::ptr::null())
        })?;
        let w = dict_get_i32(props.as_ptr(), unsafe { kCGImagePropertyPixelWidth })?.max(0) as u32;
        let h = dict_get_i32(props.as_ptr(), unsafe { kCGImagePropertyPixelHeight })?.max(0) as u32;
        if w == 0 || h == 0 {
            return None;
        }
        let orient = dict_get_i32(props.as_ptr(), unsafe { kCGImagePropertyOrientation })
            .and_then(|v| u16::try_from(v).ok());
        Some(super::apply_exif_orientation(w, h, orient))
    }

    /// Hardware-accelerated downsampled sRGB RGBA8888 decode (max side <= `max_dim` px) via Apple ImageIO.
    pub(crate) fn decode_rgba_thumb(path: &Path, max_dim: i32) -> Option<(Vec<u8>, usize, usize)> {
        let src = open_source(path)?;
        let img = create_thumb_image(&src, max_dim, false)?;
        let w = unsafe { CGImageGetWidth(img.0) };
        let h = unsafe { CGImageGetHeight(img.0) };
        if w == 0 || h == 0 || w > 512 || h > 512 {
            return None;
        }
        let raw_cs = unsafe {
            let srgb = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
            if srgb.is_null() { CGColorSpaceCreateDeviceRGB() } else { srgb }
        };
        if raw_cs.is_null() {
            return None;
        }
        let cs = CgColorSpaceOwned(raw_cs);
        let mut rgba = vec![0u8; w * h * 4];
        let bitmap_info = K_CG_IMAGE_ALPHA_PREMULTIPLIED_LAST | K_CG_BITMAP_BYTE_ORDER_32_BIG;
        let raw_ctx = unsafe {
            CGBitmapContextCreate(rgba.as_mut_ptr() as *mut c_void, w, h, 8, w * 4, cs.0, bitmap_info)
        };
        if raw_ctx.is_null() {
            return None;
        }
        let ctx = CgContextOwned(raw_ctx);
        let rect = CGRect {
            origin: CGPoint { x: 0.0, y: 0.0 },
            size: CGSize { width: w as f64, height: h as f64 },
        };
        unsafe { CGContextDrawImage(ctx.0, rect, img.0) };
        drop(ctx);
        Some((rgba, w, h))
    }

    /// Decode any ImageIO-supported format into a 9×8 8-bit grayscale buffer with EXIF transform applied.
    pub(crate) fn decode_gray_9x8(path: &Path) -> Option<[u8; 72]> {
        let src = open_source(path)?;
        let img = create_thumb_image(&src, 128, true)?;
        let iw = unsafe { CGImageGetWidth(img.0) };
        let ih = unsafe { CGImageGetHeight(img.0) };
        if iw == 0 || ih == 0 {
            return None;
        }
        let raw_cs = unsafe { CGColorSpaceCreateDeviceGray() };
        if raw_cs.is_null() {
            return None;
        }
        let cs = CgColorSpaceOwned(raw_cs);
        let (tw, th) = if iw <= 128 && ih <= 128 {
            (iw, ih)
        } else {
            let scale = 128.0 / (iw.max(ih) as f64);
            (
                ((iw as f64 * scale).round() as usize).clamp(1, 128),
                ((ih as f64 * scale).round() as usize).clamp(1, 128),
            )
        };
        let mut buf = vec![0u8; tw.checked_mul(th)?];
        let raw_ctx = unsafe {
            CGBitmapContextCreate(buf.as_mut_ptr() as *mut c_void, tw, th, 8, tw, cs.0, K_CG_IMAGE_ALPHA_NONE)
        };
        if raw_ctx.is_null() {
            return None;
        }
        let ctx = CgContextOwned(raw_ctx);
        unsafe {
            let interp = if tw == iw && th == ih { K_CG_INTERPOLATION_NONE } else { K_CG_INTERPOLATION_LOW };
            CGContextSetInterpolationQuality(ctx.0, interp);
            let rect = CGRect {
                origin: CGPoint { x: 0.0, y: 0.0 },
                size: CGSize { width: tw as f64, height: th as f64 },
            };
            CGContextDrawImage(ctx.0, rect, img.0);
        }
        drop(ctx);
        crate::phash::downsample_gray_to_9x8(&buf, tw, th)
    }
}

#[cfg(all(test, target_os = "macos"))]
mod tests {
    use super::macos::{decode_gray_9x8, decode_rgba_thumb, probe_dims};
    use crate::test_support::unique_temp_path;
    use std::fs;

    #[test]
    fn non_image_and_missing_files_return_none_without_null_cfrelease() {
        let dir = unique_temp_path("trove_imageio_null", "");
        fs::create_dir_all(&dir).unwrap();
        let txt = dir.join("note.txt");
        fs::write(&txt, b"plain text is not an image\n").unwrap();
        let missing = dir.join("does_not_exist.png");

        for p in [&txt, &missing] {
            assert_eq!(probe_dims(p), None);
            assert_eq!(decode_rgba_thumb(p, 128), None);
            assert_eq!(decode_gray_9x8(p), None);
        }

        let _ = fs::remove_dir_all(&dir);
    }
}
