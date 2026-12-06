//! Fast APFS zero-space copy-on-write cloning (`clonefile(2)`), hardlink, and
//! cross-volume fallback copy utilities for `trove-migrate`.

use serde::{Deserialize, Serialize};
use sha1::{Digest as Sha1Digest, Sha1};
use sha2::Sha256;
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::Path;

/// File placement mode for media files and derived AI/GPU caches.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum FileCopyMode {
    /// APFS copy-on-write clone via `clonefile(2)` on macOS; falls back to byte copy
    /// automatically on `EXDEV`/`ENOTSUP` or non-macOS platforms.
    #[default]
    #[serde(alias = "clone_file", alias = "clone")]
    CloneFile,
    /// POSIX hard link; falls back to byte copy across volumes or unsupported filesystems.
    #[serde(alias = "hard_link")]
    HardLink,
    /// Full independent byte copy.
    Copy,
}

impl FileCopyMode {
    pub fn as_str(self) -> &'static str {
        match self {
            Self::CloneFile => "clonefile",
            Self::HardLink => "hardlink",
            Self::Copy => "copy",
        }
    }

    pub fn parse(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "clonefile" | "clone_file" | "clone" => Some(Self::CloneFile),
            "hardlink" | "hard_link" | "link" => Some(Self::HardLink),
            "copy" => Some(Self::Copy),
            _ => None,
        }
    }
}

/// Actual physical placement mechanism used for an entry.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum CopyOutcome {
    Cloned,
    HardLinked,
    Copied,
}

/// Recursive directory copy/clone counters.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct CopyTreeStats {
    pub files: usize,
    pub cloned: usize,
    pub hardlinked: usize,
    pub copied: usize,
    pub bytes: u64,
}

impl CopyTreeStats {
    pub fn record(&mut self, outcome: CopyOutcome, bytes: u64) {
        self.files += 1;
        self.bytes = self.bytes.saturating_add(bytes);
        match outcome {
            CopyOutcome::Cloned => self.cloned += 1,
            CopyOutcome::HardLinked => self.hardlinked += 1,
            CopyOutcome::Copied => self.copied += 1,
        }
    }

    pub fn merge(&mut self, other: CopyTreeStats) {
        self.files += other.files;
        self.cloned += other.cloned;
        self.hardlinked += other.hardlinked;
        self.copied += other.copied;
        self.bytes = self.bytes.saturating_add(other.bytes);
    }
}

/// Single source of truth for `.trovelib` 256-bucket media relative path:
/// `<shard2>/<asset_id>__<safe_stem>.<ext>`.
/// Delegates directly to `trove_store::managed_media_rel_path`.
pub fn managed_media_rel_path(asset_id: &str, name: &str, ext: &str) -> String {
    trove_store::managed_media_rel_path(asset_id, name, ext)
}

/// Compute the 2-hex-digit shard prefix (`00`..`ff`) matching `trove_store::managed_media_rel_path`.
pub fn media_shard_hex(asset_id: &str) -> String {
    let digest = Sha1::digest(asset_id.as_bytes());
    format!("{:02x}", digest[0])
}

/// Pre-create all 256 shard directories (`00`..`ff`) under `media_root` once before bulk placement.
pub fn precreate_media_shards(media_root: &Path) -> io::Result<()> {
    fs::create_dir_all(media_root)?;
    for b in 0u16..=0xFF {
        let dir = media_root.join(format!("{b:02x}"));
        if !dir.exists() {
            fs::create_dir(&dir)?;
        }
    }
    Ok(())
}

#[cfg(target_os = "macos")]
fn try_clonefile_macos(src: &Path, dst: &Path) -> io::Result<Option<CopyOutcome>> {
    match trove_store::try_clonefile_macos(src, dst)? {
        true => Ok(Some(CopyOutcome::Cloned)),
        false => Ok(None),
    }
}

fn ensure_parent_dir(dst: &Path) -> io::Result<()> {
    if let Some(parent) = dst.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent)?;
        }
    }
    Ok(())
}

fn copy_dir_recursive(src: &Path, dst: &Path, mode: FileCopyMode) -> io::Result<CopyOutcome> {
    fs::create_dir_all(dst)?;
    let mut saw_copy = false;
    let mut saw_link = false;
    let mut saw_clone = false;

    for entry in fs::read_dir(src)? {
        let entry = entry?;
        let src_child = entry.path();
        let dst_child = dst.join(entry.file_name());
        let ft = entry.file_type()?;
        if ft.is_dir() {
            match copy_dir_recursive(&src_child, &dst_child, mode)? {
                CopyOutcome::Copied => saw_copy = true,
                CopyOutcome::HardLinked => saw_link = true,
                CopyOutcome::Cloned => saw_clone = true,
            }
        } else if ft.is_symlink() {
            copy_symlink_entry(&src_child, &dst_child)?;
            saw_copy = true;
        } else {
            match place_entry(&src_child, &dst_child, mode)? {
                CopyOutcome::Copied => saw_copy = true,
                CopyOutcome::HardLinked => saw_link = true,
                CopyOutcome::Cloned => saw_clone = true,
            }
        }
    }
    if saw_copy {
        Ok(CopyOutcome::Copied)
    } else if saw_link {
        Ok(CopyOutcome::HardLinked)
    } else if saw_clone {
        Ok(CopyOutcome::Cloned)
    } else {
        Ok(match mode {
            FileCopyMode::CloneFile => CopyOutcome::Cloned,
            FileCopyMode::HardLink => CopyOutcome::HardLinked,
            FileCopyMode::Copy => CopyOutcome::Copied,
        })
    }
}

