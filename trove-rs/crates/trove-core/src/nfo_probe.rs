//! Strictly READ-ONLY, zero-dependency, XXE-immune `.nfo` standard media sidecar parser
//! (Kodi / Jellyfin / Emby / Plex `<movie>`, `<episodedetails>`, `<tvshow>`, `<musicvideo>`).
//!
//! Safety invariants:
//! - 100% READ-ONLY: never creates, writes, or modifies any file on disk.
//! - Hard 256 KiB byte ceiling (`MAX_NFO_BYTES`) enforced before and during read.
//! - Rejects any document containing `<!DOCTYPE` or `<!ENTITY` (case-insensitive) — XXE-immune.
//! - Multi-video folder guard: checks sibling `<stem>.nfo` first; only falls back to `movie.nfo`
//!   when `<stem>.nfo` is absent AND the directory contains `<= 2` video files.

use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::fs::{self, File};
use std::io::Read;
use std::path::{Path, PathBuf};

/// Hard ceiling for `.nfo` sidecar reads (256 KiB).
pub const MAX_NFO_BYTES: usize = 256 * 1024;
/// Maximum actor entries extracted from an `.nfo` sidecar.
pub const MAX_NFO_ACTORS: usize = 16;
/// Maximum genre + tag entries extracted from an `.nfo` sidecar.
pub const MAX_NFO_GENRES: usize = 24;
/// Maximum Unicode scalar characters retained for `<plot>` / `<outline>`.
pub const MAX_NFO_PLOT_CHARS: usize = 1000;
/// Maximum XML nesting depth accepted by the stack scanner.
const MAX_XML_DEPTH: usize = 32;

/// Parsed standard media sidecar metadata stored under `asset_domain_meta.meta_json["nfo"]`.
#[derive(Debug, Clone, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct NfoMeta {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub original_title: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub year: Option<u16>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub studio: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub director: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub actors: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub genres: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub series: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plot: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub rating: Option<f64>,
}

impl NfoMeta {
    pub fn is_empty(&self) -> bool {
        self.title.is_none()
            && self.original_title.is_none()
            && self.year.is_none()
            && self.studio.is_none()
            && self.director.is_none()
            && self.actors.is_empty()
            && self.genres.is_empty()
            && self.series.is_none()
            && self.plot.is_none()
            && self.rating.is_none()
    }

    /// Build a space-joined searchable summary of title, originalTitle, studio, director,
    /// actors, genres, and series for `Library::nfo_text_by_id`.
    pub fn search_text(&self) -> String {
        let mut parts: Vec<&str> = Vec::new();
        if let Some(ref s) = self.title {
            parts.push(s.as_str());
        }
        if let Some(ref s) = self.original_title {
            parts.push(s.as_str());
        }
        if let Some(ref s) = self.studio {
            parts.push(s.as_str());
        }
        if let Some(ref s) = self.director {
            parts.push(s.as_str());
        }
        for a in &self.actors {
            parts.push(a.as_str());
        }
        for g in &self.genres {
            parts.push(g.as_str());
        }
        if let Some(ref s) = self.series {
            parts.push(s.as_str());
        }
        parts.join(" ")
    }
}

/// Fast-path extraction of searchable NFO text from `asset_domain_meta.meta_json`.
/// Zero JSON parsing overhead when `"nfo"` is absent from `meta_json`.
pub fn extract_nfo_search_text_from_meta_json(raw: Option<&str>) -> Option<String> {
    let s = raw.map(str::trim).filter(|s| !s.is_empty() && *s != "{}")?;
    if !s.contains("\"nfo\"") {
        return None;
    }
    let val: Value = serde_json::from_str(s).ok()?;
    let nfo_val = val.get("nfo")?;
    let nfo: NfoMeta = serde_json::from_value(nfo_val.clone()).ok()?;
    let txt = nfo.search_text();
    if txt.is_empty() {
        None
    } else {
        Some(txt)
    }
}

