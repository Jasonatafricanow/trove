//! Concurrent streaming media downloader & collector (6-way bounded pool, RAII staging
//! directory under `<STATE_DIR>/tmp/collect-<uuid>/`, 403/404 original-URL fallback,
//! intra-batch & library URL deduplication, and atomic `create_new` file reservation).

use rand::RngCore;
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sha1::{Digest, Sha1};
use std::collections::{HashMap, HashSet};
use std::fs::{self, OpenOptions};
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use trove_write::atomic::WResult;

use crate::rules::{effective_rules, rule_for, safe_name};
use crate::ssrf::{fetch_checked, DEFAULT_TIMEOUT_SECS};

pub const MAX_BYTES: u64 = 512 * 1024 * 1024; // 512 MiB
pub const MAX_ITEMS: usize = 200;
pub const COLLECT_WORKERS: usize = 6;
/// Maximum persisted `(source_cdn_url, asset_id)` entries retained per library in `workflow_kv`.
pub const MAX_PERSISTED_COLLECTED_URLS: usize = 10_000;

/// Merge newly collected `(url, asset_id)` pairs into a bounded FIFO ring/set (`<= cap`),
/// keeping the most recent entry per URL and evicting oldest entries first when exceeding `cap`.
pub fn merge_bounded_collected_urls(
    existing: &[(String, String)],
    incoming: &[(String, String)],
    cap: usize,
) -> Vec<(String, String)> {
    if cap == 0 {
        return Vec::new();
    }
    let mut latest: HashMap<&str, &str> = HashMap::with_capacity(existing.len() + incoming.len());
    let mut order: Vec<&str> = Vec::with_capacity(existing.len() + incoming.len());
    for (u, iid) in existing.iter().chain(incoming.iter()) {
        let ut = u.trim();
        let it = iid.trim();
        if ut.is_empty() || it.is_empty() {
            continue;
        }
        latest.insert(ut, it);
        order.push(ut);
    }
    // Keep only the last occurrence of each URL so updated/re-collected URLs move to the tail.
    let mut seen_tail: HashSet<&str> = HashSet::with_capacity(latest.len());
    let mut rev_dedup: Vec<(String, String)> = Vec::with_capacity(latest.len().min(cap));
    for u in order.into_iter().rev() {
        if seen_tail.insert(u) {
            if let Some(&iid) = latest.get(u) {
                rev_dedup.push((u.to_string(), iid.to_string()));
                if rev_dedup.len() >= cap {
                    break;
                }
            }
        }
    }
    rev_dedup.reverse();
    rev_dedup
}

