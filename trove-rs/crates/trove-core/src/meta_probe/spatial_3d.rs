//! Unified 3D / Spatial probes: GLB/glTF JSON, Wavefront OBJ/MTL, MaterialX, STL, and USDZ.

use serde_json::{json, Value};
use std::collections::BTreeSet;
use std::io::{BufRead, BufReader, Read, Seek, SeekFrom};
use trove_store::{AssetDomainMetaRow, CompoundHint};
use trove_types::{trait_bits, AssetDomain, AssetSubtype, CardGrammar};

use crate::zip_probe::ZipArchiveIndex;

use super::doc_text::{strip_doctype_blocks, xml_attr_value};
use super::io::{merge_meta_json_fields, push_unique_ref, read_bounded_prefix};
use super::{MediaMetaProbe, MediaMetaProbeV3, Model3dProbeMeta};

const MAX_OBJ_SCAN_BYTES: u64 = 64 * 1024 * 1024;
const MAX_ASCII_STL_SCAN_BYTES: u64 = 64 * 1024 * 1024;

fn attach_refs(out: &mut MediaMetaProbeV3, refs: &[String]) {
    if refs.is_empty() {
        return;
    }
    let hint = out.compound_hint.get_or_insert_with(CompoundHint::default);
    for rp in refs {
        if !hint.referenced_rel_paths.contains(rp) {
            hint.referenced_rel_paths.push(rp.clone());
        }
    }
}

/// Shared glTF 2.0 JSON analyzer powering BOTH binary `.glb` (`probe_glb_*`) and `.gltf` (`probe_gltf_v3`).
fn parse_gltf_json_doc(doc: &Value, format: &str) -> (Model3dProbeMeta, Vec<String>) {
    let mut refs: Vec<String> = Vec::new();
    for (arr_key, cap) in [("buffers", 64usize), ("images", 128usize)] {
        if let Some(items) = doc.get(arr_key).and_then(Value::as_array) {
            for item in items.iter().take(cap) {
                if let Some(uri) = item.get("uri").and_then(Value::as_str) {
                    if !uri.starts_with("data:") {
                        push_unique_ref(&mut refs, uri);
                    }
                }
            }
        }
    }

    let meshes_arr = doc.get("meshes").and_then(Value::as_array);
    let materials_arr = doc.get("materials").and_then(Value::as_array);
    let accessors = doc.get("accessors").and_then(Value::as_array);
    let meshes = meshes_arr.map(|a| a.len() as u32).unwrap_or(0);
    let materials = materials_arr.map(|a| a.len() as u32).unwrap_or(0);

    let mut pbr_slots_mask: u16 = 0;
    if let Some(mats) = materials_arr {
        for mat in mats {
            if let Some(pbr) = mat.get("pbrMetallicRoughness").and_then(Value::as_object) {
                if pbr.contains_key("baseColorTexture") {
                    pbr_slots_mask |= 1 << 0;
                }
                if pbr.contains_key("metallicRoughnessTexture") {
                    pbr_slots_mask |= (1 << 2) | (1 << 3);
                }
            }
            if mat.get("normalTexture").is_some() {
                pbr_slots_mask |= 1 << 1;
            }
            if mat.get("occlusionTexture").is_some() {
                pbr_slots_mask |= 1 << 4;
            }
            if mat.get("emissiveTexture").is_some() {
                pbr_slots_mask |= 1 << 6;
            }
            if matches!(mat.get("alphaMode").and_then(Value::as_str), Some("BLEND" | "MASK")) {
                pbr_slots_mask |= 1 << 7;
            }
        }
    }

    let has_animations = doc
        .get("animations")
        .and_then(Value::as_array)
        .is_some_and(|a| !a.is_empty());

    let mut triangles: u64 = 0;
    if let (Some(ms), Some(accs)) = (meshes_arr, accessors) {
        for m in ms {
            if let Some(prims) = m.get("primitives").and_then(Value::as_array) {
                for p in prims {
                    let mode = p.get("mode").and_then(Value::as_u64).unwrap_or(4);
                    let count_opt = p
                        .get("indices")
                        .and_then(Value::as_u64)
                        .and_then(|idx| accs.get(idx as usize))
                        .and_then(|a| a.get("count"))
                        .and_then(Value::as_u64)
                        .or_else(|| {
                            p.get("attributes")
                                .and_then(|at| at.get("POSITION"))
                                .and_then(Value::as_u64)
                                .and_then(|idx| accs.get(idx as usize))
                                .and_then(|a| a.get("count"))
                                .and_then(Value::as_u64)
                        });
                    if let Some(c) = count_opt {
                        triangles = triangles.saturating_add(match mode {
                            4 => c / 3,
                            5 | 6 => c.saturating_sub(2),
                            _ => 0,
                        });
                    }
                }
            }
        }
    }

    (
        Model3dProbeMeta {
            format: format.to_string(),
            meshes,
            triangles,
            materials,
            has_animations,
            pbr_slots_mask,
        },
        refs,
    )
}

