//! Phase 4 D7/D8 XXE-immune XML scanner, EPUB, CBZ, OOXML, subtitles, code/prompt text, and generic ZIP probes.

use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::io::{Read, Seek};
use trove_store::{AssetDomainMetaRow, TextSegmentPayload};
use trove_types::{trait_bits, AssetDomain, AssetSubtype, CardGrammar};

use crate::zip_probe::{natural_cmp_ascii, ZipArchiveIndex, MAX_ZIP_META_BYTES};

use super::io::{
    decode_xml_entity, find_ascii_ci, merge_meta_json_fields, truncate_utf8_prefix,
    MAX_EXTRACTED_TEXT_BYTES,
};
use super::{EmbeddedPreviewLoc, MediaMetaProbeV3};

/// Pure-Rust O(N) DTD-stripping, XXE-immune XML/XHTML plain-text extractor.
/// Explicitly ignores `<!DOCTYPE ...>` (including internal `[...]` entity blocks), `<!ENTITY ...>`,
/// comments, processing instructions, `<script>`, and `<style>`. Never resolves external entities.
pub fn strip_xml_dtd_and_extract_text(xml: &str, max_bytes: usize) -> String {
    let bytes = xml.as_bytes();
    let len = bytes.len();
    let mut i = 0usize;
    let mut out = String::with_capacity(max_bytes.min(4096));
    let mut last_was_space = true;

    let push_space = |out: &mut String, last_was_space: &mut bool| {
        if !*last_was_space && out.len() < max_bytes {
            out.push(' ');
            *last_was_space = true;
        }
    };

    while i < len && out.len() < max_bytes {
        if bytes[i] == b'<' {
            // 1. XML comment `<!-- ... -->`
            if bytes[i..].starts_with(b"<!--") {
                if let Some(rel) = xml[i + 4..].find("-->") {
                    i = i + 4 + rel + 3;
                    continue;
                }
                break;
            }
            // 2. CDATA `<![CDATA[ ... ]]>`
            if bytes[i..].starts_with(b"<![CDATA[") {
                let start = i + 9;
                if let Some(rel) = xml[start..].find("]]>") {
                    for ch in xml[start..start + rel].chars() {
                        if out.len() >= max_bytes {
                            break;
                        }
                        if ch.is_whitespace() {
                            push_space(&mut out, &mut last_was_space);
                        } else {
                            out.push(ch);
                            last_was_space = false;
                        }
                    }
                    i = start + rel + 3;
                    continue;
                }
                break;
            }
            // 3. DOCTYPE / ENTITY / ATTLIST / ELEMENT — strip entire declaration (including `[...]`)!
            if bytes[i..].starts_with(b"<!") {
                let mut j = i + 2;
                let mut bracket_depth = 0usize;
                while j < len {
                    match bytes[j] {
                        b'[' => bracket_depth += 1,
                        b']' => bracket_depth = bracket_depth.saturating_sub(1),
                        b'>' if bracket_depth == 0 => {
                            j += 1;
                            break;
                        }
                        _ => {}
                    }
                    j += 1;
                }
                i = j;
                continue;
            }
            // 4. Processing instruction `<?...?>`
            if bytes[i..].starts_with(b"<?") {
                if let Some(rel) = xml[i + 2..].find("?>") {
                    i = i + 2 + rel + 2;
                    continue;
                }
                break;
            }
            // 5. Zero-alloc O(N) `<script>` / `<style>` skip blocks
            let after_lt = &bytes[i + 1..];
            if after_lt.len() >= 6
                && after_lt[..6].eq_ignore_ascii_case(b"script")
                && after_lt.get(6).is_none_or(|b| b.is_ascii_whitespace() || *b == b'>')
            {
                if let Some(end_abs) = find_ascii_ci(bytes, i + 7, b"</script>") {
                    i = end_abs + 9;
                    continue;
                }
            } else if after_lt.len() >= 5
                && after_lt[..5].eq_ignore_ascii_case(b"style")
                && after_lt.get(5).is_none_or(|b| b.is_ascii_whitespace() || *b == b'>')
            {
                if let Some(end_abs) = find_ascii_ci(bytes, i + 6, b"</style>") {
                    i = end_abs + 8;
                    continue;
                }
            }
            // 6. Regular tag `<...>`
            if let Some(gt) = xml[i..].find('>') {
                push_space(&mut out, &mut last_was_space);
                i += gt + 1;
                continue;
            }
            break;
        }

        // Decode standard XML predefined entities + numeric char refs ONLY (ZERO custom entity expansion)
        if bytes[i] == b'&' {
            let window = &bytes[i + 1..len.min(i + 16)];
            if let Some(rel) = window.iter().position(|&b| b == b';') {
                let semi_end = i + 1 + rel;
                if let Some(ent) = xml.get(i + 1..semi_end) {
                    if let Some(ch) = decode_xml_entity(ent) {
                        if ch.is_whitespace() {
                            push_space(&mut out, &mut last_was_space);
                        } else if out.len() + ch.len_utf8() <= max_bytes {
                            out.push(ch);
                            last_was_space = false;
                        }
                    }
                }
                i = semi_end + 1;
                continue;
            }
        }

        let Some(ch) = xml[i..].chars().next() else {
            break;
        };
        if ch.is_whitespace() {
            push_space(&mut out, &mut last_was_space);
        } else if out.len() + ch.len_utf8() <= max_bytes {
            out.push(ch);
            last_was_space = false;
        }
        i += ch.len_utf8();
    }

    out.trim().to_string()
}

