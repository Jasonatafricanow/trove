//! Pure-Rust read-only ZIP / ZIP64 container inspector with fail-closed zip-slip,
//! Unix symlink, and four-tier decompression-bomb circuit breakers.
//!
//! Shared across Phase 1–4 ZIP-packaged formats (`.procreate`, `.sketch`, `.fig`, `.kra`,
//! `.brushset`, `.lottie`, `.epub`, `.cbz`, `.docx`, `.zip`) using workspace-existing
//! `flate2` (pure-Rust backend) and `crc32fast` (`+0 KiB` external deps).

use crc32fast::Hasher as Crc32Hasher;
use flate2::read::DeflateDecoder;
use serde::{Deserialize, Serialize};
use std::fmt;
use std::fs::File;
use std::io::{self, Cursor, Read, Seek, SeekFrom};
use std::path::Path;

const ZIP_LOCAL_SIG: u32 = 0x0403_4B50;
const ZIP_CD_SIG: u32 = 0x0201_4B50;
const ZIP_EOCD_SIG: u32 = 0x0605_4B50;
const ZIP64_EOCD_SIG: u32 = 0x0606_4B50;
const ZIP64_EOCD_LOC_SIG: u32 = 0x0706_4B50;
const ZIP64_EXTRA_ID: u16 = 0x0001;

/// Tier 1 circuit breaker: maximum central directory entry count.
pub const MAX_ZIP_ENTRIES: usize = 65_536;
/// Tier 2 circuit breaker: maximum central directory byte length (16 MiB).
pub const MAX_ZIP_CD_BYTES: u64 = 16 * 1024 * 1024;
/// Tier 3a circuit breaker: maximum single extracted preview image size (16 MiB).
pub const MAX_ZIP_PREVIEW_BYTES: usize = 16 * 1024 * 1024;
/// Tier 3b circuit breaker: maximum single extracted metadata/JSON/plist/XML size (2 MiB).
pub const MAX_ZIP_META_BYTES: usize = 2 * 1024 * 1024;
/// Tier 4 circuit breaker: maximum `uncompressed / compressed` inflation ratio once output exceeds 4 MiB.
pub const MAX_DECOMPRESSION_RATIO: u64 = 100;
/// Minimum extracted byte count before enforcing `MAX_DECOMPRESSION_RATIO`.
pub const RATIO_CHECK_MIN_BYTES: u64 = 4 * 1024 * 1024;

const STREAM_CHUNK_BYTES: usize = 16 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum ZipProbeError {
    Io(String),
    InvalidArchive(String),
    TooManyEntries { count: u64, limit: usize },
    CentralDirectoryTooLarge { size: u64, limit: u64 },
    UnsafePath(String),
    UnsafeSymlink(String),
    EncryptedEntry(String),
    UnsupportedCompression { name: String, method: u16 },
    EntryTooLarge { name: String, size: u64, limit: usize },
    DecompressionBomb { name: String, out_bytes: u64, in_bytes: u64 },
    CorruptEntry(String),
}

impl fmt::Display for ZipProbeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Io(m) => write!(f, "zip io error: {m}"),
            Self::InvalidArchive(m) => write!(f, "invalid zip archive: {m}"),
            Self::TooManyEntries { count, limit } => {
                write!(f, "zip entry count {count} exceeds safety limit {limit}")
            }
            Self::CentralDirectoryTooLarge { size, limit } => {
                write!(f, "zip central directory size {size} exceeds limit {limit}")
            }
            Self::UnsafePath(p) => write!(f, "fail-closed zip-slip path rejected: {p}"),
            Self::UnsafeSymlink(p) => write!(f, "fail-closed zip symlink rejected: {p}"),
            Self::EncryptedEntry(p) => write!(f, "encrypted zip entry unsupported: {p}"),
            Self::UnsupportedCompression { name, method } => {
                write!(f, "unsupported zip compression method {method} for {name}")
            }
            Self::EntryTooLarge { name, size, limit } => {
                write!(f, "zip entry {name} ({size} bytes) exceeds limit {limit}")
            }
            Self::DecompressionBomb {
                name,
                out_bytes,
                in_bytes,
            } => write!(
                f,
                "decompression bomb aborted for {name} (out={out_bytes}, in={in_bytes})"
            ),
            Self::CorruptEntry(m) => write!(f, "corrupt zip entry: {m}"),
        }
    }
}

impl std::error::Error for ZipProbeError {}

impl From<io::Error> for ZipProbeError {
    fn from(e: io::Error) -> Self {
        Self::Io(e.to_string())
    }
}

/// Metadata for a single validated entry inside a ZIP / ZIP64 archive.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ZipEntryMeta {
    pub name: String,
    pub is_dir: bool,
    pub method: u16,
    pub flags: u16,
    pub crc32: u32,
    pub compressed_size: u64,
    pub uncompressed_size: u64,
    pub local_header_offset: u64,
}

impl ZipEntryMeta {
    #[inline]
    pub fn is_encrypted(&self) -> bool {
        (self.flags & 0x0001) != 0
    }
}