pub(crate) fn probe_glb_bytes(bytes: &[u8]) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    if bytes.len() < 20 || &bytes[0..4] != b"glTF" {
        return out;
    }
    let chunk0_len = u32::from_le_bytes([bytes[12], bytes[13], bytes[14], bytes[15]]) as usize;
    let chunk0_type = u32::from_le_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
    if chunk0_type != 0x4E4F_534A || 20usize.saturating_add(chunk0_len) > bytes.len() {
        return out;
    }
    let Ok(doc) = serde_json::from_slice::<Value>(&bytes[20..20 + chunk0_len]) else {
        return out;
    };
    let (m3d, _) = parse_gltf_json_doc(&doc, "glb");
    out.model3d = Some(m3d);
    out
}

pub(crate) fn probe_glb_reader<R: Read + Seek>(r: &mut R) -> MediaMetaProbe {
    let buf = read_bounded_prefix(r, 2 * 1024 * 1024);
    probe_glb_bytes(&buf)
}

/// Probe `.gltf` JSON for mesh/triangle/material stats AND exact relative `buffers`/`images` URIs.
pub(crate) fn probe_gltf_v3<R: Read + Seek>(r: &mut R, out: &mut MediaMetaProbeV3) {
    let buf = read_bounded_prefix(r, 8 * 1024 * 1024);
    let Ok(doc) = serde_json::from_slice::<Value>(&buf) else {
        return;
    };
    if !doc.is_object() {
        return;
    }
    let (m3d, refs) = parse_gltf_json_doc(&doc, "gltf");

    out.domain = AssetDomain::Spatial3d;
    out.subtype = AssetSubtype::MeshModel;
    out.card_grammar = CardGrammar::VisualCanvas;
    out.traits |= trait_bits::SCENE_3D;
    if m3d.has_animations {
        out.traits |= trait_bits::RIGGED_3D;
    }
    attach_refs(out, &refs);

    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    if m3d.triangles > 0 {
        dm.mesh_triangles = Some(m3d.triangles.min(i64::MAX as u64) as i64);
    }
    if m3d.materials > 0 {
        dm.mesh_materials = Some(m3d.materials as i64);
    }
    if m3d.pbr_slots_mask != 0 {
        dm.pbr_slots_mask |= m3d.pbr_slots_mask as i64;
    }
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!("gltf"));
    if doc.get("meshes").and_then(Value::as_array).is_some() {
        extra.insert("meshes".into(), json!(m3d.meshes));
    }
    if m3d.has_animations {
        extra.insert("hasAnimations".into(), json!(true));
    }
    if !refs.is_empty() {
        extra.insert("referencedRelPaths".into(), json!(refs));
    }
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

#[inline]
fn pbr_slot_bit_for_token(low: &str, allow_bare_color: bool) -> u16 {
    if low.contains("basecolor")
        || low.contains("base_color")
        || low.contains("albedo")
        || low.contains("diffuse")
        || (allow_bare_color && low.contains("color"))
    {
        1 << 0
    } else if low.contains("normal") || low.contains("bump") || low.contains("_nrm") {
        1 << 1
    } else if low.contains("rough") || low.contains("gloss") {
        1 << 2
    } else if low.contains("metal") {
        1 << 3
    } else if low.contains("occlusion") || low == "ao" || low.contains("_ao") || low.contains("ambient") {
        1 << 4
    } else if low.contains("displace") || low.contains("height") {
        1 << 5
    } else if low.contains("emiss") {
        1 << 6
    } else if low.contains("opac") || low.contains("alpha") || low.contains("transmis") {
        1 << 7
    } else {
        0
    }
}