pub(crate) fn strip_doctype_blocks(xml: &str) -> String {
    let mut out = String::with_capacity(xml.len());
    let bytes = xml.as_bytes();
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i..].starts_with(b"<!") && !bytes[i..].starts_with(b"<![CDATA[") {
            let mut j = i + 2;
            let mut depth = 0usize;
            while j < bytes.len() {
                match bytes[j] {
                    b'[' => depth += 1,
                    b']' => depth = depth.saturating_sub(1),
                    b'>' if depth == 0 => {
                        j += 1;
                        break;
                    }
                    _ => {}
                }
                j += 1;
            }
            i = j;
        } else if let Some(ch) = xml[i..].chars().next() {
            out.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }
    out
}

pub(crate) fn xml_attr_value(tag: &str, attr_name: &str) -> Option<String> {
    let low = tag.to_ascii_lowercase();
    let want = attr_name.to_ascii_lowercase();
    let mut pos = 0usize;
    while let Some(rel) = low[pos..].find(&want) {
        let start = pos + rel;
        let before_ok = start == 0
            || low.as_bytes()[start - 1].is_ascii_whitespace()
            || low.as_bytes()[start - 1] == b':';
        let after = start + want.len();
        if before_ok {
            let rest = &tag[after..];
            let trimmed = rest.trim_start();
            if let Some(after_eq) = trimmed.strip_prefix('=') {
                let val_start = after_eq.trim_start();
                if let Some(q) = val_start.bytes().next().filter(|&b| b == b'"' || b == b'\'') {
                    if let Some(end_q) = val_start[1..].find(q as char) {
                        return Some(val_start[1..1 + end_q].to_string());
                    }
                }
            }
        }
        pos = after;
    }
    None
}

fn xml_tag_text_first(xml: &str, tag_suffix: &str) -> Option<String> {
    let low = xml.to_ascii_lowercase();
    let want = tag_suffix.to_ascii_lowercase();
    let mut pos = 0usize;
    while let Some(rel) = low[pos..].find(&want) {
        let idx = pos + rel;
        let open_lt = low[..idx].rfind('<')?;
        let between = &low[open_lt + 1..idx];
        // Allow `<dc:title` or `<title` (reject `</title`)
        if !between.starts_with('/') && (between.is_empty() || between.ends_with(':')) {
            let after = idx + want.len();
            if matches!(low.as_bytes().get(after), Some(b'>' | b' ' | b'\t' | b'\r' | b'\n')) {
                let gt = low[after..].find('>')? + after;
                let body_start = gt + 1;
                let close_pat = format!("</{between}{want}>");
                if let Some(cend) = low[body_start..].find(&close_pat) {
                    let txt = strip_xml_dtd_and_extract_text(&xml[body_start..body_start + cend], 512);
                    if !txt.is_empty() {
                        return Some(txt);
                    }
                }
            }
        }
        pos = idx + want.len();
    }
    None
}

fn join_zip_rel(base_dir: &str, href: &str) -> Option<String> {
    let clean_href = href.split('#').next().unwrap_or(href).trim();
    if clean_href.is_empty() || clean_href.contains("://") {
        return None;
    }
    let joined = if base_dir.is_empty() || clean_href.starts_with('/') {
        clean_href.trim_start_matches('/').to_string()
    } else {
        format!("{base_dir}/{clean_href}")
    };
    let mut stack: Vec<&str> = Vec::new();
    for seg in joined.split('/') {
        match seg {
            "" | "." => {}
            ".." => {
                stack.pop()?;
            }
            other => stack.push(other),
        }
    }
    if stack.is_empty() { None } else { Some(stack.join("/")) }
}