/// Fail-closed archive path sanitizer (mirrors `trovepack.rs` zip-slip guard):
/// rejects absolute paths, backslashes, Windows drive prefixes, NUL/control bytes,
/// `.` and `..` path traversal segments.
pub fn normalize_safe_zip_path(raw: &str) -> Result<(String, bool), ZipProbeError> {
    if raw.is_empty() {
        return Err(ZipProbeError::UnsafePath("<empty>".into()));
    }
    if raw.bytes().any(|b| b < 0x20 || b == 0x7F) {
        return Err(ZipProbeError::UnsafePath(raw.to_string()));
    }
    if raw.contains('\\') || raw.starts_with('/') {
        return Err(ZipProbeError::UnsafePath(raw.to_string()));
    }
    let is_dir = raw.ends_with('/');
    let trimmed = raw.trim_end_matches('/');
    if trimmed.is_empty() {
        return Err(ZipProbeError::UnsafePath(raw.to_string()));
    }
    let mut clean_parts: Vec<&str> = Vec::new();
    for seg in trimmed.split('/') {
        if seg.is_empty() || seg == "." || seg == ".." {
            return Err(ZipProbeError::UnsafePath(raw.to_string()));
        }
        // Reject Windows drive prefix like `C:` on first segment.
        if clean_parts.is_empty() && seg.len() >= 2 && seg.as_bytes()[1] == b':' {
            return Err(ZipProbeError::UnsafePath(raw.to_string()));
        }
        clean_parts.push(seg);
    }
    Ok((clean_parts.join("/"), is_dir))
}

#[inline]
fn is_unix_symlink_attr(version_made_by: u16, external_attrs: u32) -> bool {
    let host_os = (version_made_by >> 8) as u8;
    let unix_mode = (external_attrs >> 16) & 0o170000;
    // Unix (3) or macOS (19) host OS, or any entry explicitly bearing POSIX S_IFLNK mode bits.
    (host_os == 3 || host_os == 19 || unix_mode != 0) && unix_mode == 0o120000
}

#[inline]
fn le_u16(b: &[u8], off: usize) -> Result<u16, ZipProbeError> {
    let s = b
        .get(off..off + 2)
        .ok_or_else(|| ZipProbeError::InvalidArchive("truncated u16".into()))?;
    Ok(u16::from_le_bytes([s[0], s[1]]))
}

#[inline]
fn le_u32(b: &[u8], off: usize) -> Result<u32, ZipProbeError> {
    let s = b
        .get(off..off + 4)
        .ok_or_else(|| ZipProbeError::InvalidArchive("truncated u32".into()))?;
    Ok(u32::from_le_bytes([s[0], s[1], s[2], s[3]]))
}

#[inline]
fn le_u64(b: &[u8], off: usize) -> Result<u64, ZipProbeError> {
    let s = b
        .get(off..off + 8)
        .ok_or_else(|| ZipProbeError::InvalidArchive("truncated u64".into()))?;
    Ok(u64::from_le_bytes([
        s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7],
    ]))
}

/// Validated read-only Central Directory index of a ZIP / ZIP64 file.
#[derive(Debug, Clone)]
pub struct ZipArchiveIndex {
    entries: Vec<ZipEntryMeta>,
    total_uncompressed_bytes: u64,
    total_compressed_bytes: u64,
}

impl ZipArchiveIndex {
    /// Open a ZIP archive on disk and parse + security-validate its Central Directory.
    pub fn open(path: &Path) -> Result<Self, ZipProbeError> {
        let mut f = File::open(path)?;
        Self::from_reader(&mut f)
    }

