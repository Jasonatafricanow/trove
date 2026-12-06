//! Lightweight multimodal thumbnail loader (`<= 512 px`, Base64) for MCP 2.0 `type: "image"` blocks
//! and `trove://item/{id}/thumb` resources.
//!
//! - Uses Apple `ImageIO` (`CGImageSourceCreateThumbnailAtIndex`) on macOS for zero-dependency,
//!   EXIF-oriented, hardware-accelerated downscaling of JPEG/PNG/WebP/HEIC/AVIF/BMP/TIFF/RAW/GIF.
//! - Falls back cleanly to raw web-safe raster files (`<= 2 MiB`) on non-macOS or unsupported formats.
//! - Defense-in-depth `NO_MCP` privacy guard: refuses any `rec.no_mcp()` asset with uniform not-found error.

use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine as _;
use std::fs;
use std::path::Path;
use trove_core::asset::image_dims_stdlib;
use trove_core::ItemRecord;

pub const DEFAULT_THUMB_MAX_PX: u32 = 512;
pub const MAX_THUMB_PX: u32 = 512;
pub const MIN_THUMB_PX: u32 = 32;
const MAX_FALLBACK_RAW_BYTES: usize = 2 * 1024 * 1024;

#[derive(Debug, Clone)]
pub struct EncodedThumb {
    pub mime_type: &'static str,
    pub base64_data: String,
    pub width: u32,
    pub height: u32,
    pub byte_len: usize,
}

fn sniff_image_mime(bytes: &[u8]) -> Option<&'static str> {
    if bytes.len() >= 8 && &bytes[0..8] == b"\x89PNG\r\n\x1a\n" {
        return Some("image/png");
    }
    if bytes.len() >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF {
        return Some("image/jpeg");
    }
    if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        return Some("image/webp");
    }
    if bytes.len() >= 6 && (&bytes[0..6] == b"GIF87a" || &bytes[0..6] == b"GIF89a") {
        return Some("image/gif");
    }
    if bytes.len() >= 2 && &bytes[0..2] == b"BM" {
        return Some("image/bmp");
    }
    None
}

/// Generate a `<= 512 px` Base64-encoded thumbnail for a single MCP-visible `ItemRecord`.
pub fn load_item_thumbnail_base64(rec: &ItemRecord, requested_max_px: u32) -> Result<EncodedThumb, String> {
    // Defense-in-depth: never read bytes from a NO_MCP item; return identical not-found error.
    if rec.no_mcp() {
        return Err(format!("条目不存在：{}", rec.id));
    }

    let max_px = requested_max_px.clamp(MIN_THUMB_PX, MAX_THUMB_PX);
    let candidates: [Option<&Path>; 2] = [
        rec.thumb.as_deref().filter(|p| p.is_file()),
        rec.original.as_deref().filter(|p| p.is_file()),
    ];

    let mut chosen: Option<&Path> = None;
    for cand in candidates.into_iter().flatten() {
        chosen = Some(cand);
        break;
    }
    let Some(src_path) = chosen else {
        return Err(format!("条目 {} 没有可用的缩略图或原文件", rec.id));
    };

    #[cfg(target_os = "macos")]
    {
        // Try preferred candidate first; if rec.thumb fails, try rec.original.
        for cand in candidates.into_iter().flatten() {
            if let Ok((bytes, mime, w, h)) = macos_imageio::render_thumb(cand, max_px) {
                let b64 = B64.encode(&bytes);
                return Ok(EncodedThumb {
                    mime_type: mime,
                    base64_data: b64,
                    width: w,
                    height: h,
                    byte_len: bytes.len(),
                });
            }
        }
    }

    // Fallback: direct read of web-safe raster files (PNG/JPEG/WebP/GIF/BMP) capped at 2 MiB.
    let meta = fs::metadata(src_path)
        .map_err(|e| format!("无法读取条目 {} 的媒体文件：{e}", rec.id))?;
    if meta.len() as usize > MAX_FALLBACK_RAW_BYTES {
        return Err(format!(
            "条目 {} 原文件过大（{} 字节）且无法生成缩略图",
            rec.id,
            meta.len()
        ));
    }
    let raw = fs::read(src_path)
        .map_err(|e| format!("无法读取条目 {} 的媒体文件：{e}", rec.id))?;
    let Some(mime) = sniff_image_mime(&raw) else {
        return Err(format!(
            "条目 {}（.{}）不支持直接生成缩略图",
            rec.id,
            rec.ext_lower.as_str()
        ));
    };
    let (w, h) = image_dims_stdlib(src_path);
    let b64 = B64.encode(&raw);
    Ok(EncodedThumb {
        mime_type: mime,
        base64_data: b64,
        width: w,
        height: h,
        byte_len: raw.len(),
    })
}

#[cfg(target_os = "macos")]
mod macos_imageio {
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

    const K_CF_STRING_ENCODING_UTF8: u32 = 0x0800_0100;
    const K_CF_NUMBER_INT_TYPE: CFIndex = 9;
    const K_CF_NUMBER_FLOAT64_TYPE: CFIndex = 13;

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
        fn CGImageGetWidth(image: CGImageRef) -> usize;
        fn CGImageGetHeight(image: CGImageRef) -> usize;
        fn CGImageRelease(image: CGImageRef);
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
                return Err("empty encoded thumbnail".to_string());
            }
            let ptr = CFDataGetBytePtr(cf_data.as_ptr() as CFDataRef);
            if ptr.is_null() {
                return Err("null CFData byte pointer".to_string());
            }
            Ok(std::slice::from_raw_parts(ptr, len as usize).to_vec())
        }
    }

    pub fn render_thumb(path: &Path, max_px: u32) -> Result<(Vec<u8>, &'static str, u32, u32), String> {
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
        let w = unsafe { CGImageGetWidth(img.0) } as u32;
        let h = unsafe { CGImageGetHeight(img.0) } as u32;

        // Prefer compact JPEG (0.82) for vision agents; use PNG for tiny/alpha-likely PNG/GIF/WebP.
        let ext_lower = path
            .extension()
            .and_then(|e| e.to_str())
            .unwrap_or("")
            .to_ascii_lowercase();
        let prefer_png = matches!(ext_lower.as_str(), "png" | "gif" | "webp" | "ico")
            && w <= 512
            && h <= 512;
        if prefer_png {
            if let Ok(png) = encode_cgimage(img.0, "public.png\0", None) {
                if png.len() <= 262_144 {
                    return Ok((png, "image/png", w, h));
                }
            }
        }
        if let Ok(jpg) = encode_cgimage(img.0, "public.jpeg\0", Some(0.82)) {
            return Ok((jpg, "image/jpeg", w, h));
        }
        let png = encode_cgimage(img.0, "public.png\0", None)?;
        Ok((png, "image/png", w, h))
    }
}