/// Probe MaterialX (`.mtlx`) XML safely (XXE-immune via DOCTYPE stripping) to extract
/// PBR slot bitmask (`pbr_slots_mask`) and referenced relative texture paths.
pub(crate) fn probe_mtlx_bytes(bytes: &[u8], out: &mut MediaMetaProbeV3) {
    let slice = &bytes[..bytes.len().min(524_288)];
    let Ok(raw_xml) = std::str::from_utf8(slice) else {
        return;
    };
    let xml = strip_doctype_blocks(raw_xml);
    let mut mask: u16 = 0;
    let mut refs: Vec<String> = Vec::new();
    let mut mat_count = 0usize;

    for chunk in xml.split('<') {
        let Some(gt) = chunk.find('>') else { continue };
        let tag = chunk[..gt].trim();
        let low = tag.to_ascii_lowercase();
        if low.starts_with("surfacematerial ")
            || low.starts_with("standard_surface ")
            || low.starts_with("open_pbr_surface ")
        {
            mat_count += 1;
        }
        if let Some(val) = xml_attr_value(tag, "value") {
            let v_trim = val.trim();
            if v_trim.contains('.')
                && !v_trim.contains("://")
                && xml_attr_value(tag, "type")
                    .as_deref()
                    .is_some_and(|t| t.eq_ignore_ascii_case("filename"))
            {
                push_unique_ref(&mut refs, v_trim);
                mask |= pbr_slot_bit_for_token(&v_trim.to_ascii_lowercase(), true);
            }
        }
        if let Some(name) = xml_attr_value(tag, "name") {
            let has_binding = xml_attr_value(tag, "nodename").is_some()
                || xml_attr_value(tag, "interfacename").is_some()
                || xml_attr_value(tag, "output").is_some()
                || xml_attr_value(tag, "value").is_some();
            if has_binding {
                mask |= pbr_slot_bit_for_token(&name.trim().to_ascii_lowercase(), false);
            }
        }
    }

    out.domain = AssetDomain::Spatial3d;
    out.subtype = AssetSubtype::PbrMaterial;
    out.card_grammar = CardGrammar::VisualCanvas;
    out.traits |= trait_bits::PBR_MATERIAL;
    attach_refs(out, &refs);

    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    if mask != 0 {
        dm.pbr_slots_mask |= mask as i64;
    }
    if mat_count > 0 {
        dm.mesh_materials = Some(mat_count as i64);
    }
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!("mtlx"));
    if !refs.is_empty() {
        extra.insert("referencedRelPaths".into(), json!(refs));
    }
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

struct ObjStats {
    vertices: u64,
    tris: u64,
    objects: u32,
    usemtl_count: u32,
    unique_materials: usize,
    refs: Vec<String>,
}

fn parse_obj_reader<R: Read + Seek>(r: &mut R, max_bytes: u64) -> ObjStats {
    let mut vertices: u64 = 0;
    let mut tris: u64 = 0;
    let mut objects: u32 = 0;
    let mut usemtl_count: u32 = 0;
    let mut refs: Vec<String> = Vec::new();
    let mut materials: BTreeSet<String> = BTreeSet::new();

    if r.seek(SeekFrom::Start(0)).is_err() {
        return ObjStats {
            vertices: 0,
            tris: 0,
            objects: 0,
            usemtl_count: 0,
            unique_materials: 0,
            refs,
        };
    }

    let mut br = BufReader::with_capacity(64 * 1024, r.take(max_bytes));
    let mut line_buf: Vec<u8> = Vec::with_capacity(256);

    loop {
        line_buf.clear();
        let Ok(n) = br.read_until(b'\n', &mut line_buf) else {
            break;
        };
        if n == 0 {
            break;
        }
        let line = String::from_utf8_lossy(&line_buf);
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        if trimmed.starts_with("v ") || trimmed.starts_with("v\t") {
            vertices = vertices.saturating_add(1);
        } else if let Some(rest) = trimmed
            .strip_prefix("f ")
            .or_else(|| trimmed.strip_prefix("f\t"))
        {
            let body = rest.split('#').next().unwrap_or(rest);
            let verts = body.split_whitespace().count();
            if verts >= 3 {
                tris = tris.saturating_add((verts - 2) as u64);
            }
        } else if trimmed.starts_with("o ")
            || trimmed.starts_with("o\t")
            || trimmed.starts_with("g ")
            || trimmed.starts_with("g\t")
        {
            objects = objects.saturating_add(1);
        } else if let Some(rest) = trimmed
            .strip_prefix("mtllib ")
            .or_else(|| trimmed.strip_prefix("mtllib\t"))
        {
            let target = rest.split('#').next().unwrap_or(rest).trim();
            if !target.is_empty() {
                push_unique_ref(&mut refs, target);
            }
        } else if let Some(rest) = trimmed
            .strip_prefix("usemtl ")
            .or_else(|| trimmed.strip_prefix("usemtl\t"))
        {
            usemtl_count = usemtl_count.saturating_add(1);
            let mat = rest.split('#').next().unwrap_or(rest).trim();
            if !mat.is_empty() && materials.len() < 512 {
                materials.insert(mat.to_string());
            }
        }
    }

    ObjStats {
        vertices,
        tris,
        objects,
        usemtl_count,
        unique_materials: materials.len(),
        refs,
    }
}