/// Unified URL-collection extension whitelist backed by the `trove_types` 184-extension SSoT
/// (`KNOWN_EXT_TABLE` / `is_supported_creative_ext`) with an explicit executable-blacklist guard.
pub fn is_allowed_collect_ext(ext: &str) -> bool {
    let n = trove_types::norm_ext(ext);
    if n.is_empty() || trove_types::is_rejected_executable_ext(&n) {
        return false;
    }
    trove_types::ext_code_lower(&n) > 0 || trove_types::is_supported_creative_ext(&n)
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct CollectItemInput {
    pub url: String,
    #[serde(default)]
    pub title: Option<String>,
    #[serde(default, rename = "pageUrl", alias = "page_url")]
    pub page_url: Option<String>,
    #[serde(default)]
    pub tags: Vec<String>,
    #[serde(default)]
    pub referer: Option<String>,
    #[serde(default, alias = "note")]
    pub annotation: Option<String>,
}

#[derive(Debug, Clone, Deserialize, Serialize)]
pub struct CollectRequest {
    #[serde(default)]
    pub items: Vec<CollectItemInput>,
    #[serde(default, rename = "folderId", alias = "folder_id")]
    pub folder_id: Option<String>,
    #[serde(default)]
    pub tags: Vec<String>,
}

#[derive(Debug, Clone, Serialize)]
pub struct CollectSkipped {
    pub url: String,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct CollectFallback {
    pub url: String,
    pub reason: String,
}

#[derive(Debug, Clone, Serialize)]
pub struct CollectResult {
    pub imported: usize,
    pub ids: Vec<String>,
    pub skipped: Vec<Value>,
    pub notes: Vec<String>,
    pub folder: Option<String>,
    pub matched: usize,
    pub enlarged: usize,
    pub fallback: Vec<CollectFallback>,
    /// Pairs of `(original_media_url, imported_item_id)` for caller-side dedup ledgers.
    #[serde(skip)]
    pub url_to_id: Vec<(String, String)>,
}

/// RAII temporary staging directory that always cleans itself up on `Drop`.
pub struct TempDirGuard {
    pub path: PathBuf,
}

impl TempDirGuard {
    pub fn create_under(state_dir: &Path) -> Result<Self, String> {
        let mut bytes = [0u8; 16];
        rand::thread_rng().fill_bytes(&mut bytes);
        let mut hex = String::with_capacity(32);
        for b in bytes {
            use std::fmt::Write as _;
            let _ = write!(&mut hex, "{b:02x}");
        }
        let dir = state_dir.join("tmp").join(format!("collect-{hex}"));
        fs::create_dir_all(&dir).map_err(|e| format!("创建临时下载目录失败：{e}"))?;
        Ok(Self { path: dir })
    }
}

impl Drop for TempDirGuard {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn ext_from_mime(ctype: &str) -> Option<&'static str> {
    let mime = ctype
        .split(';')
        .next()
        .unwrap_or(ctype)
        .trim()
        .to_ascii_lowercase();
    match mime.as_str() {
        "image/jpeg" | "image/jpg" => Some(".jpg"),
        "image/png" => Some(".png"),
        "image/webp" => Some(".webp"),
        "image/gif" => Some(".gif"),
        "image/avif" => Some(".avif"),
        "image/bmp" => Some(".bmp"),
        "image/svg+xml" => Some(".svg"),
        "image/heic" => Some(".heic"),
        "image/heif" => Some(".heif"),
        "image/tiff" => Some(".tiff"),
        "image/jxl" => Some(".jxl"),
        "image/x-exr" => Some(".exr"),
        "image/vnd.adobe.photoshop" | "application/x-photoshop" => Some(".psd"),
        "video/mp4" => Some(".mp4"),
        "video/webm" => Some(".webm"),
        "video/quicktime" => Some(".mov"),
        "audio/mpeg" => Some(".mp3"),
        "audio/wav" | "audio/x-wav" | "audio/wave" => Some(".wav"),
        "audio/flac" | "audio/x-flac" => Some(".flac"),
        "audio/ogg" => Some(".ogg"),
        "audio/opus" => Some(".opus"),
        "audio/mp4" | "audio/x-m4a" => Some(".m4a"),
        "audio/aac" => Some(".aac"),
        "audio/aiff" | "audio/x-aiff" => Some(".aiff"),
        "model/gltf-binary" => Some(".glb"),
        "model/gltf+json" => Some(".gltf"),
        "model/vnd.usdz+zip" => Some(".usdz"),
        "font/ttf" | "application/x-font-ttf" => Some(".ttf"),
        "font/otf" | "application/x-font-opentype" => Some(".otf"),
        "font/woff" => Some(".woff"),
        "font/woff2" => Some(".woff2"),
        "application/pdf" => Some(".pdf"),
        "application/zip" => Some(".zip"),
        "application/json" => Some(".json"),
        "text/markdown" => Some(".md"),
        "text/plain" => Some(".txt"),
        _ => None,
    }
}

/// Sniff file extension from up to 4 KiB of magic header bytes.
pub fn sniff_ext_magic(head: &[u8]) -> Option<&'static str> {
    if head.len() >= 8 && &head[0..8] == b"\x89PNG\r\n\x1a\n" {
        return Some(".png");
    }
    if head.len() >= 3 && head[0] == 0xff && head[1] == 0xd8 && head[2] == 0xff {
        return Some(".jpg");
    }
    if head.len() >= 6 && (&head[0..6] == b"GIF87a" || &head[0..6] == b"GIF89a") {
        return Some(".gif");
    }
    if head.len() >= 12 && &head[0..4] == b"RIFF" && &head[8..12] == b"WEBP" {
        return Some(".webp");
    }
    if head.len() >= 12 && &head[0..4] == b"RIFF" && &head[8..12] == b"WAVE" {
        return Some(".wav");
    }
    if head.len() >= 4 && &head[0..4] == b"fLaC" {
        return Some(".flac");
    }
    if head.len() >= 4 && &head[0..4] == b"OggS" {
        return Some(".ogg");
    }
    if head.len() >= 4 && &head[0..4] == b"glTF" {
        return Some(".glb");
    }
    if head.len() >= 4 && &head[0..4] == b"8BPS" {
        return Some(".psd");
    }
    if head.len() >= 4 && &head[0..4] == b"\x76\x2f\x31\x01" {
        return Some(".exr");
    }
    if head.len() >= 4 && &head[0..4] == b"wOF2" {
        return Some(".woff2");
    }
    if head.len() >= 4 && &head[0..4] == b"wOFF" {
        return Some(".woff");
    }
    if head.len() >= 4 && &head[0..4] == b"OTTO" {
        return Some(".otf");
    }
    if head.len() >= 2 && &head[0..2] == b"BM" {
        return Some(".bmp");
    }
    if head.len() >= 5 && &head[0..5] == b"%PDF-" {
        return Some(".pdf");
    }
    if head.len() >= 4 && &head[0..4] == b"\x1a\x45\xdf\xa3" {
        return Some(".webm");
    }
    if head.len() >= 12 && &head[4..8] == b"ftyp" {
        let brand = &head[8..12];
        if brand == b"avif" || brand == b"avis" {
            return Some(".avif");
        }
        if brand == b"heic" || brand == b"heix" || brand == b"mif1" || brand == b"msf1" {
            return Some(".heic");
        }
        if brand == b"qt  " {
            return Some(".mov");
        }
        return Some(".mp4");
    }
    if let Ok(text) = std::str::from_utf8(head) {
        let low = text.trim_start().to_ascii_lowercase();
        if low.starts_with("<svg") || (low.starts_with("<?xml") && low.contains("<svg")) {
            return Some(".svg");
        }
    }
    None
}

pub fn ext_for(url: &str, ctype: &str, head: &[u8]) -> String {
    let clean = url.split('?').next().unwrap_or(url);
    let clean = clean.split('#').next().unwrap_or(clean);
    let last_seg = clean.rsplit('/').next().unwrap_or("");
    let url_ext = last_seg
        .rsplit_once('.')
        .map(|(_, suf)| trove_types::norm_ext(suf))
        .filter(|low| is_allowed_collect_ext(low));

    // If the URL path ends with a web-wrapper extension (e.g. `.html`/`.htm`) yet the server
    // returned a binary media payload (image/video/audio/pdf/font/3d), trust MIME/magic first.
    if let Some(ref low) = url_ext {
        let is_web_wrapper = matches!(low.as_str(), "html" | "htm");
        if !is_web_wrapper {
            return format!(".{low}");
        }
        if let Some(m) = ext_from_mime(ctype) {
            return m.to_string();
        }
        if let Some(m) = sniff_ext_magic(head) {
            return m.to_string();
        }
        return format!(".{low}");
    }
    if let Some(m) = ext_from_mime(ctype) {
        return m.to_string();
    }
    if let Some(m) = sniff_ext_magic(head) {
        return m.to_string();
    }
    ".bin".to_string()
}

fn reserve_download_path(
    dest_dir: &Path,
    stem: &str,
    ext: &str,
    lock: &Mutex<()>,
) -> Result<(PathBuf, fs::File), String> {
    let _g = lock.lock().unwrap_or_else(|e| e.into_inner());
    for i in 1..10_000usize {
        let fname = if i == 1 {
            format!("{stem}{ext}")
        } else {
            format!("{stem}-{i}{ext}")
        };
        let cand = dest_dir.join(fname);
        match OpenOptions::new().write(true).create_new(true).open(&cand) {
            Ok(f) => return Ok((cand, f)),
            Err(e) if e.kind() == std::io::ErrorKind::AlreadyExists => continue,
            Err(e) => return Err(format!("创建临时文件失败：{e}")),
        }
    }
    Err("无法分配唯一临时文件名".into())
}

fn sha1_hex_16(s: &str) -> String {
    let mut h = Sha1::new();
    h.update(s.as_bytes());
    let hex = format!("{:x}", h.finalize());
    hex[..16.min(hex.len())].to_string()
}

/// Stream-download `url` into `dest_dir` with `MAX_BYTES` cap, `create_new` reservation,
/// and guaranteed partial-file cleanup on failure.
pub fn download_single(
    url: &str,
    dest_dir: &Path,
    name: Option<&str>,
    referer: Option<&str>,
    timeout_secs: u64,
    max_bytes: u64,
    name_lock: &Mutex<()>,
) -> Result<PathBuf, String> {
    let resp = fetch_checked(url, referer, timeout_secs).map_err(|e| e.to_string())?;
    if let Some(cl) = resp.content_length {
        if cl > max_bytes {
            return Err(format!("文件过大（{cl} 字节），已跳过"));
        }
    }
    let mut reader = resp.body.into_reader();
    // Read up to 4 KiB for magic sniffing before reserving the target extension.
    let mut head = Vec::with_capacity(4096);
    let mut tmp_buf = [0u8; 4096];
    while head.len() < 4096 {
        let want = 4096 - head.len();
        match reader.read(&mut tmp_buf[..want]) {
            Ok(0) => break,
            Ok(n) => head.extend_from_slice(&tmp_buf[..n]),
            Err(e) => return Err(format!("读取响应失败：{e}")),
        }
    }
    if head.is_empty() {
        return Err("远端返回空内容".into());
    }
    let fallback_stem = sha1_hex_16(url);
    let stem = safe_name(name.unwrap_or(&fallback_stem), &fallback_stem);
    let ext = ext_for(&resp.final_url, &resp.content_type, &head);
    let (out_path, mut file) = reserve_download_path(dest_dir, &stem, &ext, name_lock)?;

    let write_res: Result<(), String> = (|| {
        file.write_all(&head)
            .map_err(|e| format!("写入临时文件失败：{e}"))?;
        let mut total = head.len() as u64;
        if total > max_bytes {
            return Err(format!("文件超过上限 {max_bytes} 字节"));
        }
        let mut chunk = vec![0u8; 64 * 1024];
        loop {
            let n = reader
                .read(&mut chunk)
                .map_err(|e| format!("流式下载中断：{e}"))?;
            if n == 0 {
                break;
            }
            total = total.saturating_add(n as u64);
            if total > max_bytes {
                return Err(format!("文件超过上限 {max_bytes} 字节"));
            }
            file.write_all(&chunk[..n])
                .map_err(|e| format!("写入临时文件失败：{e}"))?;
        }
        file.flush().map_err(|e| format!("刷新临时文件失败：{e}"))?;
        Ok(())
    })();

    drop(file);
    if let Err(e) = write_res {
        let _ = fs::remove_file(&out_path);
        return Err(e);
    }
    Ok(out_path)
}

#[derive(Debug, Clone)]
pub struct DownloadedItem {
    pub staged_path: PathBuf,
    pub original_url: String,
    pub page_url: String,
    pub tags: Vec<String>,
    pub annotation: Option<String>,
}

pub struct DownloadedBatch {
    pub _staging: TempDirGuard,
    pub items: Vec<DownloadedItem>,
    pub skipped: Vec<Value>,
    pub fallback: Vec<CollectFallback>,
    pub matched: usize,
    pub enlarged: usize,
}

struct DownloadJob {
    url: String,
    src_url: String,
    title: String,
    referer: Option<String>,
    tags: Vec<String>,
    page_url: String,
    annotation: Option<String>,
}

enum DownloadOutcome {
    Ok {
        path: PathBuf,
        was_enlarged: bool,
        url: String,
        tags: Vec<String>,
        page_url: String,
        annotation: Option<String>,
    },
    Fallback {
        path: PathBuf,
        reason: String,
        url: String,
        tags: Vec<String>,
        page_url: String,
        annotation: Option<String>,
    },
    Skip {
        url: String,
        reason: String,
    },
}

fn dedup_tags(base: &[String], extra: &[String]) -> Vec<String> {
    let mut seen = HashSet::new();
    let mut out = Vec::new();
    for t in base.iter().chain(extra.iter()) {
        let s = t.trim();
        if !s.is_empty() && seen.insert(s.to_string()) {
            out.push(s.to_string());
        }
    }
    out
}

/// Download a batch of URLs outside any library lock (up to 6 concurrent workers).
pub fn download_batch(
    state_dir: &Path,
    items: &[CollectItemInput],
    base_tags: &[String],
    rules_file: Option<&Path>,
    existing_urls: Option<&HashSet<String>>,
    timeout_secs: u64,
) -> Result<DownloadedBatch, String> {
    if items.is_empty() {
        return Err("items 必须是非空数组".into());
    }
    if items.len() > MAX_ITEMS {
        return Err(format!("items 一次最多 {MAX_ITEMS} 条"));
    }

    let staging = TempDirGuard::create_under(state_dir)?;
    let rules = effective_rules(rules_file);
    let mut skipped = Vec::new();
    let mut jobs = Vec::new();
    let mut seen_batch_urls: HashSet<String> = HashSet::new();
    let mut matched = 0usize;

    for it in items {
        let url = it.url.trim().to_string();
        let lower = url.to_ascii_lowercase();
        if !(lower.starts_with("http://") || lower.starts_with("https://")) {
            skipped.push(json!({"url": url, "reason": "不是 http/https URL"}));
            continue;
        }
        if !seen_batch_urls.insert(url.clone()) {
            skipped.push(json!({"url": url, "reason": "重复 URL（已在当前批次中）"}));
            continue;
        }
        if let Some(existing) = existing_urls {
            if existing.contains(&url) {
                skipped.push(json!({"url": url, "reason": "重复 URL（素材已在库中）"}));
                continue;
            }
        }
        let rule = rule_for(&url, &rules);
        let src_url = if let Some(r) = rule {
            matched += 1;
            r.enlarge(&url)
        } else {
            url.clone()
        };
        let referer = it
            .referer
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .or_else(|| rule.and_then(|r| r.referer.clone()))
            .or_else(|| {
                it.page_url
                    .as_deref()
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
            });
        let title = it
            .title
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string)
            .unwrap_or_else(|| {
                let seg = url
                    .rsplit('/')
                    .next()
                    .unwrap_or("image")
                    .split('?')
                    .next()
                    .unwrap_or("image");
                // Strip extension so import_files stem isn't doubled
                seg.rsplit_once('.')
                    .map(|(st, _)| st)
                    .filter(|s| !s.is_empty())
                    .unwrap_or(seg)
                    .to_string()
            });
        let tags = dedup_tags(base_tags, &it.tags);
        let page_url = it
            .page_url
            .as_deref()
            .map(str::trim)
            .unwrap_or("")
            .to_string();
        let annotation = it
            .annotation
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        jobs.push(DownloadJob {
            url,
            src_url,
            title,
            referer,
            tags,
            page_url,
            annotation,
        });
    }

    let name_lock = Mutex::new(());
    let dest_dir = staging.path.clone();

    let run_one = |job: &DownloadJob| -> DownloadOutcome {
        match download_single(
            &job.src_url,
            &dest_dir,
            Some(&job.title),
            job.referer.as_deref(),
            timeout_secs,
            MAX_BYTES,
            &name_lock,
        ) {
            Ok(path) => DownloadOutcome::Ok {
                path,
                was_enlarged: job.src_url != job.url,
                url: job.url.clone(),
                tags: job.tags.clone(),
                page_url: job.page_url.clone(),
                annotation: job.annotation.clone(),
            },
            Err(e1) => {
                if job.src_url != job.url {
                    match download_single(
                        &job.url,
                        &dest_dir,
                        Some(&job.title),
                        job.referer.as_deref(),
                        timeout_secs,
                        MAX_BYTES,
                        &name_lock,
                    ) {
                        Ok(path) => DownloadOutcome::Fallback {
                            path,
                            reason: e1,
                            url: job.url.clone(),
                            tags: job.tags.clone(),
                            page_url: job.page_url.clone(),
                            annotation: job.annotation.clone(),
                        },
                        Err(e2) => DownloadOutcome::Skip {
                            url: job.url.clone(),
                            reason: e2,
                        },
                    }
                } else {
                    DownloadOutcome::Skip {
                        url: job.url.clone(),
                        reason: e1,
                    }
                }
            }
        }
    };

    let outcomes: Vec<DownloadOutcome> = if jobs.len() > 1 {
        let workers = COLLECT_WORKERS.min(jobs.len());
        let pool = rayon::ThreadPoolBuilder::new()
            .num_threads(workers)
            .build()
            .map_err(|e| format!("创建下载线程池失败：{e}"))?;
        use rayon::prelude::*;
        pool.install(|| jobs.par_iter().map(run_one).collect())
    } else {
        jobs.iter().map(run_one).collect()
    };

    let mut downloaded = Vec::new();
    let mut fallback = Vec::new();
    let mut enlarged = 0usize;

    for oc in outcomes {
        match oc {
            DownloadOutcome::Ok {
                path,
                was_enlarged,
                url,
                tags,
                page_url,
                annotation,
            } => {
                if was_enlarged {
                    enlarged += 1;
                }
                downloaded.push(DownloadedItem {
                    staged_path: path,
                    original_url: url,
                    page_url,
                    tags,
                    annotation,
                });
            }
            DownloadOutcome::Fallback {
                path,
                reason,
                url,
                tags,
                page_url,
                annotation,
            } => {
                fallback.push(CollectFallback {
                    url: url.clone(),
                    reason,
                });
                downloaded.push(DownloadedItem {
                    staged_path: path,
                    original_url: url,
                    page_url,
                    tags,
                    annotation,
                });
            }
            DownloadOutcome::Skip { url, reason } => {
                skipped.push(json!({"url": url, "reason": reason}));
            }
        }
    }

    Ok(DownloadedBatch {
        _staging: staging,
        items: downloaded,
        skipped,
        fallback,
        matched,
        enlarged,
    })
}