/// Probe EPUB (`.epub`): validates `mimetype`/`META-INF/container.xml`, parses `content.opf`
/// with XXE-immune XML scanner (title/author/spine/cover `ZipEntry`) + extracts chapter text (`<= 256 KiB`).
pub(crate) fn probe_epub_zip<R: Read + Seek>(r: &mut R, out: &mut MediaMetaProbeV3) {
    let Ok(idx) = ZipArchiveIndex::from_reader(r) else {
        return;
    };
    let has_container = idx.find_ignore_case("META-INF/container.xml").is_some();
    let has_mimetype = idx.find_ignore_case("mimetype").is_some();
    if !has_container && !has_mimetype {
        return;
    }

    // Locate content.opf via META-INF/container.xml
    let mut opf_path: Option<String> = None;
    if let Some(c_entry) = idx.find_ignore_case("META-INF/container.xml").cloned() {
        if let Ok(cb) = idx.read_entry_from_reader(r, &c_entry, MAX_ZIP_META_BYTES) {
            let xml = strip_doctype_blocks(&String::from_utf8_lossy(&cb));
            for part in xml.split('<') {
                if part.to_ascii_lowercase().starts_with("rootfile") {
                    if let Some(fp) = xml_attr_value(part, "full-path") {
                        opf_path = Some(fp.trim_start_matches('/').to_string());
                        break;
                    }
                }
            }
        }
    }
    if opf_path.is_none() {
        opf_path = idx
            .entries()
            .iter()
            .find(|e| !e.is_dir && e.name.to_ascii_lowercase().ends_with(".opf"))
            .map(|e| e.name.clone());
    }

    let mut title: Option<String> = None;
    let mut author: Option<String> = None;
    let mut language: Option<String> = None;
    let mut cover_entry: Option<(String, String, u64)> = None;
    let mut spine_paths: Vec<String> = Vec::new();

    if let Some(ref opf_rel) = opf_path {
        let opf_dir = opf_rel.rsplit_once('/').map(|(d, _)| d).unwrap_or("");
        if let Some(opf_ent) = idx.find_ignore_case(opf_rel).cloned() {
            if let Ok(ob) = idx.read_entry_from_reader(r, &opf_ent, MAX_ZIP_META_BYTES) {
                let opf_xml = strip_doctype_blocks(&String::from_utf8_lossy(&ob));
                title = xml_tag_text_first(&opf_xml, "title");
                author = xml_tag_text_first(&opf_xml, "creator");
                language = xml_tag_text_first(&opf_xml, "language");

                let mut manifest: BTreeMap<String, (String, String)> = BTreeMap::new();
                let mut cover_id: Option<String> = None;
                let mut cover_href_direct: Option<(String, String)> = None;

                for chunk in opf_xml.split('<') {
                    let Some(gt) = chunk.find('>') else {
                        continue;
                    };
                    let tag = &chunk[..gt];
                    let tag_low = tag.trim_start().to_ascii_lowercase();
                    if tag_low.starts_with("meta ") || tag_low.starts_with("meta\t") {
                        if xml_attr_value(tag, "name")
                            .as_deref()
                            .is_some_and(|n| n.eq_ignore_ascii_case("cover"))
                        {
                            if let Some(cid) = xml_attr_value(tag, "content") {
                                cover_id = Some(cid);
                            }
                        }
                    } else if tag_low.starts_with("item ") || tag_low.starts_with("item\t") {
                        if let (Some(id), Some(href)) = (xml_attr_value(tag, "id"), xml_attr_value(tag, "href")) {
                            let mt = xml_attr_value(tag, "media-type").unwrap_or_default();
                            if let Some(resolved) = join_zip_rel(opf_dir, &href) {
                                if xml_attr_value(tag, "properties")
                                    .as_deref()
                                    .is_some_and(|p| p.split_whitespace().any(|w| w.eq_ignore_ascii_case("cover-image")))
                                {
                                    cover_href_direct = Some((resolved.clone(), mt.clone()));
                                }
                                manifest.insert(id, (resolved, mt));
                            }
                        }
                    } else if tag_low.starts_with("itemref ") || tag_low.starts_with("itemref\t") {
                        if let Some(idref) = xml_attr_value(tag, "idref") {
                            if let Some((path, _)) = manifest.get(&idref) {
                                spine_paths.push(path.clone());
                            }
                        }
                    }
                }

                let cover_cand = cover_href_direct
                    .or_else(|| cover_id.as_deref().and_then(|cid| manifest.get(cid).cloned()))
                    .or_else(|| {
                        manifest
                            .values()
                            .find(|(p, mt)| {
                                mt.starts_with("image/") && p.to_ascii_lowercase().contains("cover")
                            })
                            .cloned()
                    });
                if let Some((cpath, mt)) = cover_cand {
                    if let Some(cent) = idx.find_ignore_case(&cpath) {
                        let mime = if mt.starts_with("image/") {
                            mt
                        } else if cpath.to_ascii_lowercase().ends_with(".png") {
                            "image/png".to_string()
                        } else {
                            "image/jpeg".to_string()
                        };
                        cover_entry = Some((cent.name.clone(), mime, cent.uncompressed_size));
                    }
                }
            }
        }
    }

    // Extract bounded chapter text (<= 256 KiB) from spine documents
    let mut combined = String::new();
    for sp in spine_paths.iter().take(64) {
        if combined.len() >= MAX_EXTRACTED_TEXT_BYTES {
            break;
        }
        let Some(ent) = idx.find_ignore_case(sp).cloned() else {
            continue;
        };
        if let Ok(bytes) = idx.read_entry_from_reader(r, &ent, MAX_ZIP_META_BYTES) {
            let remain = MAX_EXTRACTED_TEXT_BYTES.saturating_sub(combined.len());
            let txt = strip_xml_dtd_and_extract_text(&String::from_utf8_lossy(&bytes), remain);
            if !txt.is_empty() {
                if !combined.is_empty() {
                    combined.push('\n');
                }
                combined.push_str(&txt);
            }
        }
    }

    out.domain = AssetDomain::TextCode;
    out.subtype = AssetSubtype::EbookComic;
    out.card_grammar = CardGrammar::VisualCanvas;
    out.traits |= trait_bits::EBOOK_SPREAD | trait_bits::READABLE_TEXT;
    if let Some((entry, mime, sz)) = cover_entry {
        out.embedded_preview = Some(EmbeddedPreviewLoc::ZipEntry {
            entry,
            mime: Some(mime),
            uncompressed_size: Some(sz),
        });
    }
    if !combined.is_empty() {
        out.extracted_text = Some(truncate_utf8_prefix(&combined, MAX_EXTRACTED_TEXT_BYTES));
        out.text_source_kind = Some("doc_page".to_string());
    }

    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    if !spine_paths.is_empty() {
        dm.page_count = Some(spine_paths.len() as i64);
    }
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!("epub"));
    if let Some(t) = title {
        extra.insert("title".into(), json!(t));
    }
    if let Some(a) = author {
        extra.insert("author".into(), json!(a));
    }
    if let Some(l) = language {
        extra.insert("language".into(), json!(l));
    }
    extra.insert("chapters".into(), json!(spine_paths.len()));
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