/// Returns `true` if the lowercase extension (without leading dot) is a video container
/// eligible for `.nfo` sidecar association (excludes animated raster images like GIF/WebP/APNG).
pub fn is_nfo_eligible_video_ext(ext_low: &str) -> bool {
    matches!(
        ext_low,
        "mp4"
            | "mov"
            | "qt"
            | "m4v"
            | "mkv"
            | "webm"
            | "avi"
            | "3gp"
            | "wmv"
            | "flv"
            | "ts"
            | "m2ts"
            | "mts"
            | "mpg"
            | "mpeg"
            | "mxf"
            | "ogv"
            | "vob"
            | "rmvb"
            | "rm"
            | "f4v"
            | "asf"
            | "divx"
    )
}

/// Strictly read-only sibling `.nfo` lookup for a video file `<dir>/<stem>.<ext>`.
/// 1. Checks `<dir>/<stem>.nfo` (and `.NFO` fallback on case-sensitive filesystems).
/// 2. If absent, checks `<dir>/movie.nfo` ONLY when `<dir>` contains `<= 2` video files,
///    preventing bulk multi-video folders from falsely sharing a single `movie.nfo`.
pub fn find_nfo_sidecar_for_video(video_path: &Path) -> Option<PathBuf> {
    let dir = video_path.parent()?;
    let stem = video_path.file_stem()?.to_str()?;
    if stem.is_empty() {
        return None;
    }

    let exact_lower = dir.join(format!("{stem}.nfo"));
    if fs::metadata(&exact_lower).is_ok_and(|m| m.is_file() && m.len() <= MAX_NFO_BYTES as u64) {
        return Some(exact_lower);
    }
    let exact_upper = dir.join(format!("{stem}.NFO"));
    if exact_upper != exact_lower
        && fs::metadata(&exact_upper).is_ok_and(|m| m.is_file() && m.len() <= MAX_NFO_BYTES as u64)
    {
        return Some(exact_upper);
    }

    // Fallback to `movie.nfo` only when it exists and the directory holds <= 2 video files.
    let movie_candidate = {
        let lower = dir.join("movie.nfo");
        if fs::metadata(&lower).is_ok_and(|m| m.is_file() && m.len() <= MAX_NFO_BYTES as u64) {
            Some(lower)
        } else {
            let upper = dir.join("movie.NFO");
            if fs::metadata(&upper).is_ok_and(|m| m.is_file() && m.len() <= MAX_NFO_BYTES as u64) {
                Some(upper)
            } else {
                None
            }
        }
    }?;

    // Short-circuit directory scan as soon as we see a 3rd video file (O(1) on bulk folders).
    let mut video_count = 0usize;
    let Ok(entries) = fs::read_dir(dir) else {
        return None;
    };
    for ent in entries.flatten() {
        let p = ent.path();
        let Some(ext) = p.extension().and_then(|s| s.to_str()) else {
            continue;
        };
        if is_nfo_eligible_video_ext(&ext.to_ascii_lowercase())
            && ent.file_type().is_ok_and(|ft| ft.is_file() || ft.is_symlink())
        {
            video_count += 1;
            if video_count > 2 {
                return None;
            }
        }
    }

    Some(movie_candidate)
}

/// Strictly read-only probe of the `.nfo` sidecar associated with `video_path`.
pub fn probe_nfo_for_video(video_path: &Path) -> Option<NfoMeta> {
    let ext_low = video_path
        .extension()
        .and_then(|s| s.to_str())
        .map(|s| s.to_ascii_lowercase())
        .unwrap_or_default();
    if !is_nfo_eligible_video_ext(&ext_low) {
        return None;
    }
    let nfo_path = find_nfo_sidecar_for_video(video_path)?;
    probe_nfo_file(&nfo_path)
}

/// Strictly read-only parser for an explicit `.nfo` file path (<= 256 KiB cap, XXE-immune).
pub fn probe_nfo_file(nfo_path: &Path) -> Option<NfoMeta> {
    let meta = fs::metadata(nfo_path).ok()?;
    if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_NFO_BYTES as u64 {
        return None;
    }
    let file = File::open(nfo_path).ok()?;
    let mut buf = Vec::with_capacity((meta.len() as usize).min(MAX_NFO_BYTES));
    file.take((MAX_NFO_BYTES + 1) as u64)
        .read_to_end(&mut buf)
        .ok()?;
    if buf.is_empty() || buf.len() > MAX_NFO_BYTES {
        return None;
    }
    // Reject binary files accidentally named `.nfo`.
    if buf.iter().take(1024).any(|&b| b == 0) {
        return None;
    }
    let text = String::from_utf8(buf).ok()?;
    parse_nfo_str(&text)
}