    /// Parse and security-validate a ZIP archive from an in-memory byte slice.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self, ZipProbeError> {
        let mut cur = Cursor::new(bytes);
        Self::from_reader(&mut cur)
    }

    /// Parse and security-validate a ZIP / ZIP64 Central Directory from any `Read + Seek` source.
    pub fn from_reader<R: Read + Seek>(reader: &mut R) -> Result<Self, ZipProbeError> {
        let file_len = reader.seek(SeekFrom::End(0))?;
        if file_len < 22 {
            return Err(ZipProbeError::InvalidArchive("file shorter than EOCD".into()));
        }

        // Locate EOCD signature within tail `min(file_len, 65_557)` bytes.
        let tail_len = file_len.min(65_557) as usize;
        let tail_start = file_len - (tail_len as u64);
        reader.seek(SeekFrom::Start(tail_start))?;
        let mut tail = vec![0u8; tail_len];
        reader.read_exact(&mut tail)?;

        let mut eocd_rel: Option<usize> = None;
        let max_pos = tail.len().saturating_sub(22);
        for i in (0..=max_pos).rev() {
            if tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06
            {
                let comment_len = u16::from_le_bytes([tail[i + 20], tail[i + 21]]) as usize;
                if i + 22 + comment_len == tail.len() {
                    eocd_rel = Some(i);
                    break;
                }
            }
        }
        let eocd_pos_in_tail =
            eocd_rel.ok_or_else(|| ZipProbeError::InvalidArchive("EOCD not found".into()))?;
        let eocd_abs = tail_start + (eocd_pos_in_tail as u64);
        let eocd = &tail[eocd_pos_in_tail..eocd_pos_in_tail + 22];
        if le_u32(eocd, 0)? != ZIP_EOCD_SIG {
            return Err(ZipProbeError::InvalidArchive("bad EOCD sig".into()));
        }

        let mut total_entries = le_u16(eocd, 10)? as u64;
        let mut cd_size = le_u32(eocd, 12)? as u64;
        let mut cd_offset = le_u32(eocd, 16)? as u64;

        // Check ZIP64 EOCD Locator immediately preceding EOCD (20 bytes) when sentinel values appear.
        let need_zip64 = total_entries == 0xFFFF
            || cd_size == 0xFFFF_FFFF
            || cd_offset == 0xFFFF_FFFF;
        if eocd_abs >= 20 {
            let mut loc = [0u8; 20];
            reader.seek(SeekFrom::Start(eocd_abs - 20))?;
            if reader.read_exact(&mut loc).is_ok() && le_u32(&loc, 0)? == ZIP64_EOCD_LOC_SIG {
                let z64_off = le_u64(&loc, 8)?;
                if z64_off.checked_add(56).is_some_and(|e| e <= file_len) {
                    reader.seek(SeekFrom::Start(z64_off))?;
                    let mut z64 = [0u8; 56];
                    reader.read_exact(&mut z64)?;
                    if le_u32(&z64, 0)? == ZIP64_EOCD_SIG {
                        total_entries = le_u64(&z64, 32)?;
                        cd_size = le_u64(&z64, 40)?;
                        cd_offset = le_u64(&z64, 48)?;
                    }
                }
            } else if need_zip64 {
                return Err(ZipProbeError::InvalidArchive(
                    "ZIP64 sentinel present without valid ZIP64 locator".into(),
                ));
            }
        } else if need_zip64 {
            return Err(ZipProbeError::InvalidArchive(
                "ZIP64 sentinel present in truncated archive".into(),
            ));
        }

        // Enforce Tier 1 & Tier 2 circuit breakers BEFORE allocating Central Directory buffer.
        if total_entries > MAX_ZIP_ENTRIES as u64 {
            return Err(ZipProbeError::TooManyEntries {
                count: total_entries,
                limit: MAX_ZIP_ENTRIES,
            });
        }
        if cd_size > MAX_ZIP_CD_BYTES {
            return Err(ZipProbeError::CentralDirectoryTooLarge {
                size: cd_size,
                limit: MAX_ZIP_CD_BYTES,
            });
        }
        let cd_end = cd_offset
            .checked_add(cd_size)
            .ok_or_else(|| ZipProbeError::InvalidArchive("CD offset overflow".into()))?;
        if cd_end > file_len {
            return Err(ZipProbeError::InvalidArchive(
                "central directory extends past EOF".into(),
            ));
        }

        reader.seek(SeekFrom::Start(cd_offset))?;
        let mut cd_buf = vec![0u8; cd_size as usize];
        reader.read_exact(&mut cd_buf)?;

        let mut entries = Vec::with_capacity((total_entries as usize).min(4096));
        let mut total_uncompressed_bytes = 0u64;
        let mut total_compressed_bytes = 0u64;
        let mut pos = 0usize;

        while pos < cd_buf.len() {
            if entries.len() >= MAX_ZIP_ENTRIES {
                return Err(ZipProbeError::TooManyEntries {
                    count: entries.len() as u64 + 1,
                    limit: MAX_ZIP_ENTRIES,
                });
            }
            if pos + 46 > cd_buf.len() {
                return Err(ZipProbeError::InvalidArchive(
                    "truncated CD header".into(),
                ));
            }
            let sig = le_u32(&cd_buf, pos)?;
            if sig != ZIP_CD_SIG {
                return Err(ZipProbeError::InvalidArchive(format!(
                    "bad CD entry signature 0x{sig:08x}"
                )));
            }
            let version_made_by = le_u16(&cd_buf, pos + 4)?;
            let flags = le_u16(&cd_buf, pos + 8)?;
            let method = le_u16(&cd_buf, pos + 10)?;
            let crc32 = le_u32(&cd_buf, pos + 16)?;
            let mut comp_size = le_u32(&cd_buf, pos + 20)? as u64;
            let mut uncomp_size = le_u32(&cd_buf, pos + 24)? as u64;
            let fname_len = le_u16(&cd_buf, pos + 28)? as usize;
            let extra_len = le_u16(&cd_buf, pos + 30)? as usize;
            let comment_len = le_u16(&cd_buf, pos + 32)? as usize;
            let external_attrs = le_u32(&cd_buf, pos + 38)?;
            let mut local_off = le_u32(&cd_buf, pos + 42)? as u64;

            let name_start = pos + 46;
            let extra_start = name_start
                .checked_add(fname_len)
                .ok_or_else(|| ZipProbeError::InvalidArchive("CD fname overflow".into()))?;
            let comment_start = extra_start
                .checked_add(extra_len)
                .ok_or_else(|| ZipProbeError::InvalidArchive("CD extra overflow".into()))?;
            let next_pos = comment_start
                .checked_add(comment_len)
                .ok_or_else(|| ZipProbeError::InvalidArchive("CD comment overflow".into()))?;
            if next_pos > cd_buf.len() {
                return Err(ZipProbeError::InvalidArchive(
                    "CD entry extends past central directory".into(),
                ));
            }

            let raw_name = String::from_utf8_lossy(&cd_buf[name_start..extra_start]).into_owned();
            // Fail-closed: reject Unix symlinks BEFORE trusting entry.
            if is_unix_symlink_attr(version_made_by, external_attrs) {
                return Err(ZipProbeError::UnsafeSymlink(raw_name));
            }
            let (clean_name, is_dir) = normalize_safe_zip_path(&raw_name)?;

            // Parse ZIP64 extra field (0x0001) if any 32-bit field is sentinel 0xFFFF_FFFF.
            if uncomp_size == 0xFFFF_FFFF
                || comp_size == 0xFFFF_FFFF
                || local_off == 0xFFFF_FFFF
            {
                let extra = &cd_buf[extra_start..comment_start];
                let mut ep = 0usize;
                while ep + 4 <= extra.len() {
                    let eid = le_u16(extra, ep)?;
                    let esz = le_u16(extra, ep + 2)? as usize;
                    let edata_start = ep + 4;
                    let edata_end = edata_start.saturating_add(esz).min(extra.len());
                    if eid == ZIP64_EXTRA_ID {
                        let mut zpos = edata_start;
                        if uncomp_size == 0xFFFF_FFFF && zpos + 8 <= edata_end {
                            uncomp_size = le_u64(extra, zpos)?;
                            zpos += 8;
                        }
                        if comp_size == 0xFFFF_FFFF && zpos + 8 <= edata_end {
                            comp_size = le_u64(extra, zpos)?;
                            zpos += 8;
                        }
                        if local_off == 0xFFFF_FFFF && zpos + 8 <= edata_end {
                            local_off = le_u64(extra, zpos)?;
                        }
                        break;
                    }
                    ep = edata_end;
                }
            }

            if local_off >= file_len {
                return Err(ZipProbeError::InvalidArchive(format!(
                    "local header offset past EOF for {clean_name}"
                )));
            }

            total_uncompressed_bytes = total_uncompressed_bytes.saturating_add(uncomp_size);
            total_compressed_bytes = total_compressed_bytes.saturating_add(comp_size);

            entries.push(ZipEntryMeta {
                name: clean_name,
                is_dir,
                method,
                flags,
                crc32,
                compressed_size: comp_size,
                uncompressed_size: uncomp_size,
                local_header_offset: local_off,
            });
            pos = next_pos;
        }

        Ok(Self {
            entries,
            total_uncompressed_bytes,
            total_compressed_bytes,
        })
    }

    pub fn entries(&self) -> &[ZipEntryMeta] {
        &self.entries
    }

    pub fn file_count(&self) -> usize {
        self.entries.iter().filter(|e| !e.is_dir).count()
    }

    pub fn total_uncompressed_bytes(&self) -> u64 {
        self.total_uncompressed_bytes
    }

    pub fn total_compressed_bytes(&self) -> u64 {
        self.total_compressed_bytes
    }

    pub fn find(&self, name: &str) -> Option<&ZipEntryMeta> {
        let target = name.trim_matches('/');
        self.entries.iter().find(|e| !e.is_dir && e.name == target)
    }

    pub fn find_ignore_case(&self, name: &str) -> Option<&ZipEntryMeta> {
        let target = name.trim_matches('/');
        self.entries
            .iter()
            .find(|e| !e.is_dir && e.name.eq_ignore_ascii_case(target))
    }

    pub fn has_prefix(&self, prefix: &str) -> bool {
        let p = prefix.trim_start_matches('/');
        self.entries.iter().any(|e| e.name.starts_with(p))
    }

    pub fn list_entry_names(&self, limit: usize) -> Vec<String> {
        self.entries
            .iter()
            .filter(|e| !e.is_dir)
            .take(limit)
            .map(|e| e.name.clone())
            .collect()
    }

    /// Safely read a single entry from an open `Read + Seek` archive with strict byte cap,
    /// streaming ratio bomb abort (`out/in > 100 && out > 4 MiB`), and CRC-32 verification.
    pub fn read_entry_from_reader<R: Read + Seek>(
        &self,
        reader: &mut R,
        entry: &ZipEntryMeta,
        max_bytes: usize,
    ) -> Result<Vec<u8>, ZipProbeError> {
        if entry.is_dir {
            return Ok(Vec::new());
        }
        if entry.is_encrypted() {
            return Err(ZipProbeError::EncryptedEntry(entry.name.clone()));
        }
        if entry.uncompressed_size > max_bytes as u64 {
            return Err(ZipProbeError::EntryTooLarge {
                name: entry.name.clone(),
                size: entry.uncompressed_size,
                limit: max_bytes,
            });
        }
        // Header-level Tier 4 bomb pre-check before touching inflater.
        if entry.uncompressed_size > RATIO_CHECK_MIN_BYTES
            && entry.uncompressed_size
                > entry
                    .compressed_size
                    .max(1)
                    .saturating_mul(MAX_DECOMPRESSION_RATIO)
        {
            return Err(ZipProbeError::DecompressionBomb {
                name: entry.name.clone(),
                out_bytes: entry.uncompressed_size,
                in_bytes: entry.compressed_size,
            });
        }

        let file_len = reader.seek(SeekFrom::End(0))?;
        if entry.local_header_offset.checked_add(30).is_none_or(|e| e > file_len) {
            return Err(ZipProbeError::CorruptEntry(format!(
                "local header past EOF for {}",
                entry.name
            )));
        }
        reader.seek(SeekFrom::Start(entry.local_header_offset))?;
        let mut lfh = [0u8; 30];
        reader.read_exact(&mut lfh)?;
        if le_u32(&lfh, 0)? != ZIP_LOCAL_SIG {
            return Err(ZipProbeError::CorruptEntry(format!(
                "bad local header sig for {}",
                entry.name
            )));
        }
        let fname_len = le_u16(&lfh, 26)? as u64;
        let extra_len = le_u16(&lfh, 28)? as u64;
        let data_start = entry
            .local_header_offset
            .checked_add(30)
            .and_then(|v| v.checked_add(fname_len))
            .and_then(|v| v.checked_add(extra_len))
            .ok_or_else(|| ZipProbeError::CorruptEntry("local data offset overflow".into()))?;
        let data_end = data_start
            .checked_add(entry.compressed_size)
            .ok_or_else(|| ZipProbeError::CorruptEntry("compressed size overflow".into()))?;
        if data_end > file_len {
            return Err(ZipProbeError::CorruptEntry(format!(
                "entry payload past EOF for {}",
                entry.name
            )));
        }

        reader.seek(SeekFrom::Start(data_start))?;
        let mut bounded_raw = reader.take(entry.compressed_size);
        let mut out = Vec::with_capacity((entry.uncompressed_size as usize).min(max_bytes).min(262_144));
        let mut hasher = Crc32Hasher::new();
        let mut chunk = [0u8; STREAM_CHUNK_BYTES];

        match entry.method {
            0 => {
                // Stored (uncompressed)
                loop {
                    let n = bounded_raw.read(&mut chunk)?;
                    if n == 0 {
                        break;
                    }
                    let next_len = out.len().saturating_add(n);
                    if next_len > max_bytes {
                        return Err(ZipProbeError::EntryTooLarge {
                            name: entry.name.clone(),
                            size: next_len as u64,
                            limit: max_bytes,
                        });
                    }
                    hasher.update(&chunk[..n]);
                    out.extend_from_slice(&chunk[..n]);
                }
            }
            8 => {
                // Deflate with live streaming decompression-bomb enforcement
                let mut decoder = DeflateDecoder::new(bounded_raw);
                let comp_floor = entry.compressed_size.max(1);
                loop {
                    let n = decoder.read(&mut chunk)?;
                    if n == 0 {
                        break;
                    }
                    let next_len = out.len().saturating_add(n) as u64;
                    if next_len > max_bytes as u64 {
                        return Err(ZipProbeError::EntryTooLarge {
                            name: entry.name.clone(),
                            size: next_len,
                            limit: max_bytes,
                        });
                    }
                    if next_len > RATIO_CHECK_MIN_BYTES
                        && next_len > comp_floor.saturating_mul(MAX_DECOMPRESSION_RATIO)
                    {
                        return Err(ZipProbeError::DecompressionBomb {
                            name: entry.name.clone(),
                            out_bytes: next_len,
                            in_bytes: entry.compressed_size,
                        });
                    }
                    hasher.update(&chunk[..n]);
                    out.extend_from_slice(&chunk[..n]);
                }
            }
            other => {
                return Err(ZipProbeError::UnsupportedCompression {
                    name: entry.name.clone(),
                    method: other,
                });
            }
        }

        if out.len() as u64 != entry.uncompressed_size {
            return Err(ZipProbeError::CorruptEntry(format!(
                "size mismatch for {} (got {}, expected {})",
                entry.name,
                out.len(),
                entry.uncompressed_size
            )));
        }
        let actual_crc = hasher.finalize();
        if (entry.crc32 != 0 || !out.is_empty()) && actual_crc != entry.crc32 {
            return Err(ZipProbeError::CorruptEntry(format!(
                "crc32 mismatch for {} (got 0x{:08x}, expected 0x{:08x})",
                entry.name, actual_crc, entry.crc32
            )));
        }

        Ok(out)
    }

    /// Streaming bounded extraction directly into `writer` (default cap up to `256 MiB` for
    /// user-initiated `archive.extract_entry`), enforcing live 4-tier bomb ratio + exact size + CRC32
    /// without buffering the entire output in RAM.
    pub fn extract_entry_to_writer<R: Read + Seek, W: std::io::Write>(
        &self,
        reader: &mut R,
        entry: &ZipEntryMeta,
        writer: &mut W,
        max_bytes: usize,
    ) -> Result<u64, ZipProbeError> {
        if entry.is_dir {
            return Ok(0);
        }
        if entry.is_encrypted() {
            return Err(ZipProbeError::EncryptedEntry(entry.name.clone()));
        }
        if entry.uncompressed_size > max_bytes as u64 {
            return Err(ZipProbeError::EntryTooLarge {
                name: entry.name.clone(),
                size: entry.uncompressed_size,
                limit: max_bytes,
            });
        }
        if entry.uncompressed_size > RATIO_CHECK_MIN_BYTES
            && entry.uncompressed_size
                > entry
                    .compressed_size
                    .max(1)
                    .saturating_mul(MAX_DECOMPRESSION_RATIO)
        {
            return Err(ZipProbeError::DecompressionBomb {
                name: entry.name.clone(),
                out_bytes: entry.uncompressed_size,
                in_bytes: entry.compressed_size,
            });
        }

        let file_len = reader.seek(SeekFrom::End(0))?;
        if entry.local_header_offset.saturating_add(30) > file_len {
            return Err(ZipProbeError::CorruptEntry(format!(
                "local header past EOF for {}",
                entry.name
            )));
        }
        reader.seek(SeekFrom::Start(entry.local_header_offset))?;
        let mut lfh = [0u8; 30];
        reader.read_exact(&mut lfh)?;
        if &lfh[0..4] != b"PK\x03\x04" {
            return Err(ZipProbeError::CorruptEntry(format!(
                "missing local header for {}",
                entry.name
            )));
        }
        let lfh_flags = u16::from_le_bytes([lfh[6], lfh[7]]);
        if (lfh_flags & 0x0001) != 0 {
            return Err(ZipProbeError::EncryptedEntry(entry.name.clone()));
        }
        let name_len = u16::from_le_bytes([lfh[26], lfh[27]]) as u64;
        let extra_len = u16::from_le_bytes([lfh[28], lfh[29]]) as u64;
        let data_start = entry
            .local_header_offset
            .checked_add(30)
            .and_then(|v| v.checked_add(name_len))
            .and_then(|v| v.checked_add(extra_len))
            .ok_or_else(|| ZipProbeError::CorruptEntry(entry.name.clone()))?;
        if data_start.saturating_add(entry.compressed_size) > file_len {
            return Err(ZipProbeError::CorruptEntry(format!(
                "entry payload past EOF for {}",
                entry.name
            )));
        }

        reader.seek(SeekFrom::Start(data_start))?;
        let mut bounded_raw = reader.take(entry.compressed_size);
        let mut hasher = Crc32Hasher::new();
        let mut chunk = [0u8; STREAM_CHUNK_BYTES];
        let mut total_written: u64 = 0;

        match entry.method {
            0 => loop {
                let n = bounded_raw.read(&mut chunk)?;
                if n == 0 {
                    break;
                }
                let next_len = total_written.saturating_add(n as u64);
                if next_len > max_bytes as u64 {
                    return Err(ZipProbeError::EntryTooLarge {
                        name: entry.name.clone(),
                        size: next_len,
                        limit: max_bytes,
                    });
                }
                hasher.update(&chunk[..n]);
                writer.write_all(&chunk[..n])?;
                total_written = next_len;
            },
            8 => {
                let mut decoder = DeflateDecoder::new(bounded_raw);
                let comp_floor = entry.compressed_size.max(1);
                loop {
                    let n = decoder.read(&mut chunk)?;
                    if n == 0 {
                        break;
                    }
                    let next_len = total_written.saturating_add(n as u64);
                    if next_len > max_bytes as u64 {
                        return Err(ZipProbeError::EntryTooLarge {
                            name: entry.name.clone(),
                            size: next_len,
                            limit: max_bytes,
                        });
                    }
                    if next_len > RATIO_CHECK_MIN_BYTES
                        && next_len > comp_floor.saturating_mul(MAX_DECOMPRESSION_RATIO)
                    {
                        return Err(ZipProbeError::DecompressionBomb {
                            name: entry.name.clone(),
                            out_bytes: next_len,
                            in_bytes: entry.compressed_size,
                        });
                    }
                    hasher.update(&chunk[..n]);
                    writer.write_all(&chunk[..n])?;
                    total_written = next_len;
                }
            }
            other => {
                return Err(ZipProbeError::UnsupportedCompression {
                    name: entry.name.clone(),
                    method: other,
                });
            }
        }

        if total_written != entry.uncompressed_size {
            return Err(ZipProbeError::CorruptEntry(format!(
                "size mismatch for {} (got {}, expected {})",
                entry.name, total_written, entry.uncompressed_size
            )));
        }
        let actual_crc = hasher.finalize();
        if (entry.crc32 != 0 || total_written > 0) && actual_crc != entry.crc32 {
            return Err(ZipProbeError::CorruptEntry(format!(
                "crc32 mismatch for {} (got 0x{:08x}, expected 0x{:08x})",
                entry.name, actual_crc, entry.crc32
            )));
        }
        writer.flush()?;
        Ok(total_written)
    }

    pub fn read_entry_bounded(
        &self,
        path: &Path,
        entry: &ZipEntryMeta,
        max_bytes: usize,
    ) -> Result<Vec<u8>, ZipProbeError> {
        let mut f = File::open(path)?;
        self.read_entry_from_reader(&mut f, entry, max_bytes)
    }

    /// Read a metadata entry (`meta.json`, `Document.archive`, `maindoc.xml`, etc.) capped at `2 MiB`.
    pub fn read_meta_entry(
        &self,
        path: &Path,
        name: &str,
    ) -> Result<Option<Vec<u8>>, ZipProbeError> {
        let Some(entry) = self.find(name) else {
            return Ok(None);
        };
        self.read_entry_bounded(path, entry, MAX_ZIP_META_BYTES)
            .map(Some)
    }

    /// Read an embedded preview image (`QuickLook/Thumbnail.png`, `previews/preview.png`, etc.) capped at `16 MiB`.
    pub fn read_preview_entry(
        &self,
        path: &Path,
        name: &str,
    ) -> Result<Option<Vec<u8>>, ZipProbeError> {
        let Some(entry) = self.find(name) else {
            return Ok(None);
        };
        self.read_entry_bounded(path, entry, MAX_ZIP_PREVIEW_BYTES)
            .map(Some)
    }

    pub fn read_meta_entry_from_bytes(
        &self,
        archive_bytes: &[u8],
        name: &str,
    ) -> Result<Option<Vec<u8>>, ZipProbeError> {
        let Some(entry) = self.find(name) else {
            return Ok(None);
        };
        let mut cur = Cursor::new(archive_bytes);
        self.read_entry_from_reader(&mut cur, entry, MAX_ZIP_META_BYTES)
            .map(Some)
    }

    /// Build a bounded read-only archive summary (up to `max_tree_nodes`, default 500)
    /// for D8 generic `.zip` probing, `archive.list`, and MCP `archive_inspect`.
    pub fn build_archive_probe_meta(&self, max_tree_nodes: usize) -> ArchiveProbeMeta {
        use std::collections::BTreeMap;

        let cap = max_tree_nodes.clamp(1, 2000);
        let mut ext_counts: BTreeMap<String, usize> = BTreeMap::new();
        let mut tree_entries: Vec<ArchiveTreeNode> = Vec::with_capacity(self.entries.len().min(cap));
        let mut file_count = 0usize;
        let mut dir_count = 0usize;
        let mut preview_entry: Option<String> = None;
        let mut is_app_package = false;

        for e in &self.entries {
            let low = e.name.to_ascii_lowercase();
            // Skip macOS Finder resource fork noise from stats/previews
            if low.starts_with("__macosx/") || low.ends_with("/.ds_store") || low == ".ds_store" {
                continue;
            }
            // Detect Android APK / iOS IPA app packages -> exclude from generic creative archives
            if low == "androidmanifest.xml"
                || (low.starts_with("payload/") && low.contains(".app/"))
            {
                is_app_package = true;
            }
            if e.is_dir {
                dir_count += 1;
            } else {
                file_count += 1;
                let fname = low.rsplit('/').next().unwrap_or(&low);
                if let Some((stem, ext)) = fname.rsplit_once('.') {
                    if !ext.is_empty() && ext.len() <= 16 {
                        *ext_counts.entry(ext.to_string()).or_insert(0) += 1;
                    }
                    if preview_entry.is_none()
                        && matches!(ext, "png" | "jpg" | "jpeg" | "webp")
                        && matches!(
                            stem,
                            "preview" | "cover" | "thumbnail" | "thumb" | "poster" | "banner"
                        )
                    {
                        preview_entry = Some(e.name.clone());
                    }
                } else {
                    *ext_counts.entry("(none)".to_string()).or_insert(0) += 1;
                }
            }
            if tree_entries.len() < cap {
                tree_entries.push(ArchiveTreeNode {
                    path: e.name.clone(),
                    is_dir: e.is_dir,
                    size: e.uncompressed_size,
                    compressed_size: e.compressed_size,
                });
            }
        }

        let total_visible = file_count + dir_count;
        ArchiveProbeMeta {
            entry_count: total_visible,
            file_count,
            dir_count,
            total_uncompressed_bytes: self.total_uncompressed_bytes,
            total_compressed_bytes: self.total_compressed_bytes,
            ext_counts,
            truncated: total_visible > tree_entries.len(),
            tree_entries,
            preview_entry,
            is_app_package,
        }
    }
}