pub(crate) fn probe_obj_reader<R: Read + Seek>(r: &mut R) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    let st = parse_obj_reader(r, MAX_OBJ_SCAN_BYTES);
    if st.tris > 0 || st.objects > 0 || st.vertices > 0 {
        out.model3d = Some(Model3dProbeMeta {
            format: "obj".to_string(),
            meshes: st.objects.max(1),
            triangles: st.tris,
            materials: st.unique_materials.max(st.usemtl_count as usize) as u32,
            has_animations: false,
            pbr_slots_mask: 0,
        });
    }
    out
}

/// Probe Wavefront `.obj` for vertex/triangle counts, materials, and `mtllib` references (streaming single pass up to 64 MiB).
pub(crate) fn probe_obj_v3<R: Read + Seek>(r: &mut R, out: &mut MediaMetaProbeV3) {
    let st = parse_obj_reader(r, MAX_OBJ_SCAN_BYTES);

    if (st.tris > 0 || st.objects > 0 || st.vertices > 0) && out.base.model3d.is_none() {
        out.base.model3d = Some(Model3dProbeMeta {
            format: "obj".to_string(),
            meshes: st.objects.max(1),
            triangles: st.tris,
            materials: st.unique_materials as u32,
            has_animations: false,
            pbr_slots_mask: 0,
        });
    }

    out.domain = AssetDomain::Spatial3d;
    out.subtype = AssetSubtype::MeshModel;
    out.card_grammar = CardGrammar::VisualCanvas;
    out.traits |= trait_bits::SCENE_3D;
    attach_refs(out, &st.refs);

    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    if st.tris > 0 {
        dm.mesh_triangles = Some(st.tris.min(i64::MAX as u64) as i64);
    }
    if st.unique_materials > 0 {
        dm.mesh_materials = Some(st.unique_materials as i64);
    }
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!("obj"));
    if st.vertices > 0 {
        extra.insert("vertices".into(), json!(st.vertices));
    }
    if !st.refs.is_empty() {
        extra.insert("referencedRelPaths".into(), json!(st.refs));
    }
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

/// Probe Wavefront `.mtl` for referenced texture maps (`map_Kd`, `map_bump`, `bump`, `disp`, etc.).
pub(crate) fn probe_mtl_v3<R: Read + Seek>(r: &mut R, out: &mut MediaMetaProbeV3) {
    let buf = read_bounded_prefix(r, 1024 * 1024);
    let text = String::from_utf8_lossy(&buf);
    let mut refs: Vec<String> = Vec::new();
    let mut mat_count = 0usize;

    for line in text.lines() {
        let trimmed = line.trim();
        if trimmed.is_empty() || trimmed.starts_with('#') {
            continue;
        }
        let mut parts = trimmed.split_whitespace();
        let Some(kw) = parts.next() else { continue };
        let kw_low = kw.to_ascii_lowercase();
        if kw_low == "newmtl" {
            mat_count += 1;
            continue;
        }
        if kw_low.starts_with("map_")
            || matches!(kw_low.as_str(), "bump" | "disp" | "decal" | "norm" | "refl")
        {
            if let Some(fname) = parts.last() {
                if !fname.starts_with('-') && fname.contains('.') {
                    push_unique_ref(&mut refs, fname);
                }
            }
        }
    }

    attach_refs(out, &refs);
    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    if mat_count > 0 {
        dm.mesh_materials = Some(mat_count as i64);
    }
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!("mtl"));
    if !refs.is_empty() {
        extra.insert("referencedRelPaths".into(), json!(refs));
    }
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

