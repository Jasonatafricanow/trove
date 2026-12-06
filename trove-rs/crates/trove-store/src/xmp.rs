//! Pure-Rust zero-dependency XMP Sidecar (M4) reader & atomic writer
//! (`xmp_mode = 'off' | 'read' | 'readwrite'`).
//!
//! Maps Lightroom / Adobe Bridge / Darktable compatible fields:
//! - `xmp:Rating` (0–5)
//! - `dc:subject` (`rdf:Bag` tags)
//! - `dc:description` (`rdf:Alt` annotation)
//!
//! When updating an existing `.xmp` file, all other namespace declarations,
//! attributes, and element blocks (e.g. `crs:*`, `exif:*`, `photoshop:*`,
//! `lr:*`) are preserved intact, and the updated file is written atomically.

use serde::{Deserialize, Serialize};
use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

use crate::{write_atomic_bytes, StoreResult};

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum XmpMode {
    #[default]
    Off,
    Read,
    ReadWrite,
}

impl XmpMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::Off => "off",
            Self::Read => "read",
            Self::ReadWrite => "readwrite",
        }
    }

    pub fn parse(s: &str) -> Option<Self> {
        match s.trim().to_ascii_lowercase().as_str() {
            "off" | "" => Some(Self::Off),
            "read" => Some(Self::Read),
            "readwrite" | "read_write" | "rw" => Some(Self::ReadWrite),
            _ => None,
        }
    }
}

/// Lightroom / Adobe Bridge / Capture One / Darktable compatible XMP 2.0 fields.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct XmpSidecarData {
    #[serde(default)]
    pub rating: Option<u8>,
    #[serde(default)]
    pub subjects: Vec<String>,
    #[serde(default)]
    pub description: Option<String>,
    /// `xmp:Label` color label string (e.g. "Red", "Green", "Select").
    #[serde(default)]
    pub label: Option<String>,
    /// Pick / Reject triage flag (`0=none`, `1=pick`, `2=reject`; maps `xmpDM:good`, `lr:pick`, `xmp:Rating=-1`).
    #[serde(default)]
    pub triage: Option<u8>,
    /// `lr:hierarchicalSubject` paths (e.g. `"Nature|Landscape|Alps"`), mapped to `tag_parents`.
    #[serde(default)]
    pub hierarchical_subjects: Vec<String>,
    /// `dc:title` (`rdf:Alt` x-default title).
    #[serde(default)]
    pub title: Option<String>,
    /// `true` when the source XMP explicitly contained a `dc:subject` element (enables exact tag diff sync).
    #[serde(default)]
    pub has_subjects_block: bool,
}

impl XmpSidecarData {
    pub fn is_empty(&self) -> bool {
        self.rating.is_none()
            && self.subjects.is_empty()
            && self.description.as_deref().is_none_or(|d| d.is_empty())
            && self.label.as_deref().is_none_or(|l| l.is_empty())
            && self.triage.is_none()
            && self.hierarchical_subjects.is_empty()
            && self.title.as_deref().is_none_or(|t| t.is_empty())
    }
}

/// Standard sidecar path `<stem>.xmp` adjacent to `asset_path` (Adobe Lightroom / Camera Raw).
pub fn sidecar_path_for(asset_path: &Path) -> PathBuf {
    asset_path.with_extension("xmp")
}

/// Alternate sidecar path `<file>.xmp` adjacent to `asset_path` (Darktable / DigiKam).
pub fn full_sidecar_path_for(asset_path: &Path) -> PathBuf {
    let mut os = asset_path.as_os_str().to_os_string();
    os.push(".xmp");
    PathBuf::from(os)
}

/// All candidate sidecar paths adjacent to `asset_path`: `<stem>.xmp`, `<file>.xmp`,
/// and uppercase `.XMP` variants.
fn sidecar_candidates_for(asset_path: &Path) -> [PathBuf; 4] {
    let stem_xmp = sidecar_path_for(asset_path);
    let full_xmp = full_sidecar_path_for(asset_path);
    let stem_upper = asset_path.with_extension("XMP");
    let mut full_upper = asset_path.as_os_str().to_os_string();
    full_upper.push(".XMP");
    [stem_xmp, full_xmp, stem_upper, PathBuf::from(full_upper)]
}

/// Find an existing `.xmp` sidecar adjacent to `asset_path`, checking `<stem>.xmp`,
/// `<file>.xmp`, and uppercase `.XMP` variants.
pub fn find_existing_sidecar(asset_path: &Path) -> Option<PathBuf> {
    sidecar_candidates_for(asset_path)
        .into_iter()
        .find(|p| p.is_file())
}

/// Choose the target sidecar path for writing: updates an existing `<stem>.xmp` or
/// `<file>.xmp` in-place, otherwise defaults to standard `<stem>.xmp`.
pub fn target_sidecar_path_for_write(asset_path: &Path) -> PathBuf {
    find_existing_sidecar(asset_path).unwrap_or_else(|| sidecar_path_for(asset_path))
}

/// Read and parse an XMP file from disk. Returns `Ok(None)` if the file does not exist
/// or is cloud-evicted (`SF_DATALESS` or `.icloud` placeholder) so passive reads never trigger iCloud downloads.
pub fn read_xmp_file(xmp_path: &Path) -> StoreResult<Option<XmpSidecarData>> {
    if crate::is_cloud_evicted_path(xmp_path) || !xmp_path.is_file() {
        return Ok(None);
    }
    let raw = fs::read_to_string(xmp_path)?;
    Ok(Some(parse_xmp_str(&raw)))
}

/// Return the modification time in nanoseconds of an existing sidecar file, or `0` if absent.
pub fn sidecar_mtime_ns_for_asset(asset_path: &Path) -> (Option<PathBuf>, i64) {
    let Some(path) = find_existing_sidecar(asset_path) else {
        return (None, 0);
    };
    let mtime_ns = fs::metadata(&path)
        .ok()
        .and_then(|md| md.modified().ok())
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .map(|d| d.as_nanos().min(i64::MAX as u128) as i64)
        .unwrap_or(0);
    (Some(path), mtime_ns)
}