#[inline]
fn contains_ascii_case_insensitive(haystack: &[u8], needle_upper: &[u8]) -> bool {
    if needle_upper.is_empty() || haystack.len() < needle_upper.len() {
        return false;
    }
    haystack
        .windows(needle_upper.len())
        .any(|w| w.iter().zip(needle_upper).all(|(&a, &b)| a.to_ascii_uppercase() == b))
}

/// Single-pass standard XML entity decoder (`&amp;`, `&lt;`, `&gt;`, `&quot;`, `&apos;`, `&#...;`, `&#x...;`).
pub fn decode_xml_entities(input: &str) -> String {
    if !input.contains('&') {
        return input.to_string();
    }
    let bytes = input.as_bytes();
    let mut out = String::with_capacity(input.len());
    let mut i = 0usize;
    while i < bytes.len() {
        if bytes[i] == b'&' {
            if let Some(semi_rel) = bytes[i + 1..].iter().take(16).position(|&b| b == b';') {
                let ent = &input[i + 1..i + 1 + semi_rel];
                let decoded = if ent == "nbsp" {
                    None
                } else {
                    crate::meta_probe::io::decode_xml_entity(ent).filter(|&c| {
                        !ent.starts_with('#')
                            || !c.is_control()
                            || matches!(c, '\t' | '\n' | '\r')
                    })
                };
                if let Some(ch) = decoded {
                    out.push(ch);
                    i += semi_rel + 2;
                    continue;
                }
            }
        }
        // Copy next full UTF-8 character safely.
        let rest = &input[i..];
        if let Some(ch) = rest.chars().next() {
            out.push(ch);
            i += ch.len_utf8();
        } else {
            break;
        }
    }
    out
}

fn parse_year_prefix(raw: &str) -> Option<u16> {
    let s = raw.trim();
    if s.len() < 4 {
        return None;
    }
    let prefix = s.get(0..4)?;
    if !prefix.bytes().all(|b| b.is_ascii_digit()) {
        return None;
    }
    let y: u16 = prefix.parse().ok()?;
    if (1880..=2100).contains(&y) {
        Some(y)
    } else {
        None
    }
}

fn parse_normalized_rating(raw: &str) -> Option<f64> {
    let v: f64 = raw.trim().parse().ok()?;
    if !v.is_finite() || v <= 0.0 {
        return None;
    }
    let norm = if v > 5.0 { v / 2.0 } else { v }.clamp(0.0, 5.0);
    Some((norm * 100.0).round() / 100.0)
}

fn clean_inline_text(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut prev_ws = false;
    for ch in raw.trim().chars() {
        if ch.is_whitespace() {
            if !prev_ws {
                out.push(' ');
                prev_ws = true;
            }
        } else {
            out.push(ch);
            prev_ws = false;
        }
    }
    out
}

fn push_unique_ci(vec: &mut Vec<String>, val: String, cap: usize) {
    if vec.len() >= cap || val.is_empty() {
        return;
    }
    let low = val.to_lowercase();
    if !vec.iter().any(|existing| existing.to_lowercase() == low) {
        vec.push(val);
    }
}

/// Find the end index `>` of an XML tag starting at `start` (pointing at `<`),
/// respecting `'...'` and `"..."` attribute quotes.
fn find_tag_end(bytes: &[u8], start: usize) -> Option<usize> {
    let mut i = start + 1;
    let mut quote: Option<u8> = None;
    while i < bytes.len() {
        let b = bytes[i];
        match quote {
            Some(q) => {
                if b == q {
                    quote = None;
                }
            }
            None => {
                if b == b'"' || b == b'\'' {
                    quote = Some(b);
                } else if b == b'>' {
                    return Some(i);
                }
            }
        }
        i += 1;
    }
    None
}