pub(crate) fn probe_stl_reader<R: Read + Seek>(r: &mut R, total: u64) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    if total < 12 || r.seek(SeekFrom::Start(0)).is_err() {
        return out;
    }
    // 1. Binary STL check (`84 + 50 * tri_cnt == total`)
    if total >= 84 {
        let mut hdr = [0u8; 84];
        if r.read_exact(&mut hdr).is_ok() {
            let tri_cnt = u32::from_le_bytes([hdr[80], hdr[81], hdr[82], hdr[83]]) as u64;
            if 84u64.saturating_add(tri_cnt.saturating_mul(50)) == total {
                out.model3d = Some(Model3dProbeMeta {
                    format: "stl".to_string(),
                    meshes: 1,
                    triangles: tri_cnt,
                    materials: 0,
                    has_animations: false,
                    pbr_slots_mask: 0,
                });
                return out;
            }
        }
    }
    // 2. ASCII STL streaming fallback (`solid <name>` ... `facet normal` / `endfacet` ... `endsolid`)
    if r.seek(SeekFrom::Start(0)).is_err() {
        return out;
    }
    let mut br = BufReader::with_capacity(64 * 1024, r.take(MAX_ASCII_STL_SCAN_BYTES));
    let mut line_buf: Vec<u8> = Vec::with_capacity(256);
    let mut saw_solid = false;
    let mut saw_endsolid = false;
    let mut facet_cnt: u64 = 0;
    let mut endfacet_cnt: u64 = 0;

    loop {
        line_buf.clear();
        let Ok(n) = br.read_until(b'\n', &mut line_buf) else {
            break;
        };
        if n == 0 {
            break;
        }
        if !saw_solid {
            if line_buf.contains(&0) {
                return out;
            }
            let raw = String::from_utf8_lossy(&line_buf);
            let trimmed = raw.trim_start_matches('\u{feff}').trim();
            if trimmed.is_empty() {
                continue;
            }
            let low = trimmed.to_ascii_lowercase();
            let valid_solid = low == "solid"
                || low.starts_with("solid ")
                || low.starts_with("solid\t");
            if !valid_solid {
                return out;
            }
            saw_solid = true;
            continue;
        }
        let raw = String::from_utf8_lossy(&line_buf);
        let trimmed = raw.trim();
        if trimmed.is_empty() {
            continue;
        }
        let low = trimmed.to_ascii_lowercase();
        if low.starts_with("facet normal") || low.starts_with("facet ") || low.starts_with("facet\t") {
            facet_cnt = facet_cnt.saturating_add(1);
        } else if low == "endfacet" || low.starts_with("endfacet ") || low.starts_with("endfacet\t") {
            endfacet_cnt = endfacet_cnt.saturating_add(1);
        } else if low == "endsolid" || low.starts_with("endsolid ") || low.starts_with("endsolid\t") {
            saw_endsolid = true;
        }
    }

    let tri_cnt = facet_cnt.max(endfacet_cnt);
    if saw_solid && (tri_cnt > 0 || saw_endsolid) {
        out.model3d = Some(Model3dProbeMeta {
            format: "stl".to_string(),
            meshes: 1,
            triangles: tri_cnt,
            materials: 0,
            has_animations: false,
            pbr_slots_mask: 0,
        });
    }
    out
}

struct UsdzSummary {
    usd_entries: u32,
    texture_count: u32,
    material_count: u32,
    entry_count: u32,
    pbr_slots_mask: u16,
    sample_entries: Vec<String>,
}

fn is_usdz_texture_ext(low: &str) -> bool {
    low.ends_with(".png")
        || low.ends_with(".jpg")
        || low.ends_with(".jpeg")
        || low.ends_with(".webp")
        || low.ends_with(".exr")
        || low.ends_with(".hdr")
        || low.ends_with(".ktx")
        || low.ends_with(".ktx2")
        || low.ends_with(".tif")
        || low.ends_with(".tiff")
        || low.ends_with(".bmp")
}