/// Locate and parse an existing `.xmp` sidecar for `asset_path`.
/// Skips cloud-evicted (`SF_DATALESS` or `.icloud` placeholder) sidecars without triggering download.
pub fn read_sidecar_for_asset(asset_path: &Path) -> StoreResult<Option<(PathBuf, XmpSidecarData)>> {
    let Some(path) = find_existing_sidecar(asset_path) else {
        return Ok(None);
    };
    if crate::is_cloud_evicted_path(&path) {
        return Ok(None);
    }
    let raw = fs::read_to_string(&path)?;
    Ok(Some((path, parse_xmp_str(&raw))))
}

/// Atomically write or merge `data` into the asset's `.xmp` sidecar, preserving any
/// unrelated XMP namespace declarations, attributes, and element blocks.
///
/// Refuses to overwrite an unhydrated/cloud-evicted existing `.xmp` sidecar (`WouldBlock`)
/// so third-party Lightroom/Capture One/IPTC namespaces are never silently wiped.
pub fn write_sidecar_for_asset(asset_path: &Path, data: &XmpSidecarData) -> StoreResult<PathBuf> {
    for cand in sidecar_candidates_for(asset_path) {
        if crate::is_cloud_evicted_path(&cand) {
            return Err(crate::StoreError::Io(std::io::Error::new(
                std::io::ErrorKind::WouldBlock,
                format!(
                    "existing XMP sidecar is cloud-evicted (dataless); hydrate before writing to preserve namespaces: {}",
                    cand.display()
                ),
            )));
        }
    }
    let target = target_sidecar_path_for_write(asset_path);
    let existing = fs::read_to_string(&target).ok();
    let xml = merge_or_build_xmp_xml(existing.as_deref(), data);
    write_atomic_bytes(&target, xml.as_bytes())?;
    Ok(target)
}

/// Escape text/attribute payload for XML.
pub fn xml_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&apos;"),
            _ => out.push(ch),
        }
    }
    out
}

/// Unescape standard XML entities (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`, `&#NN;`, `&#xHH;`).
fn xml_unescape(s: &str) -> String {
    if !s.contains('&') {
        return s.to_string();
    }
    let bytes = s.as_bytes();
    let mut out = String::with_capacity(s.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'&' {
            if let Some(rel_semi) = s[i..].find(';') {
                let entity = &s[i + 1..i + rel_semi];
                let decoded: Option<char> = match entity {
                    "amp" => Some('&'),
                    "lt" => Some('<'),
                    "gt" => Some('>'),
                    "quot" => Some('"'),
                    "apos" => Some('\''),
                    _ if entity.starts_with("#x") || entity.starts_with("#X") => {
                        u32::from_str_radix(&entity[2..], 16).ok().and_then(char::from_u32)
                    }
                    _ if entity.starts_with('#') => {
                        entity[1..].parse::<u32>().ok().and_then(char::from_u32)
                    }
                    _ => None,
                };
                if let Some(ch) = decoded {
                    out.push(ch);
                    i += rel_semi + 1;
                    continue;
                }
            }
        }
        let ch = s[i..].chars().next().unwrap();
        out.push(ch);
        i += ch.len_utf8();
    }
    out
}

/// Locate the byte span `(open_start, open_end, is_self_closing)` of an XML opening tag `<tag ...>`.
fn find_open_tag(xml: &str, tag_name: &str, from: usize) -> Option<(usize, usize, bool)> {
    let needle = format!("<{tag_name}");
    let mut search = from;
    while let Some(rel) = xml[search..].find(&needle) {
        let start = search + rel;
        let after_name = start + needle.len();
        let next_b = xml.as_bytes().get(after_name).copied();
        let boundary_ok = matches!(
            next_b,
            Some(b' ' | b'\t' | b'\r' | b'\n' | b'>' | b'/')
        );
        if !boundary_ok {
            search = after_name;
            continue;
        }
        // Scan forward to matching `>` while skipping quoted attribute strings.
        let mut idx = after_name;
        let b = xml.as_bytes();
        let mut quote: Option<u8> = None;
        while idx < b.len() {
            let c = b[idx];
            if let Some(q) = quote {
                if c == q {
                    quote = None;
                }
            } else if c == b'"' || c == b'\'' {
                quote = Some(c);
            } else if c == b'>' {
                let mut prev = idx;
                while prev > after_name && b[prev - 1].is_ascii_whitespace() {
                    prev -= 1;
                }
                let self_closing = prev > after_name && b[prev - 1] == b'/';
                return Some((start, idx + 1, self_closing));
            }
            idx += 1;
        }
        return None;
    }
    None
}

/// Find the full outer byte span `(elem_start, elem_end)` and inner slice `(inner_start, inner_end)`
/// of an XML element `<tag ...>...</tag>` (or self-closing `<tag .../>`, where inner is empty).
fn find_element_span(xml: &str, tag_name: &str, from: usize) -> Option<(usize, usize, usize, usize)> {
    let (open_start, open_end, self_closing) = find_open_tag(xml, tag_name, from)?;
    if self_closing {
        return Some((open_start, open_end, open_end, open_end));
    }
    let close_pat = format!("</{tag_name}>");
    let rel_close = xml[open_end..].find(&close_pat)?;
    let close_start = open_end + rel_close;
    let close_end = close_start + close_pat.len();
    Some((open_start, close_end, open_end, close_start))
}