/// One node in a bounded ZIP archive tree summary.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveTreeNode {
    pub path: String,
    pub is_dir: bool,
    pub size: u64,
    pub compressed_size: u64,
}

/// Read-only ZIP archive inspection summary (shared by `meta_probe`, `archive.list`, and `trove-mcp`).
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ArchiveProbeMeta {
    pub entry_count: usize,
    pub file_count: usize,
    pub dir_count: usize,
    pub total_uncompressed_bytes: u64,
    pub total_compressed_bytes: u64,
    pub ext_counts: std::collections::BTreeMap<String, usize>,
    pub tree_entries: Vec<ArchiveTreeNode>,
    pub truncated: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preview_entry: Option<String>,
    pub is_app_package: bool,
}

/// Natural ASCII/case-insensitive comparator (e.g. `page2.jpg < page10.jpg`) for CBZ / PPTX slide ordering.
pub fn natural_cmp_ascii(a: &str, b: &str) -> std::cmp::Ordering {
    use std::cmp::Ordering;
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    let (mut i, mut j) = (0usize, 0usize);
    while i < ab.len() && j < bb.len() {
        if ab[i].is_ascii_digit() && bb[j].is_ascii_digit() {
            let i0 = i;
            while i < ab.len() && ab[i].is_ascii_digit() {
                i += 1;
            }
            let j0 = j;
            while j < bb.len() && bb[j].is_ascii_digit() {
                j += 1;
            }
            let na = &ab[i0..i];
            let nb = &bb[j0..j];
            let sa = na.iter().position(|&c| c != b'0').map(|p| &na[p..]).unwrap_or(&[]);
            let sb = nb.iter().position(|&c| c != b'0').map(|p| &nb[p..]).unwrap_or(&[]);
            let ord = sa.len().cmp(&sb.len()).then_with(|| sa.cmp(sb));
            if ord != Ordering::Equal {
                return ord;
            }
            let len_ord = na.len().cmp(&nb.len());
            if len_ord != Ordering::Equal {
                return len_ord;
            }
        } else {
            let ca = ab[i].to_ascii_lowercase();
            let cb = bb[j].to_ascii_lowercase();
            if ca != cb {
                return ca.cmp(&cb);
            }
            i += 1;
            j += 1;
        }
    }
    ab.len().cmp(&bb.len()).then_with(|| a.cmp(b))
}