fn inspect_usdz_entries<R: Read + Seek>(r: &mut R) -> UsdzSummary {
    let mut sum = UsdzSummary {
        usd_entries: 0,
        texture_count: 0,
        material_count: 0,
        entry_count: 0,
        pbr_slots_mask: 0,
        sample_entries: Vec::new(),
    };
    let mut record_name = |name: &str| {
        sum.entry_count = sum.entry_count.saturating_add(1);
        if sum.sample_entries.len() < 64 {
            sum.sample_entries.push(name.to_string());
        }
        let low = name.to_ascii_lowercase();
        if low.ends_with(".usdc") || low.ends_with(".usda") || low.ends_with(".usd") {
            sum.usd_entries = sum.usd_entries.saturating_add(1);
        } else if low.ends_with(".mtlx") || low.ends_with(".mtl") {
            sum.material_count = sum.material_count.saturating_add(1);
        } else if is_usdz_texture_ext(&low) {
            sum.texture_count = sum.texture_count.saturating_add(1);
            sum.pbr_slots_mask |= pbr_slot_bit_for_token(&low, true);
        }
    };

    if let Ok(idx) = ZipArchiveIndex::from_reader(r) {
        for entry in idx.entries() {
            if !entry.is_dir {
                record_name(&entry.name);
            }
        }
        if sum.material_count == 0 && sum.texture_count > 0 {
            sum.material_count = 1;
        }
        return sum;
    }

    // Fallback for truncated/minimal local-header-only fixtures without a Central Directory.
    let buf = read_bounded_prefix(r, 65_536);
    let mut pos = 0usize;
    while pos + 30 <= buf.len() {
        if &buf[pos..pos + 4] != b"PK\x03\x04" {
            break;
        }
        let comp_sz =
            u32::from_le_bytes([buf[pos + 18], buf[pos + 19], buf[pos + 20], buf[pos + 21]]) as usize;
        let name_len = u16::from_le_bytes([buf[pos + 26], buf[pos + 27]]) as usize;
        let extra_len = u16::from_le_bytes([buf[pos + 28], buf[pos + 29]]) as usize;
        if pos + 30 + name_len <= buf.len() {
            let name = String::from_utf8_lossy(&buf[pos + 30..pos + 30 + name_len]);
            record_name(&name);
        }
        let step = 30usize
            .saturating_add(name_len)
            .saturating_add(extra_len)
            .saturating_add(comp_sz);
        if step < 30 {
            break;
        }
        pos = pos.saturating_add(step);
    }
    if sum.material_count == 0 && sum.texture_count > 0 {
        sum.material_count = 1;
    }
    sum
}

pub(crate) fn probe_usdz_reader<R: Read + Seek>(r: &mut R) -> MediaMetaProbe {
    let mut out = MediaMetaProbe::default();
    let sum = inspect_usdz_entries(r);
    out.model3d = Some(Model3dProbeMeta {
        format: "usdz".to_string(),
        meshes: sum.usd_entries.max(1),
        triangles: 0,
        materials: sum.material_count,
        has_animations: false,
        pbr_slots_mask: sum.pbr_slots_mask,
    });
    out
}

/// Enrich Schema v3 metadata for `.usdz` archives using the full ZIP Central Directory.
pub(crate) fn probe_usdz_v3<R: Read + Seek>(r: &mut R, out: &mut MediaMetaProbeV3) {
    let sum = inspect_usdz_entries(r);
    out.domain = AssetDomain::Spatial3d;
    out.subtype = AssetSubtype::MeshModel;
    out.card_grammar = CardGrammar::VisualCanvas;
    out.traits |= trait_bits::SCENE_3D;
    if sum.pbr_slots_mask != 0 {
        out.traits |= trait_bits::PBR_MATERIAL;
    }
    if let Some(ref mut m3d) = out.base.model3d {
        m3d.meshes = sum.usd_entries.max(1);
        m3d.materials = sum.material_count;
        m3d.pbr_slots_mask |= sum.pbr_slots_mask;
    } else {
        out.base.model3d = Some(Model3dProbeMeta {
            format: "usdz".to_string(),
            meshes: sum.usd_entries.max(1),
            triangles: 0,
            materials: sum.material_count,
            has_animations: false,
            pbr_slots_mask: sum.pbr_slots_mask,
        });
    }
    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    if sum.material_count > 0 {
        dm.mesh_materials = Some(sum.material_count as i64);
    }
    if sum.pbr_slots_mask != 0 {
        dm.pbr_slots_mask |= sum.pbr_slots_mask as i64;
    }
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!("usdz"));
    extra.insert("usdEntries".into(), json!(sum.usd_entries));
    extra.insert("textureCount".into(), json!(sum.texture_count));
    extra.insert("materialCount".into(), json!(sum.material_count));
    extra.insert("entryCount".into(), json!(sum.entry_count));
    if !sum.sample_entries.is_empty() {
        extra.insert("embeddedEntries".into(), json!(sum.sample_entries));
    }
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}