/// Find an attribute `attr_name="..."` or `attr_name='...'` within a tag slice, returning
/// `(attr_start, attr_end, value_start, value_end)` relative to `tag_slice`.
fn find_attr_span(tag_slice: &str, attr_name: &str) -> Option<(usize, usize, usize, usize)> {
    let b = tag_slice.as_bytes();
    let name_b = attr_name.as_bytes();
    let mut i = 0;
    let mut in_quote: Option<u8> = None;
    while i < b.len() {
        let c = b[i];
        if let Some(q) = in_quote {
            if c == q {
                in_quote = None;
            }
            i += 1;
            continue;
        }
        if c == b'"' || c == b'\'' {
            in_quote = Some(c);
            i += 1;
            continue;
        }
        if b[i..].starts_with(name_b) {
            let prev_ok = i == 0 || b[i - 1].is_ascii_whitespace();
            let mut j = i + name_b.len();
            if prev_ok {
                while j < b.len() && b[j].is_ascii_whitespace() {
                    j += 1;
                }
                if j < b.len() && b[j] == b'=' {
                    j += 1;
                    while j < b.len() && b[j].is_ascii_whitespace() {
                        j += 1;
                    }
                    if j < b.len() && (b[j] == b'"' || b[j] == b'\'') {
                        let q = b[j];
                        let val_start = j + 1;
                        let mut k = val_start;
                        while k < b.len() && b[k] != q {
                            k += 1;
                        }
                        if k < b.len() {
                            return Some((i, k + 1, val_start, k));
                        }
                    }
                }
            }
        }
        i += 1;
    }
    None
}

/// Extract all `<rdf:li ...>TEXT</rdf:li>` entries from an XML fragment, returning `(attrs, unescaped_text)`.
fn extract_rdf_list_items(fragment: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let mut pos = 0;
    while let Some((open_s, open_e, self_closing)) = find_open_tag(fragment, "rdf:li", pos) {
        if self_closing {
            pos = open_e;
            continue;
        }
        let Some(rel_close) = fragment[open_e..].find("</rdf:li>") else {
            break;
        };
        let close_s = open_e + rel_close;
        let attrs = fragment[open_s..open_e].to_string();
        let raw_text = &fragment[open_e..close_s];
        out.push((attrs, xml_unescape(raw_text)));
        pos = close_s + "</rdf:li>".len();
    }
    out
}

fn parse_rating_and_reject(raw: &str) -> (Option<u8>, Option<u8>) {
    let Ok(v) = raw.trim().parse::<i64>() else {
        return (None, None);
    };
    if v == -1 {
        // Adobe Bridge / XMP standard: Rating = -1 denotes Rejected!
        return (Some(0), Some(2));
    }
    if v <= 0 {
        (Some(0), None)
    } else {
        (Some(v.min(5) as u8), None)
    }
}

fn parse_triage_attr(raw: &str) -> Option<u8> {
    match raw.trim().to_ascii_lowercase().as_str() {
        "true" | "1" | "pick" | "picked" | "flag" | "flagged" => Some(1),
        "false" | "-1" | "2" | "reject" | "rejected" => Some(2),
        "0" | "none" | "unflagged" => Some(0),
        _ => None,
    }
}

fn extract_alt_text(frag: &str) -> Option<String> {
    let items = extract_rdf_list_items(frag);
    if !items.is_empty() {
        let chosen = items
            .iter()
            .find(|(attrs, _)| {
                find_attr_span(attrs, "xml:lang")
                    .is_some_and(|(_, _, vs, ve)| attrs[vs..ve].eq_ignore_ascii_case("x-default"))
            })
            .or_else(|| items.first());
        return chosen.map(|(_, txt)| txt.clone());
    }
    let plain = xml_unescape(frag.trim());
    if !plain.is_empty() {
        Some(plain)
    } else {
        None
    }
}