/// Probe Comic Book ZIP (`.cbz`): verifies image ratio >= 70%, natural-sorts pages, sets `page_count` & cover `ZipEntry`.
pub(crate) fn probe_cbz_zip<R: Read + Seek>(r: &mut R, out: &mut MediaMetaProbeV3) {
    let Ok(idx) = ZipArchiveIndex::from_reader(r) else {
        return;
    };
    let mut total_files = 0usize;
    let mut pages: Vec<(String, u64)> = Vec::new();
    for e in idx.entries() {
        if e.is_dir {
            continue;
        }
        let low = e.name.to_ascii_lowercase();
        if low.starts_with("__macosx/") || low.ends_with(".ds_store") {
            continue;
        }
        total_files += 1;
        let ext = low.rsplit_once('.').map(|(_, x)| x).unwrap_or("");
        if matches!(ext, "jpg" | "jpeg" | "png" | "webp" | "gif" | "avif" | "bmp" | "tif" | "tiff") {
            pages.push((e.name.clone(), e.uncompressed_size));
        }
    }
    if pages.is_empty() || total_files == 0 || (pages.len() * 100) / total_files < 70 {
        return;
    }
    pages.sort_by(|a, b| natural_cmp_ascii(&a.0, &b.0));

    let page_count = pages.len();
    if let Some((first, sz)) = pages.first() {
        let mime = match first.rsplit_once('.').map(|(_, x)| x.to_ascii_lowercase()).as_deref() {
            Some("png") => "image/png",
            Some("webp") => "image/webp",
            Some("gif") => "image/gif",
            _ => "image/jpeg",
        };
        out.embedded_preview = Some(EmbeddedPreviewLoc::ZipEntry {
            entry: first.clone(),
            mime: Some(mime.to_string()),
            uncompressed_size: Some(*sz),
        });
    }

    out.domain = AssetDomain::TextCode;
    out.subtype = AssetSubtype::EbookComic;
    out.card_grammar = CardGrammar::VisualCanvas;
    out.traits |= trait_bits::EBOOK_SPREAD;

    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    dm.page_count = Some(page_count as i64);
    let sample_pages: Vec<String> = pages.into_iter().take(64).map(|(n, _)| n).collect();
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!("cbz"));
    extra.insert("pageCount".into(), json!(page_count));
    extra.insert("pages".into(), json!(sample_pages));
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