/// Helper to build in-memory ZIP archives for tests (and callers needing synthetic ZIP fixtures).
#[cfg(test)]
pub(crate) fn build_test_zip(entries: &[(&str, &[u8], bool, u32)]) -> Vec<u8> {
    use flate2::write::DeflateEncoder;
    use flate2::Compression;
    use std::io::Write;

    let mut out = Vec::new();
    let mut cd = Vec::new();

    for &(name, data, compress, external_attrs) in entries {
        let local_off = out.len() as u32;
        let mut crc_h = Crc32Hasher::new();
        crc_h.update(data);
        let crc = crc_h.finalize();

        let (method, payload): (u16, Vec<u8>) = if compress {
            let mut enc = DeflateEncoder::new(Vec::new(), Compression::best());
            enc.write_all(data).unwrap();
            (8, enc.finish().unwrap())
        } else {
            (0, data.to_vec())
        };

        let nb = name.as_bytes();
        // Local File Header
        out.extend_from_slice(&ZIP_LOCAL_SIG.to_le_bytes());
        out.extend_from_slice(&20u16.to_le_bytes());
        out.extend_from_slice(&0x0800u16.to_le_bytes());
        out.extend_from_slice(&method.to_le_bytes());
        out.extend_from_slice(&0u32.to_le_bytes()); // time/date
        out.extend_from_slice(&crc.to_le_bytes());
        out.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        out.extend_from_slice(&(data.len() as u32).to_le_bytes());
        out.extend_from_slice(&(nb.len() as u16).to_le_bytes());
        out.extend_from_slice(&0u16.to_le_bytes());
        out.extend_from_slice(nb);
        out.extend_from_slice(&payload);

        // Central Directory Header
        cd.extend_from_slice(&ZIP_CD_SIG.to_le_bytes());
        cd.extend_from_slice(&((3u16 << 8) | 20u16).to_le_bytes()); // Unix host OS
        cd.extend_from_slice(&20u16.to_le_bytes());
        cd.extend_from_slice(&0x0800u16.to_le_bytes());
        cd.extend_from_slice(&method.to_le_bytes());
        cd.extend_from_slice(&0u32.to_le_bytes());
        cd.extend_from_slice(&crc.to_le_bytes());
        cd.extend_from_slice(&(payload.len() as u32).to_le_bytes());
        cd.extend_from_slice(&(data.len() as u32).to_le_bytes());
        cd.extend_from_slice(&(nb.len() as u16).to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&0u16.to_le_bytes());
        cd.extend_from_slice(&external_attrs.to_le_bytes());
        cd.extend_from_slice(&local_off.to_le_bytes());
        cd.extend_from_slice(nb);
    }

    let cd_off = out.len() as u32;
    let cd_sz = cd.len() as u32;
    out.extend_from_slice(&cd);

    // EOCD
    out.extend_from_slice(&ZIP_EOCD_SIG.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    out.extend_from_slice(&(entries.len() as u16).to_le_bytes());
    out.extend_from_slice(&cd_sz.to_le_bytes());
    out.extend_from_slice(&cd_off.to_le_bytes());
    out.extend_from_slice(&0u16.to_le_bytes());
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn zip_probe_reads_stored_and_deflated_entries_with_crc() {
        let zip = build_test_zip(&[
            ("meta.json", br#"{"appVersion":"99.1"}"#, true, 0),
            ("QuickLook/Thumbnail.png", b"\x89PNG\r\n\x1a\n1234", false, 0),
        ]);
        let idx = ZipArchiveIndex::from_bytes(&zip).expect("valid zip");
        assert_eq!(idx.file_count(), 2);
        let meta = idx
            .read_meta_entry_from_bytes(&zip, "meta.json")
            .unwrap()
            .unwrap();
        assert_eq!(meta, br#"{"appVersion":"99.1"}"#);
        let thumb_entry = idx.find("QuickLook/Thumbnail.png").unwrap();
        let mut cur = Cursor::new(&zip);
        let thumb = idx
            .read_entry_from_reader(&mut cur, thumb_entry, MAX_ZIP_PREVIEW_BYTES)
            .unwrap();
        assert!(thumb.starts_with(b"\x89PNG\r\n\x1a\n"));
    }

    #[test]
    fn zip_probe_rejects_zip_slip_and_symlinks_fail_closed() {
        for bad in ["../etc/passwd", "/etc/passwd", "a/../../b.txt", r"foo\bar.png", "C:/win.txt"] {
            let zip = build_test_zip(&[(bad, b"evil", false, 0)]);
            let err = ZipArchiveIndex::from_bytes(&zip).unwrap_err();
            assert!(
                matches!(err, ZipProbeError::UnsafePath(_)),
                "expected UnsafePath for {bad}, got {err:?}"
            );
        }

        // Unix symlink external_attr (S_IFLNK = 0o120000 << 16)
        let symlink_attr = 0o120777u32 << 16;
        let sym_zip = build_test_zip(&[("link.png", b"/etc/passwd", false, symlink_attr)]);
        let err = ZipArchiveIndex::from_bytes(&sym_zip).unwrap_err();
        assert!(matches!(err, ZipProbeError::UnsafeSymlink(_)));
    }

    #[test]
    fn zip_probe_aborts_decompression_bomb_and_oversized_entries() {
        // 5 MiB of zeros compresses to ~5 KiB -> ratio ~1000x (> 100x) and out > 4 MiB
        let bomb_payload = vec![0u8; 5 * 1024 * 1024];
        let bomb_zip = build_test_zip(&[("bomb.bin", &bomb_payload, true, 0)]);
        let idx = ZipArchiveIndex::from_bytes(&bomb_zip).expect("CD parse ok");
        let entry = idx.find("bomb.bin").unwrap();
        let mut cur = Cursor::new(&bomb_zip);
        let err = idx
            .read_entry_from_reader(&mut cur, entry, MAX_ZIP_PREVIEW_BYTES)
            .unwrap_err();
        assert!(
            matches!(err, ZipProbeError::DecompressionBomb { .. }),
            "expected DecompressionBomb, got {err:?}"
        );

        // Also enforce hard meta byte limit (2 MiB)
        let mut cur2 = Cursor::new(&bomb_zip);
        let err2 = idx
            .read_entry_from_reader(&mut cur2, entry, MAX_ZIP_META_BYTES)
            .unwrap_err();
        assert!(matches!(err2, ZipProbeError::EntryTooLarge { .. }));
    }
}