/// Parse an XMP 2.0 XML document across ALL `<rdf:Description>` blocks (Capture One / ExifTool /
/// Lightroom / Adobe Bridge / Photo Mechanic compatible).
pub fn parse_xmp_str(xml: &str) -> XmpSidecarData {
    let mut out = XmpSidecarData::default();
    let mut seen_subjects = HashSet::new();
    let mut seen_hier = HashSet::new();

    // 1. Iterate EVERY `<rdf:Description ...>` opening tag in the document.
    let mut search_pos = 0usize;
    while let Some((desc_s, desc_e, _)) = find_open_tag(xml, "rdf:Description", search_pos) {
        let open_tag = &xml[desc_s..desc_e];
        if out.rating.is_none() {
            if let Some((_, _, vs, ve)) = find_attr_span(open_tag, "xmp:Rating") {
                let (r, rej) = parse_rating_and_reject(&xml_unescape(&open_tag[vs..ve]));
                if r.is_some() {
                    out.rating = r;
                }
                if rej.is_some() && out.triage.is_none() {
                    out.triage = rej;
                }
            }
        }
        if out.label.is_none() {
            if let Some((_, _, vs, ve)) = find_attr_span(open_tag, "xmp:Label") {
                let lbl = xml_unescape(&open_tag[vs..ve]).trim().to_string();
                if !lbl.is_empty() {
                    out.label = Some(lbl);
                }
            }
        }
        if out.triage.is_none() {
            for attr_name in ["xmpDM:good", "lr:pick", "xmp:Pick", "trove:Triage"] {
                if let Some((_, _, vs, ve)) = find_attr_span(open_tag, attr_name) {
                    if let Some(tr) = parse_triage_attr(&xml_unescape(&open_tag[vs..ve])) {
                        out.triage = Some(tr);
                        break;
                    }
                }
            }
        }
        if out.description.is_none() {
            if let Some((_, _, vs, ve)) = find_attr_span(open_tag, "dc:description") {
                let desc = xml_unescape(&open_tag[vs..ve]);
                if !desc.is_empty() {
                    out.description = Some(desc);
                }
            }
        }
        if out.title.is_none() {
            if let Some((_, _, vs, ve)) = find_attr_span(open_tag, "dc:title") {
                let title = xml_unescape(&open_tag[vs..ve]).trim().to_string();
                if !title.is_empty() {
                    out.title = Some(title);
                }
            }
        }
        search_pos = desc_e;
    }

    // 2. Element-form scalar fallbacks across the full document.
    if out.rating.is_none() {
        let mut p = 0;
        while let Some((_, end, is, ie)) = find_element_span(xml, "xmp:Rating", p) {
            let (r, rej) = parse_rating_and_reject(&xml_unescape(&xml[is..ie]));
            if r.is_some() {
                out.rating = r;
            }
            if rej.is_some() && out.triage.is_none() {
                out.triage = rej;
            }
            if out.rating.is_some() {
                break;
            }
            p = end;
        }
    }
    if out.label.is_none() {
        if let Some((_, _, is, ie)) = find_element_span(xml, "xmp:Label", 0) {
            let lbl = xml_unescape(&xml[is..ie]).trim().to_string();
            if !lbl.is_empty() {
                out.label = Some(lbl);
            }
        }
    }
    if out.triage.is_none() {
        for tag in ["xmpDM:good", "lr:pick", "xmp:Pick", "trove:Triage"] {
            if let Some((_, _, is, ie)) = find_element_span(xml, tag, 0) {
                if let Some(tr) = parse_triage_attr(&xml_unescape(&xml[is..ie])) {
                    out.triage = Some(tr);
                    break;
                }
            }
        }
    }

    // 3. Collect ALL `<dc:subject>` blocks across multiple `<rdf:Description>` sections.
    let mut p = 0;
    while let Some((_, end, is, ie)) = find_element_span(xml, "dc:subject", p) {
        out.has_subjects_block = true;
        let frag = &xml[is..ie];
        for (_, text) in extract_rdf_list_items(frag) {
            let clean = text.trim();
            if !clean.is_empty() && seen_subjects.insert(clean.to_lowercase()) {
                out.subjects.push(clean.to_string());
            }
        }
        p = end;
    }

    // 4. Collect ALL `<lr:hierarchicalSubject>` blocks (`Parent|Child|Leaf`).
    let mut hp = 0;
    while let Some((_, end, is, ie)) = find_element_span(xml, "lr:hierarchicalSubject", hp) {
        let frag = &xml[is..ie];
        for (_, text) in extract_rdf_list_items(frag) {
            let clean = text.trim();
            if !clean.is_empty() && seen_hier.insert(clean.to_lowercase()) {
                out.hierarchical_subjects.push(clean.to_string());
            }
        }
        hp = end;
    }

    // 5. `<dc:description>` -> `rdf:Alt` (prefer `xml:lang="x-default"`).
    let mut dp = 0;
    while let Some((_, end, is, ie)) = find_element_span(xml, "dc:description", dp) {
        if let Some(txt) = extract_alt_text(&xml[is..ie]) {
            out.description = Some(txt);
            break;
        }
        dp = end;
    }

    // 6. `<dc:title>` -> `rdf:Alt`.
    let mut tp = 0;
    while let Some((_, end, is, ie)) = find_element_span(xml, "dc:title", tp) {
        if let Some(txt) = extract_alt_text(&xml[is..ie]) {
            let clean = txt.trim().to_string();
            if !clean.is_empty() {
                out.title = Some(clean);
                break;
            }
        }
        tp = end;
    }

    out
}

fn render_dc_subject_block(subjects: &[String]) -> Option<String> {
    let mut clean: Vec<&str> = Vec::new();
    let mut seen = HashSet::new();
    for s in subjects {
        let t = s.trim();
        if !t.is_empty() && seen.insert(t.to_lowercase()) {
            clean.push(t);
        }
    }
    if clean.is_empty() {
        return None;
    }
    let mut out = String::from("   <dc:subject>\n    <rdf:Bag>\n");
    for tag in clean {
        out.push_str("     <rdf:li>");
        out.push_str(&xml_escape(tag));
        out.push_str("</rdf:li>\n");
    }
    out.push_str("    </rdf:Bag>\n   </dc:subject>");
    Some(out)
}

fn render_lr_hierarchical_block(paths: &[String]) -> Option<String> {
    let mut clean: Vec<&str> = Vec::new();
    let mut seen = HashSet::new();
    for s in paths {
        let t = s.trim();
        if !t.is_empty() && seen.insert(t.to_lowercase()) {
            clean.push(t);
        }
    }
    if clean.is_empty() {
        return None;
    }
    let mut out = String::from("   <lr:hierarchicalSubject>\n    <rdf:Bag>\n");
    for path in clean {
        out.push_str("     <rdf:li>");
        out.push_str(&xml_escape(path));
        out.push_str("</rdf:li>\n");
    }
    out.push_str("    </rdf:Bag>\n   </lr:hierarchicalSubject>");
    Some(out)
}

fn render_dc_alt_block(tag_name: &str, text: Option<&str>) -> Option<String> {
    let val = text.filter(|d| !d.is_empty())?;
    Some(format!(
        "   <{tag_name}>\n    <rdf:Alt>\n     <rdf:li xml:lang=\"x-default\">{}</rdf:li>\n    </rdf:Alt>\n   </{tag_name}>",
        xml_escape(val)
    ))
}

fn render_dc_description_block(description: Option<&str>) -> Option<String> {
    render_dc_alt_block("dc:description", description)
}

fn render_dc_title_block(title: Option<&str>) -> Option<String> {
    render_dc_alt_block("dc:title", title)
}

fn remove_element_block(xml: &mut String, tag_name: &str) {
    while let Some((s, e, _, _)) = find_element_span(xml, tag_name, 0) {
        let mut del_s = s;
        // Trim leading indentation spaces/tabs on the same line
        while del_s > 0 && matches!(xml.as_bytes()[del_s - 1], b' ' | b'\t') {
            del_s -= 1;
        }
        let mut del_e = e;
        if xml.as_bytes().get(del_e) == Some(&b'\r') {
            del_e += 1;
        }
        if xml.as_bytes().get(del_e) == Some(&b'\n') {
            del_e += 1;
        }
        xml.replace_range(del_s..del_e, "");
    }
}