fn build_item_import_override(it: &DownloadedItem) -> Value {
    let meta_url = if !it.page_url.is_empty() {
        it.page_url.as_str()
    } else {
        it.original_url.as_str()
    };
    let mut ov = serde_json::Map::new();
    ov.insert("url".to_string(), json!(meta_url));
    if let Some(ann) = it
        .annotation
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        ov.insert("annotation".to_string(), json!(ann));
    }
    Value::Object(ov)
}

/// Complete collect pipeline: downloads concurrently OUTSIDE locks, then groups by tags and
/// invokes `import_group(paths, folder_id, tags, overrides)` which runs inside the caller's
/// library write lock. Staging directory is unconditionally deleted on exit.
pub fn collect_with_importer<F>(
    state_dir: &Path,
    req: &CollectRequest,
    rules_file: Option<&Path>,
    existing_urls: Option<&HashSet<String>>,
    timeout_secs: Option<u64>,
    mut import_group: F,
) -> Result<CollectResult, String>
where
    F: FnMut(
        &[String],
        Option<&str>,
        &[String],
        &HashMap<String, Value>,
    ) -> WResult<Value>,
{
    let batch = download_batch(
        state_dir,
        &req.items,
        &req.tags,
        rules_file,
        existing_urls,
        timeout_secs.unwrap_or(DEFAULT_TIMEOUT_SECS),
    )?;

    // Group downloaded items by tag list while preserving order.
    let mut group_order: Vec<Vec<String>> = Vec::new();
    let mut group_map: HashMap<Vec<String>, Vec<&DownloadedItem>> = HashMap::new();
    for item in &batch.items {
        if !group_map.contains_key(&item.tags) {
            group_order.push(item.tags.clone());
        }
        group_map.entry(item.tags.clone()).or_default().push(item);
    }

    let mut total_imported = 0usize;
    let mut all_ids = Vec::new();
    let mut all_skipped = batch.skipped.clone();
    let mut all_notes = Vec::new();
    let mut url_to_id = Vec::new();
    let folder_opt = req
        .folder_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());

    for tkey in group_order {
        let Some(items_in_group) = group_map.get(&tkey) else {
            continue;
        };
        let mut paths = Vec::with_capacity(items_in_group.len());
        let mut overrides: HashMap<String, Value> = HashMap::new();
        for it in items_in_group {
            let ps = it.staged_path.to_string_lossy().into_owned();
            overrides.insert(ps.clone(), build_item_import_override(it));
            paths.push(ps);
        }
        let r = import_group(&paths, folder_opt, &tkey, &overrides)
            .map_err(|e| e.to_string())?;
        let grp_ids: Vec<String> = r
            .get("ids")
            .and_then(|v| v.as_array())
            .map(|a| {
                a.iter()
                    .filter_map(|x| x.as_str().map(str::to_string))
                    .collect()
            })
            .unwrap_or_default();
        total_imported += r
            .get("imported")
            .and_then(|v| v.as_u64())
            .map(|n| n as usize)
            .unwrap_or(grp_ids.len());

        // Map imported IDs back to original media URLs (excluding any paths reported as skipped).
        let skipped_paths: HashSet<String> = r
            .get("skipped")
            .and_then(|v| v.as_array())
            .map(|a| {
                a.iter()
                    .filter_map(|x| x.get("path").and_then(|p| p.as_str()).map(str::to_string))
                    .collect()
            })
            .unwrap_or_default();
        let succeeded_urls: Vec<&str> = items_in_group
            .iter()
            .filter(|it| !skipped_paths.contains(&it.staged_path.to_string_lossy().into_owned()))
            .map(|it| it.original_url.as_str())
            .collect();
        for (u, iid) in succeeded_urls.into_iter().zip(grp_ids.iter()) {
            url_to_id.push((u.to_string(), iid.clone()));
        }

        all_ids.extend(grp_ids);
        if let Some(arr) = r.get("skipped").and_then(|v| v.as_array()) {
            all_skipped.extend(arr.iter().cloned());
        }
        if let Some(arr) = r.get("notes").and_then(|v| v.as_array()) {
            for n in arr {
                if let Some(s) = n.as_str() {
                    all_notes.push(s.to_string());
                }
            }
        }
    }

    if !batch.fallback.is_empty() {
        let sample: Vec<&str> = batch
            .fallback
            .iter()
            .take(3)
            .map(|f| f.url.as_str())
            .collect();
        all_notes.push(format!(
            "有 {} 条用的是页面给的 URL（原图没拿到，画质可能不是原图）：{}",
            batch.fallback.len(),
            sample.join("；")
        ));
    }

    Ok(CollectResult {
        imported: total_imported,
        ids: all_ids,
        skipped: all_skipped,
        notes: all_notes,
        folder: folder_opt.map(str::to_string),
        matched: batch.matched,
        enlarged: batch.enlarged,
        fallback: batch.fallback,
        url_to_id,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ext_detection_url_mime_and_magic() {
        assert_eq!(ext_for("https://a.com/pic.png?w=100", "", b""), ".png");
        assert_eq!(ext_for("https://a.com/download", "image/webp", b""), ".webp");
        assert_eq!(
            ext_for("https://a.com/blob", "application/octet-stream", b"\x89PNG\r\n\x1a\n1234"),
            ".png"
        );
        assert_eq!(
            ext_for("https://a.com/blob", "", b"<svg viewBox=\"0 0 10 10\"></svg>"),
            ".svg"
        );
        assert_eq!(ext_for("https://a.com/unknown", "", b"random"), ".bin");
    }

    #[test]
    fn temp_dir_guard_cleans_up_on_drop() {
        let base = std::env::temp_dir().join(format!("trove_collect_drop_{}", std::process::id()));
        let created;
        {
            let g = TempDirGuard::create_under(&base).unwrap();
            created = g.path.clone();
            assert!(created.is_dir());
            fs::write(created.join("f.tmp"), b"abc").unwrap();
        }
        assert!(!created.exists());
        let _ = fs::remove_dir_all(&base);
    }

    #[test]
    fn collect_item_annotation_deserializes_and_passes_into_import_overrides() {
        let req: CollectRequest = serde_json::from_str(
            r#"{
                "items": [
                    {
                        "url": "https://cdn.midjourney.com/abc/0_0.png",
                        "title": "MJ Prompt Shot",
                        "pageUrl": "https://www.midjourney.com/jobs/abc",
                        "annotation": "cyberpunk rain alley --ar 16:9 --v 6.1",
                        "tags": ["midjourney"]
                    },
                    {
                        "url": "https://pbs.twimg.com/media/xyz.jpg",
                        "note": "Tweet caption text"
                    }
                ]
            }"#,
        )
        .unwrap();
        assert_eq!(req.items.len(), 2);
        assert_eq!(
            req.items[0].annotation.as_deref(),
            Some("cyberpunk rain alley --ar 16:9 --v 6.1")
        );
        assert_eq!(req.items[1].annotation.as_deref(), Some("Tweet caption text"));

        let item_with_ann = DownloadedItem {
            staged_path: PathBuf::from("/tmp/mj.png"),
            original_url: req.items[0].url.clone(),
            page_url: req.items[0].page_url.clone().unwrap_or_default(),
            tags: req.items[0].tags.clone(),
            annotation: req.items[0].annotation.clone(),
        };
        let ov = build_item_import_override(&item_with_ann);
        assert_eq!(ov["url"], "https://www.midjourney.com/jobs/abc");
        assert_eq!(ov["annotation"], "cyberpunk rain alley --ar 16:9 --v 6.1");

        let item_blank_ann = DownloadedItem {
            staged_path: PathBuf::from("/tmp/plain.png"),
            original_url: "https://example.com/a.png".into(),
            page_url: String::new(),
            tags: vec![],
            annotation: Some("   ".into()),
        };
        let ov2 = build_item_import_override(&item_blank_ann);
        assert_eq!(ov2["url"], "https://example.com/a.png");
        assert!(ov2.get("annotation").is_none());
    }

    #[test]
    fn wave1a_merge_bounded_collected_urls_dedups_and_evicts_oldest() {
        let existing = vec![
            ("https://cdn.example.com/1.jpg".to_string(), "ID1".to_string()),
            ("https://cdn.example.com/2.jpg".to_string(), "ID2".to_string()),
        ];
        let ledger = merge_bounded_collected_urls(
            &existing,
            &[
                ("https://cdn.example.com/1.jpg".into(), "ID1_NEW".into()),
                ("https://cdn.example.com/3.jpg".into(), "ID3".into()),
                ("https://cdn.example.com/4.jpg".into(), "ID4".into()),
            ],
            3,
        );
        assert_eq!(ledger.len(), 3);
        // Oldest ("2.jpg") evicted; "1.jpg" refreshed with ID1_NEW, followed by 3.jpg and 4.jpg
        assert_eq!(
            ledger,
            vec![
                ("https://cdn.example.com/1.jpg".to_string(), "ID1_NEW".to_string()),
                ("https://cdn.example.com/3.jpg".to_string(), "ID3".to_string()),
                ("https://cdn.example.com/4.jpg".to_string(), "ID4".to_string()),
            ]
        );
    }

    #[test]
    fn v095_collect_ext_ssot_covers_184_creative_exts_and_blocks_executables() {
        // Every non-empty entry in `trove_types::KNOWN_EXT_TABLE` (184 slots, 183 exts) must be accepted.
        assert!(trove_types::KNOWN_EXT_TABLE.len() >= 184);
        for &ext in trove_types::KNOWN_EXT_TABLE.iter().skip(1) {
            assert!(
                is_allowed_collect_ext(ext),
                "KNOWN_EXT_TABLE entry `.{ext}` must be allowed by collect SSoT"
            );
        }

        // High-value non-image creative assets must never degrade to `.bin`
        for (url, expected) in [
            ("https://cdn.example.com/sfx/rain.wav?dl=1", ".wav"),
            ("https://cdn.example.com/sfx/loop.flac", ".flac"),
            ("https://cdn.example.com/sfx/theme.mp3", ".mp3"),
            ("https://cdn.example.com/models/hero.glb", ".glb"),
            ("https://cdn.example.com/models/hero.usdz", ".usdz"),
            ("https://cdn.example.com/models/mesh.obj", ".obj"),
            ("https://cdn.example.com/env/studio.hdr", ".hdr"),
            ("https://cdn.example.com/render/pass.exr", ".exr"),
            ("https://cdn.example.com/fonts/Inter.woff2", ".woff2"),
            ("https://cdn.example.com/fonts/Inter.otf", ".otf"),
            ("https://cdn.example.com/luts/kodak.cube", ".cube"),
            ("https://cdn.example.com/design/keyart.psd", ".psd"),
            ("https://cdn.example.com/design/ui.fig", ".fig"),
            ("https://cdn.example.com/design/brand.ai", ".ai"),
            ("https://cdn.example.com/shaders/bloom.wgsl", ".wgsl"),
            ("https://cdn.example.com/pack/icons.zip", ".zip"),
        ] {
            assert_eq!(ext_for(url, "", b""), expected, "url={url}");
        }

        // Executable blacklist must always be hard-rejected
        for &bad in trove_types::REJECTED_EXECUTABLE_EXTS {
            assert!(
                !is_allowed_collect_ext(bad),
                "executable `.{bad}` must be rejected"
            );
            let url = format!("https://cdn.example.com/payload.{bad}");
            assert_eq!(ext_for(&url, "", b"random"), ".bin", "bad url={url}");
        }

        // MIME & magic sniffing for newly covered creative formats + web-wrapper override
        assert_eq!(ext_for("https://a.com/dl", "audio/wav; charset=binary", b""), ".wav");
        assert_eq!(ext_for("https://a.com/dl", "model/gltf-binary", b""), ".glb");
        assert_eq!(ext_for("https://a.com/dl", "font/woff2", b""), ".woff2");
        assert_eq!(ext_for("https://a.com/dl", "", b"glTF\x02\x00\x00\x00"), ".glb");
        assert_eq!(ext_for("https://a.com/dl", "", b"RIFF\x24\x00\x00\x00WAVEfmt "), ".wav");
        assert_eq!(ext_for("https://a.com/dl", "", b"8BPS\x00\x01"), ".psd");
        assert_eq!(
            ext_for("https://a.com/view.html", "image/png", b"\x89PNG\r\n\x1a\n"),
            ".png"
        );
        assert_eq!(
            ext_for("https://a.com/article.html", "text/html; charset=utf-8", b"<!doctype html>"),
            ".html"
        );
    }
}