fn copy_symlink_entry(src: &Path, dst: &Path) -> io::Result<()> {
    let target = fs::read_link(src)?;
    #[cfg(unix)]
    {
        std::os::unix::fs::symlink(&target, dst)
    }
    #[cfg(not(unix))]
    {
        let _ = target;
        fs::copy(src, dst).map(|_| ())
    }
}

/// Place a single file or macOS bundle directory from `src` to `dst` using `mode`.
/// Never modifies `src`. Automatically creates missing parent directories on demand
/// and falls back to byte copy on cross-volume (`EXDEV`) or unsupported (`ENOTSUP`) filesystems.
pub fn place_entry(src: &Path, dst: &Path, mode: FileCopyMode) -> io::Result<CopyOutcome> {
    match place_entry_inner(src, dst, mode) {
        Ok(outcome) => Ok(outcome),
        Err(e) if e.kind() == io::ErrorKind::NotFound && src.exists() => {
            ensure_parent_dir(dst)?;
            place_entry_inner(src, dst, mode)
        }
        Err(e) => Err(e),
    }
}

fn place_entry_inner(src: &Path, dst: &Path, mode: FileCopyMode) -> io::Result<CopyOutcome> {
    let meta = fs::symlink_metadata(src)?;
    if meta.file_type().is_symlink() {
        copy_symlink_entry(src, dst)?;
        return Ok(CopyOutcome::Copied);
    }

    match mode {
        FileCopyMode::CloneFile => {
            #[cfg(target_os = "macos")]
            {
                if let Some(outcome) = try_clonefile_macos(src, dst)? {
                    return Ok(outcome);
                }
            }
            if meta.is_dir() {
                copy_dir_recursive(src, dst, FileCopyMode::Copy)?;
                Ok(CopyOutcome::Copied)
            } else {
                fs::copy(src, dst)?;
                Ok(CopyOutcome::Copied)
            }
        }
        FileCopyMode::HardLink => {
            if meta.is_dir() {
                return copy_dir_recursive(src, dst, FileCopyMode::HardLink);
            }
            match fs::hard_link(src, dst) {
                Ok(()) => Ok(CopyOutcome::HardLinked),
                Err(err) => {
                    #[cfg(unix)]
                    let should_fallback = matches!(
                        err.raw_os_error(),
                        Some(code)
                            if code == libc::EXDEV
                                || code == libc::ENOTSUP
                                || code == libc::EOPNOTSUPP
                                || code == libc::EPERM
                                || code == libc::EMLINK
                    );
                    #[cfg(not(unix))]
                    let should_fallback = true;
                    if should_fallback {
                        fs::copy(src, dst)?;
                        Ok(CopyOutcome::Copied)
                    } else {
                        Err(err)
                    }
                }
            }
        }
        FileCopyMode::Copy => {
            if meta.is_dir() {
                copy_dir_recursive(src, dst, FileCopyMode::Copy)?;
                Ok(CopyOutcome::Copied)
            } else {
                fs::copy(src, dst)?;
                Ok(CopyOutcome::Copied)
            }
        }
    }
}

/// Recursively clone/copy a directory tree from `src_dir` to `dst_dir` without modifying `src_dir`.
/// Skips files that already exist at `dst_dir`.
pub fn copy_tree_with_mode(
    src_dir: &Path,
    dst_dir: &Path,
    mode: FileCopyMode,
) -> io::Result<CopyTreeStats> {
    let mut stats = CopyTreeStats::default();
    if !src_dir.is_dir() {
        return Ok(stats);
    }
    fs::create_dir_all(dst_dir)?;
    for entry in fs::read_dir(src_dir)? {
        let entry = entry?;
        let src_path = entry.path();
        let dst_path = dst_dir.join(entry.file_name());
        let ft = entry.file_type()?;
        if ft.is_dir() {
            let sub = copy_tree_with_mode(&src_path, &dst_path, mode)?;
            stats.merge(sub);
        } else if ft.is_file() || ft.is_symlink() {
            if dst_path.exists() {
                continue;
            }
            let bytes = entry.metadata().map(|m| m.len()).unwrap_or(0);
            let outcome = place_entry(&src_path, &dst_path, mode)?;
            stats.record(outcome, bytes);
        }
    }
    Ok(stats)
}

/// Compute SHA-256 digest of a regular file on disk in streaming 64 KiB chunks.
pub fn sha256_file(path: &Path) -> io::Result<[u8; 32]> {
    let mut f = File::open(path)?;
    let mut hasher = Sha256::new();
    let mut buf = [0u8; 65_536];
    loop {
        let n = f.read(&mut buf)?;
        if n == 0 {
            break;
        }
        hasher.update(&buf[..n]);
    }
    let digest = hasher.finalize();
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    Ok(out)
}

/// Compute SHA-1 digest of the first up to 8 KiB of an in-memory buffer.
pub fn prefix_sha1_from_slice(buf: &[u8]) -> Vec<u8> {
    let slice = &buf[..buf.len().min(8192)];
    Sha1::digest(slice).to_vec()
}

/// Compute SHA-256 digest of an in-memory byte slice.
pub fn sha256_from_slice(buf: &[u8]) -> [u8; 32] {
    let digest = Sha256::digest(buf);
    let mut out = [0u8; 32];
    out.copy_from_slice(&digest);
    out
}