/// Probe Office Open XML (`.docx`/`.xlsx`/`.pptx`): extracts `docProps/thumbnail.jpeg` + XXE-immune body text (`<= 256 KiB`).
pub(crate) fn probe_ooxml_zip<R: Read + Seek>(
    r: &mut R,
    ext_low: &str,
    out: &mut MediaMetaProbeV3,
) {
    let Ok(idx) = ZipArchiveIndex::from_reader(r) else {
        return;
    };
    if let Some(thumb) = idx
        .find_ignore_case("docProps/thumbnail.jpeg")
        .or_else(|| idx.find_ignore_case("docProps/thumbnail.jpg"))
        .or_else(|| idx.find_ignore_case("docProps/thumbnail.png"))
        .cloned()
    {
        let mime = if thumb.name.to_ascii_lowercase().ends_with(".png") {
            "image/png"
        } else {
            "image/jpeg"
        };
        out.embedded_preview = Some(EmbeddedPreviewLoc::ZipEntry {
            entry: thumb.name,
            mime: Some(mime.to_string()),
            uncompressed_size: Some(thumb.uncompressed_size),
        });
    }

    let mut page_count: Option<i64> = None;
    let mut combined = String::new();

    match ext_low {
        "docx" => {
            if let Some(doc_ent) = idx.find_ignore_case("word/document.xml").cloned() {
                if let Ok(b) = idx.read_entry_from_reader(r, &doc_ent, MAX_ZIP_META_BYTES) {
                    combined = strip_xml_dtd_and_extract_text(&String::from_utf8_lossy(&b), MAX_EXTRACTED_TEXT_BYTES);
                }
            }
            if let Some(app_ent) = idx.find_ignore_case("docProps/app.xml").cloned() {
                if let Ok(b) = idx.read_entry_from_reader(r, &app_ent, 262_144) {
                    let xml = strip_doctype_blocks(&String::from_utf8_lossy(&b));
                    page_count = xml_tag_text_first(&xml, "pages").and_then(|s| s.parse::<i64>().ok());
                }
            }
        }
        "xlsx" => {
            let sheets = idx
                .entries()
                .iter()
                .filter(|e| {
                    let l = e.name.to_ascii_lowercase();
                    !e.is_dir && l.starts_with("xl/worksheets/sheet") && l.ends_with(".xml")
                })
                .count();
            if sheets > 0 {
                page_count = Some(sheets as i64);
            }
            if let Some(ss_ent) = idx.find_ignore_case("xl/sharedStrings.xml").cloned() {
                if let Ok(b) = idx.read_entry_from_reader(r, &ss_ent, MAX_ZIP_META_BYTES) {
                    combined = strip_xml_dtd_and_extract_text(&String::from_utf8_lossy(&b), MAX_EXTRACTED_TEXT_BYTES);
                }
            }
        }
        "pptx" => {
            let mut slides: Vec<_> = idx
                .entries()
                .iter()
                .filter(|e| {
                    let l = e.name.to_ascii_lowercase();
                    !e.is_dir && l.starts_with("ppt/slides/slide") && l.ends_with(".xml")
                })
                .cloned()
                .collect();
            slides.sort_by(|a, b| natural_cmp_ascii(&a.name, &b.name));
            if !slides.is_empty() {
                page_count = Some(slides.len() as i64);
            }
            for sl in slides.iter().take(128) {
                if combined.len() >= MAX_EXTRACTED_TEXT_BYTES {
                    break;
                }
                if let Ok(b) = idx.read_entry_from_reader(r, sl, MAX_ZIP_META_BYTES) {
                    let remain = MAX_EXTRACTED_TEXT_BYTES.saturating_sub(combined.len());
                    let txt = strip_xml_dtd_and_extract_text(&String::from_utf8_lossy(&b), remain);
                    if !txt.is_empty() {
                        if !combined.is_empty() {
                            combined.push('\n');
                        }
                        combined.push_str(&txt);
                    }
                }
            }
        }
        _ => {}
    }

    out.domain = AssetDomain::TextCode;
    out.subtype = AssetSubtype::DocumentPdf;
    out.traits |= trait_bits::READABLE_TEXT;
    if !combined.is_empty() {
        out.extracted_text = Some(truncate_utf8_prefix(&combined, MAX_EXTRACTED_TEXT_BYTES));
        out.text_source_kind = Some("doc_page".to_string());
    }
    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    if let Some(pc) = page_count.filter(|&n| n > 0) {
        dm.page_count = Some(pc);
    }
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!(ext_low));
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

fn parse_subtitle_timestamp(raw: &str) -> Option<f64> {
    let s = raw.trim().split_whitespace().next()?.replace(',', ".");
    let parts: Vec<&str> = s.split(':').collect();
    let v = match parts.len() {
        3 => {
            let h: f64 = parts[0].parse().ok()?;
            let m: f64 = parts[1].parse().ok()?;
            let sec: f64 = parts[2].parse().ok()?;
            if !h.is_finite() || !m.is_finite() || !sec.is_finite() {
                return None;
            }
            h * 3600.0 + m * 60.0 + sec
        }
        2 => {
            let m: f64 = parts[0].parse().ok()?;
            let sec: f64 = parts[1].parse().ok()?;
            if !m.is_finite() || !sec.is_finite() {
                return None;
            }
            m * 60.0 + sec
        }
        _ => return None,
    };
    if v.is_finite() && v >= 0.0 {
        Some(v)
    } else {
        None
    }
}