fn patch_attr(open_tag: &mut String, self_closing: bool, name: &str, value: Option<&str>) {
    if let Some(val) = value {
        let escaped = xml_escape(val);
        if let Some((_, _, vs, ve)) = find_attr_span(open_tag, name) {
            open_tag.replace_range(vs..ve, &escaped);
        } else {
            let insert_at = if self_closing {
                open_tag.rfind('/').unwrap_or(open_tag.len() - 1)
            } else {
                open_tag.len() - 1
            };
            open_tag.insert_str(insert_at, &format!(" {name}=\"{escaped}\""));
        }
    } else if let Some((a_s, a_e, _, _)) = find_attr_span(open_tag, name) {
        let mut trim_s = a_s;
        while trim_s > 0 && open_tag.as_bytes()[trim_s - 1].is_ascii_whitespace() {
            trim_s -= 1;
        }
        open_tag.replace_range(trim_s..a_e, "");
    }
}

/// Build a fresh standard XMP 2.0 document or merge `data` into an existing XMP XML document
/// while preserving multi-`<rdf:Description>` structure, unrelated namespaces, attributes, and
/// element blocks.
pub fn merge_or_build_xmp_xml(existing: Option<&str>, data: &XmpSidecarData) -> String {
    // Adobe Bridge / Lightroom / Capture One standard: Rejected (`triage == 2`, without a positive
    // star override) is canonically written as `xmp:Rating="-1"` alongside `xmpDM:good="false"`.
    let rating_attr_val: Option<String> = if data.triage == Some(2) && data.rating.unwrap_or(0) == 0
    {
        Some("-1".to_string())
    } else {
        data.rating.map(|r| r.min(5).to_string())
    };
    let label_attr_val = data
        .label
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    let triage_attr_val = match data.triage {
        Some(1) => Some("true"),
        Some(2) => Some("false"),
        _ => None,
    };
    let subject_block = render_dc_subject_block(&data.subjects);
    let hier_block = render_lr_hierarchical_block(&data.hierarchical_subjects);
    let desc_block = render_dc_description_block(data.description.as_deref());
    let title_block = render_dc_title_block(data.title.as_deref());

    if let Some(src) = existing {
        if find_open_tag(src, "rdf:Description", 0).is_some() {
            let mut xml = src.to_string();

            // 1. Remove any element-form blocks that we re-emit canonically (including all legacy
            //    triage aliases so stale values never resurrect on subsequent reads).
            for tag in [
                "xmp:Rating",
                "xmpDM:good",
                "lr:pick",
                "xmp:Pick",
                "trove:Triage",
                "dc:subject",
                "dc:description",
                "dc:title",
                "lr:hierarchicalSubject",
            ] {
                remove_element_block(&mut xml, tag);
            }
            // Only replace existing <xmp:Label> element when caller explicitly supplies a label;
            // when `data.label` is `None`, preserve the user's Lightroom/Bridge color label untouched.
            if label_attr_val.is_some() {
                remove_element_block(&mut xml, "xmp:Label");
            }

            // 2. Clean conflicting managed attributes from ALL subsequent `<rdf:Description>`
            //    blocks (blocks 1..N) while preserving all blocks and their unrelated namespaces,
            //    attributes (`crs:*`, `exif:*`, `photoshop:*`, `captureone:*`, etc.), and children.
            if let Some((_, first_desc_e, _)) = find_open_tag(&xml, "rdf:Description", 0) {
                let mut scan_pos = first_desc_e;
                while let Some((d_s, d_e, d_self_closing)) =
                    find_open_tag(&xml, "rdf:Description", scan_pos)
                {
                    let mut tag = xml[d_s..d_e].to_string();
                    for stale_attr in [
                        "dc:description",
                        "dc:title",
                        "xmp:Rating",
                        "xmpDM:good",
                        "lr:pick",
                        "xmp:Pick",
                        "trove:Triage",
                    ] {
                        patch_attr(&mut tag, d_self_closing, stale_attr, None);
                    }
                    if label_attr_val.is_some() {
                        patch_attr(&mut tag, d_self_closing, "xmp:Label", None);
                    }
                    let next_pos = d_s + tag.len();
                    xml.replace_range(d_s..d_e, &tag);
                    scan_pos = next_pos;
                }
            }

            // 3. Patch first `<rdf:Description ...>` opening tag attributes and insert canonical blocks.
            if let Some((desc_s, desc_e, self_closing)) = find_open_tag(&xml, "rdf:Description", 0) {
                let mut open_tag = xml[desc_s..desc_e].to_string();

                for stale_attr in [
                    "dc:description",
                    "dc:title",
                    "lr:pick",
                    "xmp:Pick",
                    "trove:Triage",
                ] {
                    patch_attr(&mut open_tag, self_closing, stale_attr, None);
                }
                patch_attr(&mut open_tag, self_closing, "xmp:Rating", rating_attr_val.as_deref());
                if label_attr_val.is_some() {
                    patch_attr(&mut open_tag, self_closing, "xmp:Label", label_attr_val);
                }
                patch_attr(&mut open_tag, self_closing, "xmpDM:good", triage_attr_val);

                // Ensure required xmlns declarations exist in scope (either on this tag or on an
                // enclosing ancestor like `<rdf:RDF>`, NOT merely on a sibling `<rdf:Description>`).
                let ancestor_prefix = xml[..desc_s].to_string();
                let ensure_ns = |tag: &mut String, ns_attr: &str, uri: &str| {
                    if find_attr_span(tag, ns_attr).is_none() && !ancestor_prefix.contains(ns_attr) {
                        let at = if tag.ends_with("/>") {
                            tag.len() - 2
                        } else {
                            tag.len() - 1
                        };
                        tag.insert_str(at, &format!(" {ns_attr}=\"{uri}\""));
                    }
                };
                if rating_attr_val.is_some() || label_attr_val.is_some() {
                    ensure_ns(&mut open_tag, "xmlns:xmp", "http://ns.adobe.com/xap/1.0/");
                }
                if triage_attr_val.is_some() {
                    ensure_ns(
                        &mut open_tag,
                        "xmlns:xmpDM",
                        "http://ns.adobe.com/xmp/1.0/DynamicMedia/",
                    );
                }
                if subject_block.is_some() || desc_block.is_some() || title_block.is_some() {
                    ensure_ns(
                        &mut open_tag,
                        "xmlns:dc",
                        "http://purl.org/dc/elements/1.1/",
                    );
                }
                if hier_block.is_some() {
                    ensure_ns(
                        &mut open_tag,
                        "xmlns:lr",
                        "http://ns.adobe.com/lightroom/1.0/",
                    );
                }

                let mut child_blocks = String::new();
                for blk in [&title_block, &subject_block, &hier_block, &desc_block] {
                    if let Some(b) = blk {
                        child_blocks.push_str(b);
                        child_blocks.push('\n');
                    }
                }

                if self_closing {
                    if child_blocks.is_empty() {
                        xml.replace_range(desc_s..desc_e, &open_tag);
                    } else {
                        let slash_pos = open_tag.rfind('/').unwrap_or(open_tag.len() - 1);
                        let trimmed_open = open_tag[..slash_pos].trim_end();
                        let expanded = format!(
                            "{trimmed_open}>\n{child_blocks}  </rdf:Description>"
                        );
                        xml.replace_range(desc_s..desc_e, &expanded);
                    }
                } else {
                    let after_open = desc_s + open_tag.len();
                    xml.replace_range(desc_s..desc_e, &open_tag);
                    if !child_blocks.is_empty() {
                        if let Some(rel_close) = xml[after_open..].find("</rdf:Description>") {
                            let close_pos = after_open + rel_close;
                            let needs_nl = close_pos > 0 && xml.as_bytes()[close_pos - 1] != b'\n';
                            let mut ins = String::new();
                            if needs_nl {
                                ins.push('\n');
                            }
                            ins.push_str(&child_blocks);
                            xml.insert_str(close_pos, &ins);
                        }
                    }
                }
                return xml;
            }
        }
    }

    // Build brand-new canonical Adobe XMP 2.0 packet
    let mut out = String::with_capacity(512);
    out.push_str("<?xpacket begin=\"\u{feff}\" id=\"W5M0MpCehiHzreSzNTczkc9d\"?>\n");
    out.push_str("<x:xmpmeta xmlns:x=\"adobe:ns:meta/\" x:xmptk=\"Trove\">\n");
    out.push_str(" <rdf:RDF xmlns:rdf=\"http://www.w3.org/1999/02/22-rdf-syntax-ns#\">\n");
    out.push_str("  <rdf:Description rdf:about=\"\"\n");
    out.push_str("    xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\"\n");
    out.push_str("    xmlns:dc=\"http://purl.org/dc/elements/1.1/\"");
    if triage_attr_val.is_some() {
        out.push_str("\n    xmlns:xmpDM=\"http://ns.adobe.com/xmp/1.0/DynamicMedia/\"");
    }
    if hier_block.is_some() {
        out.push_str("\n    xmlns:lr=\"http://ns.adobe.com/lightroom/1.0/\"");
    }
    if let Some(ref rv) = rating_attr_val {
        out.push_str(&format!("\n    xmp:Rating=\"{rv}\""));
    }
    if let Some(lbl) = label_attr_val {
        out.push_str(&format!("\n    xmp:Label=\"{}\"", xml_escape(lbl)));
    }
    if let Some(tv) = triage_attr_val {
        out.push_str(&format!("\n    xmpDM:good=\"{tv}\""));
    }
    let has_children =
        title_block.is_some() || subject_block.is_some() || hier_block.is_some() || desc_block.is_some();
    if !has_children {
        out.push_str("/>\n");
    } else {
        out.push_str(">\n");
        for blk in [&title_block, &subject_block, &hier_block, &desc_block] {
            if let Some(b) = blk {
                out.push_str(b);
                out.push('\n');
            }
        }
        out.push_str("  </rdf:Description>\n");
    }
    out.push_str(" </rdf:RDF>\n");
    out.push_str("</x:xmpmeta>\n");
    out.push_str("<?xpacket end=\"w\"?>\n");
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    #[test]
    fn xmp_roundtrip_and_preserves_other_namespaces() {
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).unwrap().as_nanos();
        let dir = std::env::temp_dir().join(format!("trove_xmp_test_{}_{nanos}", std::process::id()));
        fs::create_dir_all(&dir).unwrap();
        let img = dir.join("DSC_0001.jpg");
        fs::write(&img, b"JPG").unwrap();

        // 1. Fresh atomic write with XMP 2.0 fields
        let d1 = XmpSidecarData {
            rating: Some(4),
            subjects: vec!["设计".into(), "UI & UX".into(), "Hero <2026>".into()],
            description: Some("Client \"hero\" note & check".into()),
            label: Some("Green".into()),
            triage: Some(1),
            hierarchical_subjects: vec!["Design|UI & UX".into()],
            title: Some("Hero Banner".into()),
            has_subjects_block: true,
        };
        let written = write_sidecar_for_asset(&img, &d1).unwrap();
        assert_eq!(written, dir.join("DSC_0001.xmp"));
        let raw1 = fs::read_to_string(&written).unwrap();
        assert!(raw1.contains("xmp:Rating=\"4\""));
        assert!(raw1.contains("xmp:Label=\"Green\""));
        assert!(raw1.contains("xmpDM:good=\"true\""));
        assert!(raw1.contains("dc:title"));
        assert!(raw1.contains("lr:hierarchicalSubject"));
        assert!(raw1.contains("dc:subject"));
        assert!(raw1.contains("dc:description"));

        let (_, parsed1) = read_sidecar_for_asset(&img).unwrap().unwrap();
        assert_eq!(parsed1, d1);

        // 2. Existing Lightroom/CameraRaw XMP with crs:*, photoshop:*, exif:* namespaces preserved on update
        let lr_xmp = r#"<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about=""
    xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/"
    xmlns:photoshop="http://ns.adobe.com/photoshop/1.0/"
    xmlns:xmp="http://ns.adobe.com/xap/1.0/"
    crs:Exposure2012="+0.50"
    photoshop:ColorMode="3"
    xmp:Rating="2">
   <crs:ToneCurvePV2012>
    <rdf:Seq>
     <rdf:li>0, 0</rdf:li>
     <rdf:li>255, 255</rdf:li>
    </rdf:Seq>
   </crs:ToneCurvePV2012>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>
<?xpacket end="w"?>"#;
        fs::write(&written, lr_xmp).unwrap();

        let d2 = XmpSidecarData {
            rating: Some(5),
            subjects: vec!["portrait".into(), "select".into()],
            description: Some("Approved print".into()),
            has_subjects_block: true,
            ..Default::default()
        };
        write_sidecar_for_asset(&img, &d2).unwrap();
        let raw2 = fs::read_to_string(&written).unwrap();
        assert!(raw2.contains("crs:Exposure2012=\"+0.50\""), "must preserve crs attr");
        assert!(raw2.contains("photoshop:ColorMode=\"3\""), "must preserve photoshop attr");
        assert!(raw2.contains("<crs:ToneCurvePV2012>"), "must preserve crs element block");
        assert!(raw2.contains("xmp:Rating=\"5\""));

        let (_, parsed2) = read_sidecar_for_asset(&img).unwrap().unwrap();
        assert_eq!(parsed2, d2);

        // 3. Multi-block <rdf:Description> (Capture One / ExifTool style) + Rating=-1 (Reject)
        let multi_desc = r#"<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Rating="-1"/>
  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmp:Label="Red"/>
  <rdf:Description rdf:about="" xmlns:dc="http://purl.org/dc/elements/1.1/">
   <dc:title><rdf:Alt><rdf:li xml:lang="x-default">Sunset Raw</rdf:li></rdf:Alt></dc:title>
   <dc:subject><rdf:Bag><rdf:li>sunset</rdf:li></rdf:Bag></dc:subject>
  </rdf:Description>
  <rdf:Description rdf:about="" xmlns:lr="http://ns.adobe.com/lightroom/1.0/">
   <lr:hierarchicalSubject><rdf:Bag><rdf:li>Nature|Sky|Sunset</rdf:li></rdf:Bag></lr:hierarchicalSubject>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>"#;
        let parsed_multi = parse_xmp_str(multi_desc);
        assert_eq!(parsed_multi.rating, Some(0));
        assert_eq!(parsed_multi.triage, Some(2));
        assert_eq!(parsed_multi.label.as_deref(), Some("Red"));
        assert_eq!(parsed_multi.title.as_deref(), Some("Sunset Raw"));
        assert_eq!(parsed_multi.subjects, vec!["sunset"]);
        assert_eq!(parsed_multi.hierarchical_subjects, vec!["Nature|Sky|Sunset"]);

        // 4. Supports <file>.xmp convention (e.g. photo.png.xmp)
        let img2 = dir.join("shot.png");
        fs::write(&img2, b"PNG").unwrap();
        let alt_xmp = dir.join("shot.png.xmp");
        fs::write(
            &alt_xmp,
            r#"<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"><rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/"><xmp:Rating>3</xmp:Rating></rdf:Description></rdf:RDF></x:xmpmeta>"#,
        )
        .unwrap();
        let (found_p, parsed3) = read_sidecar_for_asset(&img2).unwrap().unwrap();
        assert_eq!(found_p, alt_xmp);
        assert_eq!(parsed3.rating, Some(3));
        let written2 = write_sidecar_for_asset(
            &img2,
            &XmpSidecarData {
                rating: Some(5),
                subjects: vec!["keep".into()],
                description: None,
                ..Default::default()
            },
        )
        .unwrap();
        assert_eq!(written2, alt_xmp);
        assert_eq!(read_sidecar_for_asset(&img2).unwrap().unwrap().1.rating, Some(5));

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn write_sidecar_refuses_evicted_icloud_placeholder_without_wiping() {
        let dir = std::env::temp_dir().join(format!(
            "trove_xmp_evicted_{}_{}",
            std::process::id(),
            crate::now_ms()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();

        // 1. `<stem>.xmp` evicted into `.<stem>.xmp.icloud` placeholder
        let img1 = dir.join("hero.dng");
        fs::write(&img1, b"RAW").unwrap();
        let ph1 = dir.join(".hero.xmp.icloud");
        fs::write(&ph1, b"bplist-placeholder").unwrap();

        let err1 = write_sidecar_for_asset(
            &img1,
            &XmpSidecarData {
                rating: Some(5),
                ..Default::default()
            },
        )
        .expect_err("must refuse overwriting evicted <stem>.xmp sidecar");
        assert!(
            matches!(&err1, crate::StoreError::Io(e) if e.kind() == std::io::ErrorKind::WouldBlock),
            "expected WouldBlock, got {err1:?}"
        );
        assert!(!dir.join("hero.xmp").exists(), "must not create conflicting .xmp next to evicted placeholder");
        assert!(ph1.is_file(), "evicted placeholder must remain untouched");

        // 2. `<file>.xmp` evicted into `.<file>.xmp.icloud` placeholder (Darktable/DigiKam convention)
        let img2 = dir.join("shot.png");
        fs::write(&img2, b"PNG").unwrap();
        let ph2 = dir.join(".shot.png.xmp.icloud");
        fs::write(&ph2, b"bplist-placeholder").unwrap();

        let err2 = write_sidecar_for_asset(
            &img2,
            &XmpSidecarData {
                rating: Some(4),
                ..Default::default()
            },
        )
        .expect_err("must refuse overwriting evicted <file>.xmp sidecar");
        assert!(
            matches!(&err2, crate::StoreError::Io(e) if e.kind() == std::io::ErrorKind::WouldBlock),
            "expected WouldBlock, got {err2:?}"
        );
        assert!(!dir.join("shot.xmp").exists());
        assert!(!dir.join("shot.png.xmp").exists());

        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn v095_b_xmp_multi_description_fidelity_and_reject_minus_one_writeback() {
        // 1. Fresh Reject (`triage: Some(2)`, `rating: Some(0)` or `None`) emits `xmp:Rating="-1"`
        //    and roundtrips back to `rating: Some(0), triage: Some(2)` (Adobe Bridge/Lightroom standard).
        let fresh_rej = merge_or_build_xmp_xml(
            None,
            &XmpSidecarData {
                rating: Some(0),
                triage: Some(2),
                ..Default::default()
            },
        );
        assert!(fresh_rej.contains("xmp:Rating=\"-1\""), "Reject must write xmp:Rating=\"-1\": {fresh_rej}");
        assert!(fresh_rej.contains("xmpDM:good=\"false\""));
        let parsed_rej = parse_xmp_str(&fresh_rej);
        assert_eq!(parsed_rej.rating, Some(0));
        assert_eq!(parsed_rej.triage, Some(2));

        // 2. Multi-<rdf:Description> (Capture One / ExifTool style):
        //    Block 0 has `crs:*` WITHOUT `xmlns:xmp`; Block 1 has `xmp:Rating="4" xmp:Label="Red" xmpDM:good="true"`;
        //    Block 2 has `exif:ISO="800" lr:pick="1" xmp:Pick="1" dc:title="Old"` + `<trove:Triage>2</trove:Triage>`.
        let multi_src = r#"<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>
<x:xmpmeta xmlns:x="adobe:ns:meta/">
 <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
  <rdf:Description rdf:about="" xmlns:crs="http://ns.adobe.com/camera-raw-settings/1.0/" crs:Exposure2012="+0.75"/>
  <rdf:Description rdf:about="" xmlns:xmp="http://ns.adobe.com/xap/1.0/" xmlns:xmpDM="http://ns.adobe.com/xmp/1.0/DynamicMedia/" xmp:Rating="4" xmp:Label="Red" xmpDM:good="true"/>
  <rdf:Description rdf:about="" xmlns:exif="http://ns.adobe.com/exif/1.0/" xmlns:lr="http://ns.adobe.com/lightroom/1.0/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:trove="http://trove.local/ns/1.0/" exif:ISO="800" lr:pick="1" xmp:Pick="1" dc:title="Old">
   <trove:Triage>2</trove:Triage>
  </rdf:Description>
 </rdf:RDF>
</x:xmpmeta>
<?xpacket end="w"?>"#;

        // 2a. Merge Reject (`rating: None, triage: Some(2), label: None, title: Some("Hero")`)
        let merged_rej = merge_or_build_xmp_xml(
            Some(multi_src),
            &XmpSidecarData {
                rating: None,
                triage: Some(2),
                label: None,
                title: Some("Hero".into()),
                subjects: vec!["editorial".into()],
                has_subjects_block: true,
                ..Default::default()
            },
        );
        // Must preserve all 3 <rdf:Description> blocks + crs/exif/xmp:Label untouched
        assert_eq!(
            merged_rej.matches("<rdf:Description").count(),
            3,
            "must preserve all multi-<rdf:Description> blocks: {merged_rej}"
        );
        assert!(merged_rej.contains("crs:Exposure2012=\"+0.75\""));
        assert!(merged_rej.contains("exif:ISO=\"800\""));
        assert!(merged_rej.contains("xmp:Label=\"Red\""), "unset label must preserve block #1 label");
        assert!(merged_rej.contains("xmp:Rating=\"-1\""));
        assert!(!merged_rej.contains("xmp:Rating=\"4\""), "stale block #1 rating must be stripped");
        assert!(!merged_rej.contains("lr:pick="), "stale lr:pick must be stripped");
        assert!(!merged_rej.contains("xmp:Pick="), "stale xmp:Pick must be stripped");
        assert!(!merged_rej.contains("<trove:Triage>"), "stale <trove:Triage> element must be stripped");

        // Block 0 itself must declare xmlns:xmp because xmlns:xmp was only on sibling Block 1
        let (b0_s, b0_e, _) = find_open_tag(&merged_rej, "rdf:Description", 0).unwrap();
        assert!(
            merged_rej[b0_s..b0_e].contains("xmlns:xmp=\"http://ns.adobe.com/xap/1.0/\""),
            "block 0 must declare xmlns:xmp in scope: {}",
            &merged_rej[b0_s..b0_e]
        );

        let parsed_a = parse_xmp_str(&merged_rej);
        assert_eq!(parsed_a.rating, Some(0));
        assert_eq!(parsed_a.triage, Some(2));
        assert_eq!(parsed_a.label.as_deref(), Some("Red"));
        assert_eq!(parsed_a.title.as_deref(), Some("Hero"));
        assert_eq!(parsed_a.subjects, vec!["editorial"]);

        // 2b. Clear rating & triage completely -> MUST NOT resurrect stale values from blocks 1..2!
        let merged_clear = merge_or_build_xmp_xml(
            Some(&merged_rej),
            &XmpSidecarData {
                rating: None,
                triage: None,
                label: None,
                ..Default::default()
            },
        );
        assert_eq!(merged_clear.matches("<rdf:Description").count(), 3);
        let parsed_clear = parse_xmp_str(&merged_clear);
        assert_eq!(parsed_clear.rating, None, "cleared rating must not resurrect: {merged_clear}");
        assert_eq!(parsed_clear.triage, None, "cleared triage must not resurrect: {merged_clear}");
        assert_eq!(parsed_clear.label.as_deref(), Some("Red"));
        assert!(merged_clear.contains("crs:Exposure2012=\"+0.75\""));
        assert!(merged_clear.contains("exif:ISO=\"800\""));
    }
}
