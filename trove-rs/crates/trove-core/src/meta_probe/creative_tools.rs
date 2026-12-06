//! Phase 3 D5 Creative Tools & AIGC probes: Safetensors (zero-weight header), 3D LUT (`.cube`/`.3dl`),
//! ABR/Procreate brushes, ASE/ACO/Swatches/CLR color palettes, and ComfyUI topology extraction.

use serde_json::{json, Value};
use std::collections::{BTreeMap, BTreeSet};
use std::io::{Read, Seek, SeekFrom};
use trove_store::AssetDomainMetaRow;
use trove_types::{trait_bits, AssetDomain, AssetSubtype, CardGrammar};

use crate::zip_probe::{natural_cmp_ascii, ZipArchiveIndex, MAX_ZIP_META_BYTES};

use super::io::{merge_meta_json_fields, read_bounded_prefix, truncate_utf8_prefix};
use super::{EmbeddedPreviewLoc, MediaMetaProbeV3};

const MAX_SAFETENSORS_HEADER_BYTES: u64 = 16 * 1024 * 1024;
const MAX_LUT_SCAN_BYTES: usize = 64 * 1024;
const MAX_ABR_TIP_DIM: u32 = 2048;

/// Zero-weight `.safetensors` header fingerprint parser.
/// Reads ONLY the 8-byte LE `header_len` + JSON header (`<= 16 MiB` and `<= file_len - 8`).
/// NEVER reads a single byte of tensor weight data.
pub(crate) fn probe_safetensors_reader<R: Read + Seek>(
    r: &mut R,
    total_len: u64,
    out: &mut MediaMetaProbeV3,
) {
    if total_len < 10 || r.seek(SeekFrom::Start(0)).is_err() {
        return;
    }
    let mut len_buf = [0u8; 8];
    if r.read_exact(&mut len_buf).is_err() {
        return;
    }
    let header_len = u64::from_le_bytes(len_buf);
    if header_len == 0
        || header_len > MAX_SAFETENSORS_HEADER_BYTES
        || header_len.saturating_add(8) > total_len
    {
        return;
    }
    let mut hbuf = vec![0u8; header_len as usize];
    if r.read_exact(&mut hbuf).is_err() {
        return;
    }
    let Ok(Value::Object(root)) = serde_json::from_slice::<Value>(&hbuf) else {
        return;
    };

    let meta_obj = root.get("__metadata__").and_then(Value::as_object);
    let meta_str = |k: &str| -> Option<String> {
        meta_obj
            .and_then(|m| m.get(k))
            .and_then(Value::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
    };

    let base_ver = meta_str("ss_base_model_version")
        .or_else(|| meta_str("modelspec.architecture"))
        .or_else(|| meta_str("ss_sd_model_name"));
    let title = meta_str("modelspec.title").or_else(|| meta_str("ss_output_name"));
    let mut trigger_words: Vec<String> = Vec::new();
    if let Some(tp) = meta_str("modelspec.trigger_phrase").or_else(|| meta_str("trigger_words")) {
        for tok in tp.split([',', ';', '\n']) {
            let clean = tok.trim();
            if !clean.is_empty() && !trigger_words.iter().any(|x| x.eq_ignore_ascii_case(clean)) {
                trigger_words.push(clean.to_string());
                if trigger_words.len() >= 16 {
                    break;
                }
            }
        }
    }
    if trigger_words.is_empty() {
        if let Some(tf_raw) = meta_str("ss_tag_frequency") {
            if let Ok(Value::Object(buckets)) = serde_json::from_str::<Value>(&tf_raw) {
                let mut freq: Vec<(u64, String)> = Vec::new();
                for v in buckets.values() {
                    if let Some(map) = v.as_object() {
                        for (tag, cnt) in map {
                            if let Some(n) = cnt.as_u64() {
                                freq.push((n, tag.trim().to_string()));
                            }
                        }
                    }
                }
                freq.sort_by(|a, b| b.0.cmp(&a.0).then_with(|| a.1.cmp(&b.1)));
                for (_, t) in freq.into_iter().take(8) {
                    if !t.is_empty() && !trigger_words.contains(&t) {
                        trigger_words.push(t);
                    }
                }
            }
        }
    }

    // Inspect tensor keys for architecture, role (lora+rank / controlnet / vae / checkpoint), dtype & params
    let mut tensor_count: usize = 0;
    let mut param_count: u64 = 0;
    let mut dtype_counts: BTreeMap<String, usize> = BTreeMap::new();
    let mut is_lora = false;
    let mut lora_rank: Option<u64> = meta_str("ss_network_dim").and_then(|s| s.parse::<u64>().ok());
    let mut has_controlnet = false;
    let mut has_vae_enc = false;
    let mut has_vae_dec = false;
    let mut has_flux_keys = false;
    let mut has_sd3_keys = false;
    let mut has_wan_keys = false;
    let mut has_qwen_keys = false;
    let mut has_sdxl_keys = false;
    let mut has_sd15_keys = false;

    for (k, v) in &root {
        if k == "__metadata__" {
            continue;
        }
        let Some(tobj) = v.as_object() else {
            continue;
        };
        tensor_count += 1;
        if let Some(dt) = tobj.get("dtype").and_then(Value::as_str) {
            *dtype_counts.entry(dt.to_string()).or_insert(0) += 1;
        }
        let shape_dims: Vec<u64> = tobj
            .get("shape")
            .and_then(Value::as_array)
            .map(|arr| arr.iter().filter_map(Value::as_u64).collect())
            .unwrap_or_default();
        if !shape_dims.is_empty() {
            let p = shape_dims.iter().copied().fold(1u64, |acc, d| acc.saturating_mul(d));
            param_count = param_count.saturating_add(p);
        }

        let kl = k.to_ascii_lowercase();
        if kl.contains("lora_down")
            || kl.contains("lora_up")
            || kl.contains("lora_a")
            || kl.contains("lora_b")
            || kl.contains("hada_w1")
            || kl.contains("lokr_w1")
        {
            is_lora = true;
            if lora_rank.is_none() && (kl.contains("lora_down") || kl.contains("lora_a")) {
                if let Some(&min_d) = shape_dims.iter().filter(|&&d| d > 0 && d <= 512).min() {
                    lora_rank = Some(min_d);
                }
            }
        }
        if kl.contains("control_model") || kl.contains("controlnet") || kl.contains("zero_convs") {
            has_controlnet = true;
        }
        if kl.starts_with("encoder.") {
            has_vae_enc = true;
        }
        if kl.starts_with("decoder.") {
            has_vae_dec = true;
        }
        if kl.contains("double_blocks") || kl.contains("single_blocks") || kl.contains("img_in.") {
            has_flux_keys = true;
        }
        if kl.contains("joint_blocks") {
            has_sd3_keys = true;
        }
        if kl.contains("patch_embedding") && (kl.contains("text_embedding") || kl.contains("wan")) {
            has_wan_keys = true;
        }
        if kl.contains("img_mlp") || kl.contains("txt_mlp") || kl.contains("qwen") {
            has_qwen_keys = true;
        }
        if kl.contains("conditioner.embedders.1")
            || kl.contains("add_embedding")
            || kl.contains("label_emb")
            || kl.contains("te2_")
            || kl.contains("lora_te2")
        {
            has_sdxl_keys = true;
        }
        if kl.contains("input_blocks") || kl.contains("down_blocks") || kl.contains("lora_unet") {
            has_sd15_keys = true;
        }
    }

    // Resolve architecture string (metadata hint > tensor key fingerprint)
    let meta_arch_low = base_ver.as_deref().unwrap_or("").to_ascii_lowercase();
    let arch: &str = if meta_arch_low.contains("flux") || has_flux_keys {
        "Flux"
    } else if meta_arch_low.contains("wan") || has_wan_keys {
        "Wan"
    } else if meta_arch_low.contains("qwen") || has_qwen_keys {
        "Qwen"
    } else if meta_arch_low.contains("sd3") || meta_arch_low.contains("stable-diffusion-3") || has_sd3_keys {
        "SD3"
    } else if meta_arch_low.contains("sdxl") || meta_arch_low.contains("xl") || has_sdxl_keys {
        "SDXL"
    } else if meta_arch_low.contains("sd_v1") || meta_arch_low.contains("sd1") || has_sd15_keys {
        "SD1.5"
    } else {
        "Unknown"
    };

    let role: &str = if is_lora {
        "lora"
    } else if has_controlnet {
        "controlnet"
    } else if has_vae_enc && has_vae_dec && !has_flux_keys && !has_sd15_keys && !has_sd3_keys {
        "vae"
    } else {
        "checkpoint"
    };

    let primary_dtype = dtype_counts
        .iter()
        .max_by_key(|(_, c)| *c)
        .map(|(k, _)| k.clone());

    out.domain = AssetDomain::CreativeAi;
    out.subtype = AssetSubtype::AigcModel;
    out.card_grammar = CardGrammar::VisualCanvas;
    out.traits |= trait_bits::AIGC_MODEL | trait_bits::HAS_AI_META;

    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    if arch != "Unknown" {
        dm.aigc_arch = Some(arch.to_string());
    } else if let Some(ref bv) = base_ver {
        dm.aigc_arch = Some(truncate_utf8_prefix(bv, 64));
    }
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!("safetensors"));
    extra.insert("arch".into(), json!(arch));
    extra.insert("role".into(), json!(role));
    if let Some(rk) = lora_rank {
        extra.insert("rank".into(), json!(rk));
    }
    if let Some(dt) = primary_dtype {
        extra.insert("dtype".into(), json!(dt));
    }
    extra.insert("tensorCount".into(), json!(tensor_count));
    extra.insert("paramCount".into(), json!(param_count));
    extra.insert("headerBytes".into(), json!(header_len));
    if let Some(bv) = base_ver {
        extra.insert("baseModel".into(), json!(bv));
    }
    if let Some(t) = title {
        extra.insert("title".into(), json!(t));
    }
    if !trigger_words.is_empty() {
        extra.insert("triggerWords".into(), json!(trigger_words));
    }
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

/// Probe `.cube` / `.3dl` 3D LUT header (`<= 64 KiB`), validating `LUT_3D_SIZE (2..=65)` and first 4 RGB float triplets.
pub(crate) fn probe_lut_reader<R: Read + Seek>(
    r: &mut R,
    ext_low: &str,
    out: &mut MediaMetaProbeV3,
) {
    let buf = read_bounded_prefix(r, MAX_LUT_SCAN_BYTES);
    let text = String::from_utf8_lossy(&buf);

    let mut title: Option<String> = None;
    let mut lut_3d_size: Option<u32> = None;
    let mut lut_1d_size: Option<u32> = None;
    let mut domain_min: Option<[f64; 3]> = None;
    let mut domain_max: Option<[f64; 3]> = None;
    let mut valid_triplets: usize = 0;

    let parse_triplet = |s: &str| -> Option<[f64; 3]> {
        let mut it = s.split_whitespace();
        let a = it.next()?.parse::<f64>().ok()?;
        let b = it.next()?.parse::<f64>().ok()?;
        let c = it.next()?.parse::<f64>().ok()?;
        if it.next().is_some() {
            return None;
        }
        if a.is_finite() && b.is_finite() && c.is_finite() {
            Some([a, b, c])
        } else {
            None
        }
    };

    for raw_line in text.lines() {
        let line = raw_line.trim();
        if line.is_empty() || line.starts_with('#') {
            continue;
        }
        if let Some(rest) = line.strip_prefix("TITLE").map(str::trim) {
            let clean = rest.trim_matches('"').trim_matches('\'').trim();
            if !clean.is_empty() {
                title = Some(truncate_utf8_prefix(clean, 128));
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix("LUT_3D_SIZE").map(str::trim) {
            if let Ok(n) = rest.parse::<u32>() {
                if (2..=65).contains(&n) {
                    lut_3d_size = Some(n);
                } else {
                    return; // Out-of-bounds LUT_3D_SIZE fail-closed
                }
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix("LUT_1D_SIZE").map(str::trim) {
            if let Ok(n) = rest.parse::<u32>() {
                if (2..=65_536).contains(&n) {
                    lut_1d_size = Some(n);
                }
            }
            continue;
        }
        if let Some(rest) = line.strip_prefix("DOMAIN_MIN").map(str::trim) {
            domain_min = parse_triplet(rest);
            continue;
        }
        if let Some(rest) = line.strip_prefix("DOMAIN_MAX").map(str::trim) {
            domain_max = parse_triplet(rest);
            continue;
        }
        if ext_low == "3dl" && lut_3d_size.is_none() {
            // 3DL shaper line has >= 4 integers (e.g. 17 or 33 or 65 entries)
            let nums: Vec<f64> = line
                .split_whitespace()
                .filter_map(|t| t.parse::<f64>().ok())
                .collect();
            if nums.len() >= 4 && nums.len() <= 65 {
                lut_3d_size = Some(nums.len() as u32);
                continue;
            }
        }
        if parse_triplet(line).is_some() {
            valid_triplets += 1;
            if valid_triplets >= 4 && (lut_3d_size.is_some() || lut_1d_size.is_some() || ext_low == "3dl") {
                break;
            }
        }
    }

    if valid_triplets < 4 {
        return;
    }
    if ext_low == "cube" && lut_3d_size.is_none() && lut_1d_size.is_none() {
        return;
    }

    out.domain = AssetDomain::CreativeAi;
    out.subtype = AssetSubtype::Lut3d;
    out.card_grammar = CardGrammar::LutFilter;
    out.traits |= trait_bits::LUT_3D;

    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!(ext_low));
    if let Some(t) = title {
        extra.insert("title".into(), json!(t));
    }
    if let Some(sz) = lut_3d_size {
        extra.insert("lut3dSize".into(), json!(sz));
    }
    if let Some(sz) = lut_1d_size {
        extra.insert("lut1dSize".into(), json!(sz));
    }
    if let Some(mn) = domain_min {
        extra.insert("domainMin".into(), json!(mn));
    }
    if let Some(mx) = domain_max {
        extra.insert("domainMax".into(), json!(mx));
    }
    extra.insert("validTriplets".into(), json!(valid_triplets));
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

/// Probe Adobe Photoshop `.abr` brush library (v1/v2/v6/v7/v10 `8BIM samp` section).
/// Parses brush count + first 16 tip descriptors (offset, bounds <= 2048x2048, depth, compression 0/1).
pub(crate) fn probe_abr_reader<R: Read + Seek>(
    r: &mut R,
    total_len: u64,
    out: &mut MediaMetaProbeV3,
) {
    if total_len < 4 || r.seek(SeekFrom::Start(0)).is_err() {
        return;
    }
    let mut head = [0u8; 4];
    if r.read_exact(&mut head).is_err() {
        return;
    }
    let version = u16::from_be_bytes([head[0], head[1]]);
    let subversion = u16::from_be_bytes([head[2], head[3]]);
    if !matches!(version, 1 | 2 | 6 | 7 | 10) {
        return;
    }

    let mut brush_count: usize = 0;
    let mut tips: Vec<Value> = Vec::new();

    if version >= 6 {
        // Walk `8BIM` sections looking for `samp`
        let mut pos = 4u64;
        let mut shdr = [0u8; 12];
        for _ in 0..128 {
            if pos + 12 > total_len {
                break;
            }
            if r.seek(SeekFrom::Start(pos)).is_err() || r.read_exact(&mut shdr).is_err() {
                break;
            }
            if &shdr[0..4] != b"8BIM" {
                break;
            }
            let tag = [shdr[4], shdr[5], shdr[6], shdr[7]];
            let sec_len = u32::from_be_bytes([shdr[8], shdr[9], shdr[10], shdr[11]]) as u64;
            let body = pos + 12;
            let sec_end = body.saturating_add(sec_len).min(total_len);

            if &tag == b"samp" {
                let mut cur = body;
                while cur + 4 <= sec_end && brush_count < 4096 {
                    if r.seek(SeekFrom::Start(cur)).is_err() {
                        break;
                    }
                    let mut blen_b = [0u8; 4];
                    if r.read_exact(&mut blen_b).is_err() {
                        break;
                    }
                    let blen = u32::from_be_bytes(blen_b) as u64;
                    let rec_start = cur + 4;
                    let rec_end = rec_start.saturating_add(blen);
                    if blen == 0 || rec_end > sec_end {
                        break;
                    }
                    brush_count += 1;

                    if tips.len() < 16 {
                        // Read bounded tip header prefix (subv 1: 47B header; subv 2: 301B header)
                        let hdr_want = (blen as usize).min(384);
                        let mut th = vec![0u8; hdr_want];
                        if r.read_exact(&mut th).is_ok() {
                            // Tip prefix begins with Pascal string (1B len + bytes; v6+ usually 37-byte UUID)
                            // followed by misc bytes and (top, left, bottom, right: 4×i32 BE, depth u16 BE, comp u8).
                            let meta_off = if subversion == 1 {
                                // v6.1: 37B id + 10B misc = 47, or check standard offset 47 / 37
                                if th.len() >= 47 + 19 { Some(47usize) } else { None }
                            } else {
                                // v6.2: 37B id + 264B misc = 301, fallback check at 47
                                if th.len() >= 301 + 19 {
                                    Some(301usize)
                                } else if th.len() >= 47 + 19 {
                                    Some(47usize)
                                } else {
                                    None
                                }
                            };
                            if let Some(off) = meta_off {
                                let top = i32::from_be_bytes([th[off], th[off + 1], th[off + 2], th[off + 3]]);
                                let left = i32::from_be_bytes([th[off + 4], th[off + 5], th[off + 6], th[off + 7]]);
                                let bottom = i32::from_be_bytes([th[off + 8], th[off + 9], th[off + 10], th[off + 11]]);
                                let right = i32::from_be_bytes([th[off + 12], th[off + 13], th[off + 14], th[off + 15]]);
                                let depth = u16::from_be_bytes([th[off + 16], th[off + 17]]);
                                let comp = th[off + 18];
                                let w = right.saturating_sub(left).max(0) as u32;
                                let h = bottom.saturating_sub(top).max(0) as u32;
                                if w > 0
                                    && h > 0
                                    && w <= MAX_ABR_TIP_DIM
                                    && h <= MAX_ABR_TIP_DIM
                                    && matches!(comp, 0 | 1)
                                {
                                    tips.push(json!({
                                        "index": brush_count - 1,
                                        "offset": rec_start + off as u64 + 19,
                                        "width": w,
                                        "height": h,
                                        "depth": depth,
                                        "compression": comp,
                                    }));
                                }
                            }
                        }
                    }

                    // ABR v6 records pad to 4-byte alignment
                    let padded = (blen + 3) & !3;
                    cur = rec_start.saturating_add(padded);
                }
            }

            let step = sec_len.saturating_add(sec_len & 1);
            pos = body.saturating_add(step);
        }
    } else {
        // ABR v1 / v2: subversion field holds count
        brush_count = subversion as usize;
    }

    out.domain = AssetDomain::CreativeAi;
    out.subtype = AssetSubtype::BrushPack;
    out.card_grammar = CardGrammar::VisualCanvas;
    out.traits |= trait_bits::BRUSH_PACK;

    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!("abr"));
    extra.insert("version".into(), json!(version));
    extra.insert("subversion".into(), json!(subversion));
    extra.insert("brushCount".into(), json!(brush_count));
    if !tips.is_empty() {
        extra.insert("tips".into(), json!(tips));
    }
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

/// Probe Procreate `.brush` / `.brushset` ZIP archives: extracts up to 16 `QuickLook/Thumbnail.png` entries.
pub(crate) fn probe_procreate_brush_zip<R: Read + Seek>(
    r: &mut R,
    ext_low: &str,
    out: &mut MediaMetaProbeV3,
) {
    let Ok(idx) = ZipArchiveIndex::from_reader(r) else {
        return;
    };
    let mut thumbs: Vec<(String, u64)> = idx
        .entries()
        .iter()
        .filter(|e| {
            if e.is_dir {
                return false;
            }
            let low = e.name.to_ascii_lowercase();
            low.ends_with("quicklook/thumbnail.png") || low == "thumbnail.png"
        })
        .map(|e| (e.name.clone(), e.uncompressed_size))
        .collect();
    thumbs.sort_by(|a, b| natural_cmp_ascii(&a.0, &b.0));

    let total_brushes = thumbs.len();
    if let Some((first_name, first_sz)) = thumbs.first() {
        out.embedded_preview = Some(EmbeddedPreviewLoc::ZipEntry {
            entry: first_name.clone(),
            mime: Some("image/png".to_string()),
            uncompressed_size: Some(*first_sz),
        });
    }
    let thumb_names: Vec<String> = thumbs.into_iter().take(16).map(|(n, _)| n).collect();

    out.domain = AssetDomain::CreativeAi;
    out.subtype = AssetSubtype::BrushPack;
    out.card_grammar = CardGrammar::VisualCanvas;
    out.traits |= trait_bits::BRUSH_PACK;

    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!(ext_low));
    extra.insert("brushCount".into(), json!(total_brushes.max(1)));
    if !thumb_names.is_empty() {
        extra.insert("thumbnails".into(), json!(thumb_names));
    }
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

fn hsb_to_rgb(h: f64, s: f64, v: f64) -> [u8; 3] {
    let h = h.rem_euclid(1.0) * 6.0;
    let s = s.clamp(0.0, 1.0);
    let v = v.clamp(0.0, 1.0);
    let i = h.floor() as i32;
    let f = h - (i as f64);
    let p = v * (1.0 - s);
    let q = v * (1.0 - f * s);
    let t = v * (1.0 - (1.0 - f) * s);
    let (r, g, b) = match i.rem_euclid(6) {
        0 => (v, t, p),
        1 => (q, v, p),
        2 => (p, v, t),
        3 => (p, q, v),
        4 => (t, p, v),
        _ => (v, p, q),
    };
    [
        (r * 255.0).round().clamp(0.0, 255.0) as u8,
        (g * 255.0).round().clamp(0.0, 255.0) as u8,
        (b * 255.0).round().clamp(0.0, 255.0) as u8,
    ]
}

fn apply_extracted_colors(colors: Vec<[u8; 3]>, format: &str, out: &mut MediaMetaProbeV3) {
    out.domain = AssetDomain::CreativeAi;
    out.subtype = AssetSubtype::PaletteSwatch;
    out.card_grammar = CardGrammar::SwatchAtom;
    out.traits = (out.traits & !(trait_bits::PIXEL_ART | trait_bits::HAS_ALPHA))
        | trait_bits::PALETTE_SWATCH;

    let mut hex_list: Vec<String> = Vec::with_capacity(colors.len());
    let mut pals: Vec<([u8; 3], f64)> = Vec::with_capacity(colors.len());
    let n = colors.len().max(1) as f64;
    for rgb in colors.into_iter().take(32) {
        hex_list.push(format!("#{:02X}{:02X}{:02X}", rgb[0], rgb[1], rgb[2]));
        pals.push((rgb, (100.0 / n * 10.0).round() / 10.0));
    }
    if !pals.is_empty() {
        out.extracted_palettes = pals;
    }
    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!(format));
    extra.insert("colorCount".into(), json!(hex_list.len()));
    if !hex_list.is_empty() {
        extra.insert("colors".into(), json!(hex_list));
    }
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

/// Extract RGB swatches from Adobe Swatch Exchange (`.ase`, `ASEF` magic).
pub(crate) fn probe_ase_swatch_bytes(bytes: &[u8], out: &mut MediaMetaProbeV3) {
    if bytes.len() < 12 || &bytes[0..4] != b"ASEF" {
        return;
    }
    let block_count = u32::from_be_bytes([bytes[8], bytes[9], bytes[10], bytes[11]]) as usize;
    let mut pos = 12usize;
    let mut colors: Vec<[u8; 3]> = Vec::new();
    for _ in 0..block_count.min(1024) {
        if pos + 6 > bytes.len() {
            break;
        }
        let btype = u16::from_be_bytes([bytes[pos], bytes[pos + 1]]);
        let blen = u32::from_be_bytes([bytes[pos + 2], bytes[pos + 3], bytes[pos + 4], bytes[pos + 5]]) as usize;
        let body = pos + 6;
        let next = body.saturating_add(blen);
        if next > bytes.len() {
            break;
        }
        if btype == 0x0001 && blen >= 6 {
            let name_chars = u16::from_be_bytes([bytes[body], bytes[body + 1]]) as usize;
            let model_off = body.saturating_add(2).saturating_add(name_chars.saturating_mul(2));
            if model_off + 8 <= next {
                let model = &bytes[model_off..model_off + 4];
                let d = &bytes[model_off + 4..next];
                let rgb_opt = match model {
                    b"RGB " if d.len() >= 12 => {
                        let r = f32::from_be_bytes([d[0], d[1], d[2], d[3]]) as f64;
                        let g = f32::from_be_bytes([d[4], d[5], d[6], d[7]]) as f64;
                        let b = f32::from_be_bytes([d[8], d[9], d[10], d[11]]) as f64;
                        Some([
                            (r * 255.0).round().clamp(0.0, 255.0) as u8,
                            (g * 255.0).round().clamp(0.0, 255.0) as u8,
                            (b * 255.0).round().clamp(0.0, 255.0) as u8,
                        ])
                    }
                    b"CMYK" if d.len() >= 16 => {
                        let c = f32::from_be_bytes([d[0], d[1], d[2], d[3]]).clamp(0.0, 1.0) as f64;
                        let m = f32::from_be_bytes([d[4], d[5], d[6], d[7]]).clamp(0.0, 1.0) as f64;
                        let y = f32::from_be_bytes([d[8], d[9], d[10], d[11]]).clamp(0.0, 1.0) as f64;
                        let k = f32::from_be_bytes([d[12], d[13], d[14], d[15]]).clamp(0.0, 1.0) as f64;
                        Some([
                            ((1.0 - c) * (1.0 - k) * 255.0).round().clamp(0.0, 255.0) as u8,
                            ((1.0 - m) * (1.0 - k) * 255.0).round().clamp(0.0, 255.0) as u8,
                            ((1.0 - y) * (1.0 - k) * 255.0).round().clamp(0.0, 255.0) as u8,
                        ])
                    }
                    b"GRAY" if d.len() >= 4 => {
                        let g = (f32::from_be_bytes([d[0], d[1], d[2], d[3]]) * 255.0)
                            .round()
                            .clamp(0.0, 255.0) as u8;
                        Some([g, g, g])
                    }
                    _ => None,
                };
                if let Some(rgb) = rgb_opt {
                    colors.push(rgb);
                    if colors.len() >= 32 {
                        break;
                    }
                }
            }
        }
        pos = next;
    }
    apply_extracted_colors(colors, "ase_swatch", out);
}

/// Extract RGB swatches from Adobe Color Swatch (`.aco` v1/v2).
pub(crate) fn probe_aco_swatch_bytes(bytes: &[u8], out: &mut MediaMetaProbeV3) {
    if bytes.len() < 4 {
        return;
    }
    let version = u16::from_be_bytes([bytes[0], bytes[1]]);
    let count = u16::from_be_bytes([bytes[2], bytes[3]]) as usize;
    if (version != 1 && version != 2) || count == 0 {
        return;
    }
    let mut pos = 4usize;
    let mut colors: Vec<[u8; 3]> = Vec::new();
    for _ in 0..count.min(256) {
        if pos + 10 > bytes.len() {
            break;
        }
        let cs = u16::from_be_bytes([bytes[pos], bytes[pos + 1]]);
        let w = u16::from_be_bytes([bytes[pos + 2], bytes[pos + 3]]) as f64;
        let x = u16::from_be_bytes([bytes[pos + 4], bytes[pos + 5]]) as f64;
        let y = u16::from_be_bytes([bytes[pos + 6], bytes[pos + 7]]) as f64;
        let z = u16::from_be_bytes([bytes[pos + 8], bytes[pos + 9]]) as f64;
        pos += 10;
        if version == 2 {
            if pos + 4 > bytes.len() {
                break;
            }
            let nchars = u32::from_be_bytes([bytes[pos], bytes[pos + 1], bytes[pos + 2], bytes[pos + 3]]) as usize;
            pos = pos.saturating_add(4).saturating_add(nchars.saturating_mul(2));
        }
        let rgb_opt = match cs {
            0 => Some([
                (w / 257.0).round().clamp(0.0, 255.0) as u8,
                (x / 257.0).round().clamp(0.0, 255.0) as u8,
                (y / 257.0).round().clamp(0.0, 255.0) as u8,
            ]),
            1 => Some(hsb_to_rgb(w / 65535.0, x / 65535.0, y / 65535.0)),
            2 => {
                let c = 1.0 - (w / 65535.0);
                let m = 1.0 - (x / 65535.0);
                let ye = 1.0 - (y / 65535.0);
                let k = 1.0 - (z / 65535.0);
                Some([
                    ((1.0 - c) * (1.0 - k) * 255.0).round().clamp(0.0, 255.0) as u8,
                    ((1.0 - m) * (1.0 - k) * 255.0).round().clamp(0.0, 255.0) as u8,
                    ((1.0 - ye) * (1.0 - k) * 255.0).round().clamp(0.0, 255.0) as u8,
                ])
            }
            8 => {
                let g = ((1.0 - w / 10000.0) * 255.0).round().clamp(0.0, 255.0) as u8;
                Some([g, g, g])
            }
            _ => None,
        };
        if let Some(rgb) = rgb_opt {
            colors.push(rgb);
            if colors.len() >= 32 {
                break;
            }
        }
    }
    apply_extracted_colors(colors, "aco_swatch", out);
}

/// Extract RGB swatches from Procreate `.swatches` ZIP (`Swatches.json`).
pub(crate) fn probe_procreate_swatches_zip<R: Read + Seek>(r: &mut R, out: &mut MediaMetaProbeV3) {
    let Ok(idx) = ZipArchiveIndex::from_reader(r) else {
        return;
    };
    let Some(entry) = idx.find_ignore_case("Swatches.json").cloned() else {
        return;
    };
    let Ok(bytes) = idx.read_entry_from_reader(r, &entry, MAX_ZIP_META_BYTES) else {
        return;
    };
    let Ok(val) = serde_json::from_slice::<Value>(&bytes) else {
        return;
    };
    let arr_opt = match &val {
        Value::Array(a) => a.first().and_then(|o| o.get("swatches")).and_then(Value::as_array),
        Value::Object(o) => o.get("swatches").and_then(Value::as_array),
        _ => None,
    };
    let mut colors: Vec<[u8; 3]> = Vec::new();
    if let Some(arr) = arr_opt {
        for sw in arr {
            let Some(obj) = sw.as_object() else {
                continue;
            };
            if let (Some(h), Some(s), Some(b)) = (
                obj.get("hue").and_then(Value::as_f64),
                obj.get("saturation").and_then(Value::as_f64),
                obj.get("brightness").and_then(Value::as_f64),
            ) {
                colors.push(hsb_to_rgb(h, s, b));
                if colors.len() >= 32 {
                    break;
                }
            }
        }
    }
    apply_extracted_colors(colors, "procreate_swatches", out);
}

/// Extract RGB colors from macOS `.clr` color list (ASCII float triplets / hex strings inside NSColorList).
pub(crate) fn probe_clr_swatch_bytes(bytes: &[u8], out: &mut MediaMetaProbeV3) {
    let slice = &bytes[..bytes.len().min(262_144)];
    let text = String::from_utf8_lossy(slice);
    let mut colors: Vec<[u8; 3]> = Vec::new();
    // Scan for `#RRGGBB` hex tokens or ASCII `r g b` (0.0..=1.0) strings stored inside NSKeyedArchiver NSRGB blobs
    for tok in text.split(|c: char| !(c.is_ascii_alphanumeric() || c == '#' || c == '.')) {
        if tok.len() == 7 && tok.starts_with('#') {
            if let Some(rgb) = trove_types::hex_to_rgb(tok) {
                if !colors.contains(&rgb) {
                    colors.push(rgb);
                    if colors.len() >= 32 {
                        break;
                    }
                }
            }
        }
    }
    if colors.is_empty() {
        // Scan null-terminated ASCII runs like "0.95 0.25 0.10" (NSRGB payload in macOS .clr bplist)
        for run in slice.split(|&b| b == 0 || b < 0x20 || b > 0x7E) {
            if run.len() < 5 || run.len() > 64 {
                continue;
            }
            if let Ok(s) = std::str::from_utf8(run) {
                let parts: Vec<f64> = s
                    .split_whitespace()
                    .filter_map(|p| p.parse::<f64>().ok())
                    .collect();
                if (parts.len() == 3 || parts.len() == 4)
                    && parts.iter().all(|v| v.is_finite() && (0.0..=1.0).contains(v))
                {
                    let rgb = [
                        (parts[0] * 255.0).round().clamp(0.0, 255.0) as u8,
                        (parts[1] * 255.0).round().clamp(0.0, 255.0) as u8,
                        (parts[2] * 255.0).round().clamp(0.0, 255.0) as u8,
                    ];
                    if !colors.contains(&rgb) {
                        colors.push(rgb);
                        if colors.len() >= 32 {
                            break;
                        }
                    }
                }
            }
        }
    }
    apply_extracted_colors(colors, "macos_clr", out);
}

/// Enrich ComfyUI workflow JSON (`nodes+links` or API prompt) with topology summary (`nodeTypes`, `linkCount`, `checkpoints`, `loras`, `samplers`).
pub(crate) fn extract_comfyui_topology(obj: &serde_json::Map<String, Value>, is_ui_graph: bool) -> Value {
    let mut node_types: BTreeSet<String> = BTreeSet::new();
    let mut checkpoints: BTreeSet<String> = BTreeSet::new();
    let mut loras: BTreeSet<String> = BTreeSet::new();
    let mut samplers: BTreeSet<String> = BTreeSet::new();
    let mut node_count = 0usize;
    let mut link_count = 0usize;

    if is_ui_graph {
        if let Some(nodes) = obj.get("nodes").and_then(Value::as_array) {
            node_count = nodes.len();
            for n in nodes.iter().take(512) {
                if let Some(t) = n.get("type").and_then(Value::as_str) {
                    node_types.insert(t.to_string());
                    let tl = t.to_ascii_lowercase();
                    if let Some(wv) = n.get("widgets_values").and_then(Value::as_array) {
                        if tl.contains("checkpoint") || tl.contains("unetloader") {
                            if let Some(s) = wv.first().and_then(Value::as_str) {
                                checkpoints.insert(s.to_string());
                            }
                        } else if tl.contains("lora") {
                            if let Some(s) = wv.first().and_then(Value::as_str) {
                                loras.insert(s.to_string());
                            }
                        } else if tl.contains("sampler") {
                            for v in wv {
                                if let Some(s) = v.as_str() {
                                    if matches!(
                                        s,
                                        "euler" | "euler_ancestral" | "dpmpp_2m" | "dpmpp_sde" | "uni_pc" | "ddim" | "heun"
                                    ) {
                                        samplers.insert(s.to_string());
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        link_count = obj
            .get("links")
            .and_then(Value::as_array)
            .map(|a| a.len())
            .unwrap_or(0);
    } else {
        node_count = obj.len();
        for n in obj.values().take(512) {
            let Some(nobj) = n.as_object() else {
                continue;
            };
            if let Some(ct) = nobj.get("class_type").and_then(Value::as_str) {
                node_types.insert(ct.to_string());
            }
            if let Some(inputs) = nobj.get("inputs").and_then(Value::as_object) {
                for (k, v) in inputs {
                    if v.is_array() {
                        link_count += 1;
                    } else if let Some(s) = v.as_str() {
                        match k.as_str() {
                            "ckpt_name" | "unet_name" => {
                                checkpoints.insert(s.to_string());
                            }
                            "lora_name" => {
                                loras.insert(s.to_string());
                            }
                            "sampler_name" => {
                                samplers.insert(s.to_string());
                            }
                            _ => {}
                        }
                    }
                }
            }
        }
    }

    json!({
        "format": if is_ui_graph { "comfyui_workflow" } else { "comfyui_api" },
        "nodeCount": node_count,
        "linkCount": link_count,
        "nodeTypes": node_types.into_iter().take(32).collect::<Vec<_>>(),
        "checkpoints": checkpoints.into_iter().take(8).collect::<Vec<_>>(),
        "loras": loras.into_iter().take(16).collect::<Vec<_>>(),
        "samplers": samplers.into_iter().take(8).collect::<Vec<_>>(),
    })
}