fn strip_ass_override_tags(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut in_brace = false;
    let chars: Vec<char> = raw.chars().collect();
    let mut i = 0usize;
    while i < chars.len() {
        match chars[i] {
            '{' => in_brace = true,
            '}' => in_brace = false,
            '\\' if !in_brace && i + 1 < chars.len() && matches!(chars[i + 1], 'N' | 'n' | 'h') => {
                out.push(' ');
                i += 1;
            }
            c if !in_brace => out.push(c),
            _ => {}
        }
        i += 1;
    }
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

fn strip_inline_subtitle_tags(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut in_tag = false;
    for ch in raw.chars() {
        match ch {
            '<' => in_tag = true,
            '>' => in_tag = false,
            c if !in_tag => out.push(c),
            _ => {}
        }
    }
    let decoded = out
        .replace("&amp;", "&")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&#39;", "'")
        .replace("&nbsp;", " ");
    decoded.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// Probe timed subtitle files (`.srt`, `.vtt`, `.ass`/`.ssa`) into structured `text_segments(subtitle, ts_start_sec, ts_end_sec)`.
pub(crate) fn probe_subtitle_bytes(bytes: &[u8], ext_low: &str, out: &mut MediaMetaProbeV3) {
    let slice = &bytes[..bytes.len().min(MAX_EXTRACTED_TEXT_BYTES * 2)];
    let text = String::from_utf8_lossy(slice);
    let clean = text.trim_start_matches('\u{feff}');
    let mut segments: Vec<TextSegmentPayload> = Vec::new();
    let mut max_end: f64 = 0.0;
    let mut combined = String::new();

    if matches!(ext_low, "ass" | "ssa") {
        for line in clean.lines() {
            let trimmed = line.trim();
            if let Some(rest) = trimmed
                .strip_prefix("Dialogue:")
                .or_else(|| trimmed.strip_prefix("dialogue:"))
            {
                // Format: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text
                let mut fields = rest.splitn(10, ',');
                let _layer = fields.next();
                let start = fields.next().and_then(parse_subtitle_timestamp);
                let end = fields.next().and_then(parse_subtitle_timestamp);
                for _ in 0..6 {
                    let _ = fields.next();
                }
                if let (Some(ts0), Some(ts1), Some(raw_txt)) = (start, end, fields.next()) {
                    let body = strip_ass_override_tags(raw_txt);
                    if !body.is_empty() {
                        if ts1 > max_end {
                            max_end = ts1;
                        }
                        if combined.len() + body.len() + 1 <= MAX_EXTRACTED_TEXT_BYTES {
                            if !combined.is_empty() {
                                combined.push('\n');
                            }
                            combined.push_str(&body);
                        }
                        segments.push(TextSegmentPayload {
                            source_kind: "subtitle".to_string(),
                            chunk_index: segments.len() as i64,
                            text: body,
                            ts_start_sec: Some(ts0),
                            ts_end_sec: Some(ts1),
                            lang: None,
                        });
                        if segments.len() >= 2000 {
                            break;
                        }
                    }
                }
            }
        }
    } else {
        // SRT / WebVTT cue blocks
        let lines: Vec<&str> = clean.lines().collect();
        let mut idx = 0usize;
        while idx < lines.len() && segments.len() < 2000 {
            let line = lines[idx].trim();
            if let Some((left, right)) = line.split_once("-->") {
                if let (Some(ts0), Some(ts1)) = (parse_subtitle_timestamp(left), parse_subtitle_timestamp(right)) {
                    idx += 1;
                    let mut cue_lines = Vec::new();
                    while idx < lines.len() {
                        let cl = lines[idx].trim();
                        if cl.is_empty() {
                            break;
                        }
                        cue_lines.push(cl);
                        idx += 1;
                    }
                    let joined = cue_lines.join(" ");
                    let body = truncate_utf8_prefix(&strip_inline_subtitle_tags(&joined), 2048);
                    if !body.is_empty() {
                        if ts1 > max_end {
                            max_end = ts1;
                        }
                        if combined.len() + body.len() + 1 <= MAX_EXTRACTED_TEXT_BYTES {
                            if !combined.is_empty() {
                                combined.push('\n');
                            }
                            combined.push_str(&body);
                        }
                        segments.push(TextSegmentPayload {
                            source_kind: "subtitle".to_string(),
                            chunk_index: segments.len() as i64,
                            text: body,
                            ts_start_sec: Some(ts0),
                            ts_end_sec: Some(ts1),
                            lang: None,
                        });
                    }
                    continue;
                }
            }
            idx += 1;
        }
    }

    if segments.is_empty() {
        return;
    }
    out.domain = AssetDomain::TextCode;
    out.subtype = AssetSubtype::MarkdownNote;
    out.card_grammar = CardGrammar::TypoText;
    out.traits |= trait_bits::TIMED_SUBTITLE | trait_bits::READABLE_TEXT;
    if max_end > 0.0 && out.duration_sec.is_none() {
        out.duration_sec = Some(max_end);
    }
    let cue_count = segments.len();
    out.text_segments = segments;
    out.extracted_text = Some(combined);
    out.text_source_kind = Some("subtitle".to_string());

    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    let mut extra = serde_json::Map::new();
    extra.insert("format".into(), json!(ext_low));
    extra.insert("cueCount".into(), json!(cue_count));
    dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
}

/// Map a code/markup/shader file extension to its canonical `code_lang`.
pub fn detect_code_lang_from_ext(ext_low: &str) -> Option<&'static str> {
    match ext_low {
        "rs" => Some("rust"),
        "swift" => Some("swift"),
        "py" | "pyi" => Some("python"),
        "js" | "mjs" | "cjs" => Some("javascript"),
        "ts" | "mts" | "cts" => Some("typescript"),
        "tsx" => Some("tsx"),
        "jsx" => Some("jsx"),
        "css" => Some("css"),
        "scss" | "sass" => Some("scss"),
        "less" => Some("less"),
        "html" | "htm" | "xhtml" => Some("html"),
        "xml" | "plist" => Some("xml"),
        "sql" => Some("sql"),
        "sh" | "bash" | "zsh" => Some("shell"),
        "yaml" | "yml" => Some("yaml"),
        "toml" => Some("toml"),
        "c" | "h" => Some("c"),
        "cpp" | "cc" | "cxx" | "hpp" | "hh" => Some("cpp"),
        "m" | "mm" => Some("objc"),
        "metal" => Some("metal"),
        "glsl" | "vert" | "frag" | "comp" => Some("glsl"),
        "wgsl" => Some("wgsl"),
        "hlsl" => Some("hlsl"),
        "go" => Some("go"),
        "java" => Some("java"),
        "kt" | "kts" => Some("kotlin"),
        "rb" => Some("ruby"),
        "php" => Some("php"),
        "lua" => Some("lua"),
        "zig" => Some("zig"),
        "md" | "markdown" => Some("markdown"),
        "txt" | "prompt" => Some("text"),
        "ini" | "conf" | "cfg" => Some("ini"),
        _ => None,
    }
}

fn has_prompt_template_vars(text: &str) -> bool {
    let mut rest = text;
    while let Some(s) = rest.find("{{") {
        let after = &rest[s + 2..];
        if let Some(e) = after.find("}}") {
            let inner = after[..e].trim();
            // Support both `{{var}}` and `{{var:default}}` with Unicode/CJK variable names (aligned with Swift PromptTemplateEngine)
            let var_name = inner.split_once(':').map(|(k, _)| k.trim()).unwrap_or(inner);
            if !var_name.is_empty()
                && var_name.chars().count() <= 48
                && var_name
                    .chars()
                    .all(|c| c.is_alphanumeric() || matches!(c, '_' | '-' | '.' | ' '))
            {
                return true;
            }
            rest = &after[e + 2..];
        } else {
            break;
        }
    }
    false
}

/// Probe code, shader, markdown/prompt, or HTML archive text content (`<= 256 KiB`).
pub(crate) fn probe_code_or_text_bytes(bytes: &[u8], ext_low: &str, out: &mut MediaMetaProbeV3) {
    let Some(lang) = detect_code_lang_from_ext(ext_low) else {
        return;
    };
    let slice = &bytes[..bytes.len().min(MAX_EXTRACTED_TEXT_BYTES)];
    let Ok(text) = std::str::from_utf8(slice) else {
        return;
    };
    let trimmed = text.trim_start_matches('\u{feff}');
    if trimmed.trim().is_empty() {
        return;
    }

    if matches!(lang, "html") {
        out.domain = AssetDomain::WebArchive;
        out.subtype = AssetSubtype::WebArchive;
        out.traits |= trait_bits::SANDBOX_ACTIVE | trait_bits::READABLE_TEXT;
        let plain = strip_xml_dtd_and_extract_text(trimmed, MAX_EXTRACTED_TEXT_BYTES);
        if !plain.is_empty() {
            out.extracted_text = Some(plain);
            out.text_source_kind = Some("web_text".to_string());
        }
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.code_lang = Some("html".to_string());
        return;
    }

    if matches!(lang, "metal" | "glsl" | "wgsl" | "hlsl") {
        out.domain = AssetDomain::CreativeAi;
        out.subtype = AssetSubtype::ShaderCode;
        out.card_grammar = CardGrammar::CodeSnippet;
        out.traits |= trait_bits::SHADER_LIVE | trait_bits::CODE_SNIPPET | trait_bits::READABLE_TEXT;
        out.extracted_text = Some(truncate_utf8_prefix(trimmed, MAX_EXTRACTED_TEXT_BYTES));
        out.text_source_kind = Some("code".to_string());
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.code_lang = Some(lang.to_string());
        return;
    }

    if matches!(lang, "markdown" | "text") {
        out.domain = AssetDomain::TextCode;
        let is_prompt = ext_low == "prompt" || has_prompt_template_vars(trimmed);
        out.subtype = if is_prompt {
            AssetSubtype::PromptTemplate
        } else {
            AssetSubtype::MarkdownNote
        };
        out.card_grammar = CardGrammar::TypoText;
        out.traits |= trait_bits::READABLE_TEXT;
        if is_prompt {
            out.traits |= trait_bits::PROMPT_TEMPLATE;
        }
        out.extracted_text = Some(truncate_utf8_prefix(trimmed, MAX_EXTRACTED_TEXT_BYTES));
        out.text_source_kind = Some("body".to_string());
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        dm.code_lang = Some(lang.to_string());
        return;
    }

    out.domain = AssetDomain::TextCode;
    out.subtype = AssetSubtype::CodeSnippet;
    out.card_grammar = CardGrammar::CodeSnippet;
    out.traits |= trait_bits::CODE_SNIPPET | trait_bits::READABLE_TEXT;
    out.extracted_text = Some(truncate_utf8_prefix(trimmed, MAX_EXTRACTED_TEXT_BYTES));
    out.text_source_kind = Some("code".to_string());
    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    dm.code_lang = Some(lang.to_string());
}

/// Probe generic `.zip` archive via Central Directory scan (`ArchiveProbeMeta`, 500-node tree cap,
/// embedded `preview.*`/`cover.*` detection, Android APK / iOS IPA downgrade exclusion).
pub(crate) fn probe_generic_zip_archive<R: Read + Seek>(r: &mut R, out: &mut MediaMetaProbeV3) {
    let Ok(idx) = ZipArchiveIndex::from_reader(r) else {
        return;
    };
    let summary = idx.build_archive_probe_meta(500);

    out.domain = AssetDomain::WebArchive;
    out.subtype = AssetSubtype::ArchivePackage;

    if summary.is_app_package {
        // Downgrade/exclude mobile app packages (AndroidManifest.xml / Payload/*.app)
        out.traits &= !trait_bits::ARCHIVE_INSPECTABLE;
        out.card_grammar = CardGrammar::VisualCanvas;
        let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
        let mut extra = serde_json::Map::new();
        extra.insert("format".into(), json!("app_package"));
        extra.insert("isAppPackage".into(), json!(true));
        extra.insert("entryCount".into(), json!(summary.entry_count));
        dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
        return;
    }

    out.card_grammar = CardGrammar::ArchiveContainer;
    out.traits |= trait_bits::ARCHIVE_INSPECTABLE;

    if let Some(ref prev_name) = summary.preview_entry {
        if let Some(ent) = idx.find(prev_name) {
            let mime = match prev_name.rsplit_once('.').map(|(_, x)| x.to_ascii_lowercase()).as_deref() {
                Some("png") => "image/png",
                Some("webp") => "image/webp",
                _ => "image/jpeg",
            };
            out.embedded_preview = Some(EmbeddedPreviewLoc::ZipEntry {
                entry: ent.name.clone(),
                mime: Some(mime.to_string()),
                uncompressed_size: Some(ent.uncompressed_size),
            });
        }
    }

    // Index entry names into `asset_text_content(archive_names)` for instant archive search
    let names_text: String = summary
        .tree_entries
        .iter()
        .filter(|n| !n.is_dir)
        .map(|n| n.path.as_str())
        .collect::<Vec<_>>()
        .join("\n");
    if !names_text.is_empty() {
        out.extracted_text = Some(truncate_utf8_prefix(&names_text, MAX_EXTRACTED_TEXT_BYTES));
        out.text_source_kind = Some("archive_names".to_string());
    }

    let dm = out.domain_meta.get_or_insert_with(AssetDomainMetaRow::default);
    if let Ok(Value::Object(map)) = serde_json::to_value(&summary) {
        let mut extra = map;
        extra.insert("format".into(), json!("zip_archive"));
        dm.meta_json = merge_meta_json_fields(dm.meta_json.take(), extra);
    }
}