/// Extract lowercase local tag name (stripping optional XML namespace prefix `ns:`).
fn parse_tag_name(inner: &str) -> Option<String> {
    let s = inner.trim_start();
    if s.is_empty() {
        return None;
    }
    let end = s
        .find(|c: char| c.is_whitespace() || c == '/' || c == '>')
        .unwrap_or(s.len());
    let raw = &s[..end];
    if raw.is_empty() {
        return None;
    }
    let local = raw.rsplit(':').next().unwrap_or(raw);
    if local.is_empty() {
        return None;
    }
    Some(local.to_ascii_lowercase())
}

struct XmlFrame {
    tag: String,
    text: String,
    has_children: bool,
}

/// Parse an `.nfo` XML string into `NfoMeta`.
/// Strictly rejects `<!DOCTYPE` and `<!ENTITY` (XXE-immune) and enforces `MAX_NFO_BYTES`.
pub fn parse_nfo_str(raw: &str) -> Option<NfoMeta> {
    if raw.is_empty() || raw.len() > MAX_NFO_BYTES {
        return None;
    }
    let text = raw.strip_prefix('\u{FEFF}').unwrap_or(raw);
    let bytes = text.as_bytes();

    // XXE immunity: fail-closed reject any DTD / entity declaration before scanning.
    if contains_ascii_case_insensitive(bytes, b"<!DOCTYPE")
        || contains_ascii_case_insensitive(bytes, b"<!ENTITY")
    {
        return None;
    }
    if !bytes.contains(&b'<') {
        return None;
    }

    let mut meta = NfoMeta::default();
    let mut fallback_year: Option<u16> = None;
    let mut outline_fallback: Option<String> = None;
    let mut showtitle_fallback: Option<String> = None;
    let mut directors: Vec<String> = Vec::new();
    let mut stack: Vec<XmlFrame> = Vec::with_capacity(8);

    let mut i = 0usize;
    let len = bytes.len();
    while i < len {
        if bytes[i] == b'<' {
            // Comment `<!-- ... -->`
            if text[i..].starts_with("<!--") {
                if let Some(end_rel) = text[i + 4..].find("-->") {
                    i = i + 4 + end_rel + 3;
                    continue;
                } else {
                    break;
                }
            }
            // CDATA `<![CDATA[ ... ]]>`
            if text[i..].starts_with("<![CDATA[") {
                if let Some(end_rel) = text[i + 9..].find("]]>") {
                    if let Some(top) = stack.last_mut() {
                        if top.text.len() < 8192 {
                            top.text.push_str(&text[i + 9..i + 9 + end_rel]);
                        }
                    }
                    i = i + 9 + end_rel + 3;
                    continue;
                } else {
                    break;
                }
            }
            // Processing instruction `<? ... ?>`
            if text[i..].starts_with("<?") {
                if let Some(end_rel) = text[i + 2..].find("?>") {
                    i = i + 2 + end_rel + 2;
                    continue;
                } else {
                    break;
                }
            }
            // Any other `<!...>` declaration
            if text[i..].starts_with("<!") {
                if let Some(gt) = find_tag_end(bytes, i) {
                    i = gt + 1;
                    continue;
                } else {
                    break;
                }
            }

            let Some(gt) = find_tag_end(bytes, i) else {
                break;
            };
            let inside = &text[i + 1..gt];
            let trimmed = inside.trim();

            if let Some(close_rest) = trimmed.strip_prefix('/') {
                if let Some(close_name) = parse_tag_name(close_rest) {
                    if let Some(pos) = stack.iter().rposition(|f| f.tag == close_name) {
                        // Pop down to `pos` (gracefully handles unclosed malformed inner tags).
                        while stack.len() > pos + 1 {
                            stack.pop();
                        }
                        if let Some(frame) = stack.pop() {
                            let depth = stack.len(); // 0 = root element, 1 = direct child of root
                            let parent = stack.last().map(|f| f.tag.as_str());
                            let grandparent = if stack.len() >= 2 {
                                Some(stack[stack.len() - 2].tag.as_str())
                            } else {
                                None
                            };

                            if depth == 1 {
                                match frame.tag.as_str() {
                                    "title" => {
                                        if meta.title.is_none() {
                                            let v = clean_inline_text(&frame.text);
                                            if !v.is_empty() {
                                                meta.title = Some(v);
                                            }
                                        }
                                    }
                                    "originaltitle" => {
                                        if meta.original_title.is_none() {
                                            let v = clean_inline_text(&frame.text);
                                            if !v.is_empty() {
                                                meta.original_title = Some(v);
                                            }
                                        }
                                    }
                                    "year" => {
                                        if meta.year.is_none() {
                                            meta.year = parse_year_prefix(&frame.text);
                                        }
                                    }
                                    "premiered" | "aired" | "releasedate" => {
                                        if fallback_year.is_none() {
                                            fallback_year = parse_year_prefix(&frame.text);
                                        }
                                    }
                                    "studio" => {
                                        if meta.studio.is_none() {
                                            let v = clean_inline_text(&frame.text);
                                            if !v.is_empty() {
                                                meta.studio = Some(v);
                                            }
                                        }
                                    }
                                    "director" => {
                                        let v = clean_inline_text(&frame.text);
                                        push_unique_ci(&mut directors, v, 4);
                                    }
                                    "genre" | "tag" => {
                                        let v = clean_inline_text(&frame.text);
                                        push_unique_ci(&mut meta.genres, v, MAX_NFO_GENRES);
                                    }
                                    "set" => {
                                        if meta.series.is_none() && !frame.has_children {
                                            let v = clean_inline_text(&frame.text);
                                            if !v.is_empty() {
                                                meta.series = Some(v);
                                            }
                                        }
                                    }
                                    "showtitle" => {
                                        if showtitle_fallback.is_none() {
                                            let v = clean_inline_text(&frame.text);
                                            if !v.is_empty() {
                                                showtitle_fallback = Some(v);
                                            }
                                        }
                                    }
                                    "plot" => {
                                        if meta.plot.is_none() {
                                            let v = frame.text.trim();
                                            if !v.is_empty() {
                                                meta.plot = Some(
                                                    v.chars().take(MAX_NFO_PLOT_CHARS).collect(),
                                                );
                                            }
                                        }
                                    }
                                    "outline" => {
                                        if outline_fallback.is_none() {
                                            let v = frame.text.trim();
                                            if !v.is_empty() {
                                                outline_fallback = Some(
                                                    v.chars().take(MAX_NFO_PLOT_CHARS).collect(),
                                                );
                                            }
                                        }
                                    }
                                    "rating" => {
                                        if meta.rating.is_none() && !frame.has_children {
                                            meta.rating = parse_normalized_rating(&frame.text);
                                        }
                                    }
                                    _ => {}
                                }
                            } else if depth == 2 && frame.tag == "name" {
                                match parent {
                                    Some("actor") => {
                                        let v = clean_inline_text(&frame.text);
                                        push_unique_ci(&mut meta.actors, v, MAX_NFO_ACTORS);
                                    }
                                    Some("set") => {
                                        if meta.series.is_none() {
                                            let v = clean_inline_text(&frame.text);
                                            if !v.is_empty() {
                                                meta.series = Some(v);
                                            }
                                        }
                                    }
                                    _ => {}
                                }
                            } else if frame.tag == "value"
                                && parent == Some("rating")
                                && (grandparent == Some("ratings") || depth == 2)
                            {
                                if meta.rating.is_none() {
                                    meta.rating = parse_normalized_rating(&frame.text);
                                }
                            }
                        }
                    }
                }
            } else {
                let self_closing = trimmed.ends_with('/');
                if let Some(open_name) = parse_tag_name(trimmed) {
                    if let Some(parent) = stack.last_mut() {
                        parent.has_children = true;
                    }
                    if !self_closing && stack.len() < MAX_XML_DEPTH {
                        stack.push(XmlFrame {
                            tag: open_name,
                            text: String::new(),
                            has_children: false,
                        });
                    }
                }
            }
            i = gt + 1;
        } else {
            let next_lt = bytes[i..]
                .iter()
                .position(|&b| b == b'<')
                .map(|off| i + off)
                .unwrap_or(len);
            if let Some(top) = stack.last_mut() {
                if top.text.len() < 8192 {
                    let chunk = &text[i..next_lt];
                    if chunk.contains('&') {
                        top.text.push_str(&decode_xml_entities(chunk));
                    } else {
                        top.text.push_str(chunk);
                    }
                }
            }
            i = next_lt;
        }
    }

    if meta.year.is_none() {
        meta.year = fallback_year;
    }
    if meta.plot.is_none() {
        meta.plot = outline_fallback;
    }
    if meta.series.is_none() {
        meta.series = showtitle_fallback;
    }
    if !directors.is_empty() {
        meta.director = Some(directors.join(", "));
    }

    if meta.is_empty() {
        None
    } else {
        Some(meta)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::{SystemTime, UNIX_EPOCH};

    fn tmp_dir(prefix: &str) -> PathBuf {
        let ns = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_nanos();
        let d = std::env::temp_dir().join(format!("{prefix}_{}_{ns}", std::process::id()));
        fs::create_dir_all(&d).unwrap();
        d
    }

    #[test]
    fn parse_kodi_movie_nfo_full_fields_and_entities() {
        let xml = r#"<?xml version="1.0" encoding="UTF-8" standalone="yes" ?>
<!-- Kodi movie sidecar -->
<movie>
  <title>Inception &amp; Dreams</title>
  <originaltitle>Inception &#x2014; Original</originaltitle>
  <year>2010</year>
  <studio>Warner Bros. &amp; Syncopy</studio>
  <director>Christopher Nolan</director>
  <rating>8.8</rating>
  <set><name>Nolan Sci-Fi Collection</name><overview>Ignored overview</overview></set>
  <genre>Sci-Fi</genre>
  <genre>Thriller</genre>
  <tag>Heist</tag>
  <tag>Sci-Fi</tag>
  <actor><name>Leonardo DiCaprio</name><role>Cobb</role></actor>
  <actor><name>Ken Watanabe</name><role>Saito</role></actor>
  <plot><![CDATA[A thief steals secrets <via> dream-sharing.]]></plot>
</movie>"#;
        let nfo = parse_nfo_str(xml).expect("must parse movie NFO");
        assert_eq!(nfo.title.as_deref(), Some("Inception & Dreams"));
        assert_eq!(nfo.original_title.as_deref(), Some("Inception — Original"));
        assert_eq!(nfo.year, Some(2010));
        assert_eq!(nfo.studio.as_deref(), Some("Warner Bros. & Syncopy"));
        assert_eq!(nfo.director.as_deref(), Some("Christopher Nolan"));
        assert_eq!(nfo.rating, Some(4.4));
        assert_eq!(nfo.series.as_deref(), Some("Nolan Sci-Fi Collection"));
        assert_eq!(nfo.genres, vec!["Sci-Fi", "Thriller", "Heist"]);
        assert_eq!(nfo.actors, vec!["Leonardo DiCaprio", "Ken Watanabe"]);
        assert_eq!(
            nfo.plot.as_deref(),
            Some("A thief steals secrets <via> dream-sharing.")
        );
        let st = nfo.search_text();
        assert!(st.contains("Leonardo DiCaprio"));
        assert!(st.contains("Christopher Nolan"));
        assert!(st.contains("Warner Bros. & Syncopy"));
        assert!(st.contains("Nolan Sci-Fi Collection"));
    }

    #[test]
    fn parse_episode_cjk_premiered_ratings_and_plot_truncation() {
        let long_plot = "中".repeat(1250);
        let xml = format!(
            "\u{FEFF}<episodedetails>
              <title>千与千寻：序章</title>
              <originaltitle>千と千尋の神隠し</originaltitle>
              <premiered>2001-07-20</premiered>
              <showtitle>吉卜力经典</showtitle>
              <studio>Studio Ghibli</studio>
              <director>宫崎骏</director>
              <ratings><rating name=\"tmdb\" max=\"10\" default=\"true\"><value>9.2</value></rating></ratings>
              <actor><name>柊瑠美</name></actor>
              <actor><name>入野自由</name></actor>
              <genre>动画</genre>
              <tag>奇幻</tag>
              <outline>{long_plot}</outline>
            </episodedetails>"
        );
        let nfo = parse_nfo_str(&xml).expect("must parse CJK episode NFO");
        assert_eq!(nfo.title.as_deref(), Some("千与千寻：序章"));
        assert_eq!(nfo.original_title.as_deref(), Some("千と千尋の神隠し"));
        assert_eq!(nfo.year, Some(2001));
        assert_eq!(nfo.series.as_deref(), Some("吉卜力经典"));
        assert_eq!(nfo.studio.as_deref(), Some("Studio Ghibli"));
        assert_eq!(nfo.director.as_deref(), Some("宫崎骏"));
        assert_eq!(nfo.rating, Some(4.6));
        assert_eq!(nfo.actors, vec!["柊瑠美", "入野自由"]);
        assert_eq!(nfo.genres, vec!["动画", "奇幻"]);
        assert_eq!(nfo.plot.as_deref().unwrap().chars().count(), MAX_NFO_PLOT_CHARS);
    }

    #[test]
    fn xxe_doctype_and_entity_strictly_rejected() {
        let xxe1 = r#"<?xml version="1.0"?>
<!DOCTYPE foo [ <!ENTITY xxe SYSTEM "file:///etc/passwd"> ]>
<movie><title>&xxe;</title></movie>"#;
        assert!(parse_nfo_str(xxe1).is_none());

        let xxe2 = r#"<!doctype movie><movie><title>Nope</title></movie>"#;
        assert!(parse_nfo_str(xxe2).is_none());

        let xxe3 = r#"<movie><!entity a "b"><title>Nope</title></movie>"#;
        assert!(parse_nfo_str(xxe3).is_none());
    }

    #[test]
    fn movie_nfo_fallback_and_multi_video_guard() {
        // 1. Dedicated movie directory (2 video files <= 2) -> accepts movie.nfo
        let single_dir = tmp_dir("trove_nfo_single");
        let vid1 = single_dir.join("Hero.mp4");
        let vid2 = single_dir.join("Hero-trailer.mov");
        fs::write(&vid1, b"fake").unwrap();
        fs::write(&vid2, b"fake").unwrap();
        fs::write(
            single_dir.join("movie.nfo"),
            "<movie><title>Dedicated Movie</title><set>Legacy Set</set><rating>4.5</rating></movie>",
        )
        .unwrap();

        let nfo = probe_nfo_for_video(&vid1).expect("<=2 videos should accept movie.nfo");
        assert_eq!(nfo.title.as_deref(), Some("Dedicated Movie"));
        assert_eq!(nfo.series.as_deref(), Some("Legacy Set"));
        assert_eq!(nfo.rating, Some(4.5));

        // 2. Adding a 3rd video file -> multi-video folder MUST reject movie.nfo!
        let vid3 = single_dir.join("Bonus.mkv");
        fs::write(&vid3, b"fake").unwrap();
        assert!(
            probe_nfo_for_video(&vid1).is_none(),
            ">2 video files in dir must NOT falsely share movie.nfo"
        );

        // 3. Exact sibling `<stem>.nfo` STILL works in multi-video folder!
        fs::write(
            single_dir.join("Hero.nfo"),
            "<movie><title>Exact Sibling Hero</title><director>Denis Villeneuve</director></movie>",
        )
        .unwrap();
        let exact = probe_nfo_for_video(&vid1).expect("exact stem.nfo must always match");
        assert_eq!(exact.title.as_deref(), Some("Exact Sibling Hero"));
        assert_eq!(exact.director.as_deref(), Some("Denis Villeneuve"));

        let _ = fs::remove_dir_all(&single_dir);
    }

    #[test]
    fn actor_and_genre_caps_and_size_limit_enforced() {
        let mut xml = String::from("<movie><title>CapTest</title>");
        for i in 0..30 {
            xml.push_str(&format!("<actor><name>Actor {i}</name></actor>"));
            xml.push_str(&format!("<genre>Genre {i}</genre>"));
        }
        xml.push_str("</movie>");
        let nfo = parse_nfo_str(&xml).unwrap();
        assert_eq!(nfo.actors.len(), MAX_NFO_ACTORS);
        assert_eq!(nfo.genres.len(), MAX_NFO_GENRES);

        // Oversized > 256 KiB rejected
        let huge = format!("<movie><plot>{}</plot></movie>", "a".repeat(MAX_NFO_BYTES + 10));
        assert!(parse_nfo_str(&huge).is_none());
    }
}
