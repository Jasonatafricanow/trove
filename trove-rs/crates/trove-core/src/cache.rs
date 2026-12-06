//! Out-of-library binary index cache (`.rcache`) via `bincode`, keyed by
//! `(sorted *.info dir names + mtime_ns)` and root `(metadata/tags/mtime.json size + mtime_ns)`.

use bincode::Options;
use rayon::prelude::*;
use serde::{Deserialize, Serialize};
use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Read, Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use crate::platform::{library_key, same_path};

pub const INDEX_CACHE_VERSION: u32 = 2;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct StatPair {
    pub size: u64,
    pub mtime_ns: i128,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct CacheSig {
    pub dirs: Vec<(String, i128)>,
    pub meta: Option<StatPair>,
    pub tags: Option<StatPair>,
    pub mtime: Option<StatPair>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct CachedItem {
    pub id: String,
    pub name: String,
    pub ext: String,
    pub width: Option<f64>,
    pub height: Option<f64>,
    pub size: Option<i64>,
    pub btime: Option<i64>,
    pub mtime: Option<i64>,
    pub star: Option<i64>,
    pub duration: Option<f64>,
    pub is_deleted: bool,
    pub no_thumbnail: bool,
    pub url: String,
    pub annotation: String,
    pub tags: Vec<String>,
    pub folders: Vec<String>,
    pub palettes: Vec<([u8; 3], f64)>,
    pub first_palette_color: Option<[u8; 3]>,
    pub has_hashkey_leak: bool,
    pub dir: String,
    pub meta_path: String,
    pub thumb: Option<String>,
    pub original: Option<String>,
    pub thumb_max_dim: u16,
    pub thumb_mtime_ns: i64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct IndexCachePayload {
    pub version: u32,
    pub lib: String,
    pub sig: CacheSig,
    pub corrupt: Vec<String>,
    pub items: Vec<CachedItem>,
}

pub fn stat_mtime_ns(meta: &fs::Metadata) -> i128 {
    meta.modified()
        .ok()
        .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
        .map(|d| d.as_nanos() as i128)
        .unwrap_or(0)
}

pub fn stat_pair(path: &Path) -> Option<StatPair> {
    let md = fs::metadata(path).ok()?;
    Some(StatPair {
        size: md.len(),
        mtime_ns: stat_mtime_ns(&md),
    })
}

pub fn index_cache_file(cache_dir: &Path, lib_path: &Path) -> PathBuf {
    let key = library_key(lib_path, 40);
    cache_dir.join(format!("{key}.rcache"))
}

pub fn build_sig(lib_path: &Path, info_entries: &[(String, PathBuf)]) -> Option<CacheSig> {
    let dirs: Vec<(String, i128)> = if info_entries.len() >= 256 {
        info_entries
            .par_iter()
            .map(|(name, p)| {
                let md = fs::symlink_metadata(p).ok()?;
                Some((name.clone(), stat_mtime_ns(&md)))
            })
            .collect::<Option<Vec<_>>>()?
    } else {
        let mut v = Vec::with_capacity(info_entries.len());
        for (name, p) in info_entries {
            let md = fs::symlink_metadata(p).ok()?;
            v.push((name.clone(), stat_mtime_ns(&md)));
        }
        v
    };
    Some(CacheSig {
        dirs,
        meta: stat_pair(&lib_path.join("metadata.json")),
        tags: stat_pair(&lib_path.join("tags.json")),
        mtime: stat_pair(&lib_path.join("mtime.json")),
    })
}

pub fn try_load_cache(cache_dir: &Path, lib_path: &Path, sig: &CacheSig) -> Option<IndexCachePayload> {
    let cf = index_cache_file(cache_dir, lib_path);
    let f = File::open(&cf).ok()?;
    let file_len = f.metadata().ok()?.len();
    if file_len < 4 {
        return None;
    }
    let mut reader = BufReader::with_capacity(256 * 1024, f);
    // Validate 4-byte LE version header BEFORE deserializing full payload so legacy/mismatched
    // cache schemas (e.g. v1 vs v2) cannot misalign bincode lengths and trigger OOM.
    let mut ver_buf = [0u8; 4];
    reader.read_exact(&mut ver_buf).ok()?;
    if u32::from_le_bytes(ver_buf) != INDEX_CACHE_VERSION {
        return None;
    }
    reader.seek(SeekFrom::Start(0)).ok()?;
    let payload: IndexCachePayload = bincode::DefaultOptions::new()
        .with_fixint_encoding()
        .allow_trailing_bytes()
        .with_limit(file_len.saturating_add(64))
        .deserialize_from(&mut reader)
        .ok()?;
    if payload.version != INDEX_CACHE_VERSION {
        return None;
    }
    if !same_path(Path::new(&payload.lib), lib_path) {
        return None;
    }
    if &payload.sig != sig {
        return None;
    }
    if payload.items.is_empty() && !sig.dirs.is_empty() {
        return None;
    }
    Some(payload)
}

pub fn write_cache_atomic(cache_dir: &Path, lib_path: &Path, payload: &IndexCachePayload) -> bool {
    let cf = index_cache_file(cache_dir, lib_path);
    if let Some(parent) = cf.parent() {
        if fs::create_dir_all(parent).is_err() {
            return false;
        }
    }
    let tmp = cf.with_extension(format!("rcache.tmp-{}", std::process::id()));
    let ok = (|| -> Option<()> {
        let f = File::create(&tmp).ok()?;
        let mut w = BufWriter::with_capacity(256 * 1024, f);
        bincode::serialize_into(&mut w, payload).ok()?;
        w.flush().ok()?;
        let _ = w.into_inner().ok()?.sync_data();
        fs::rename(&tmp, &cf).ok()?;
        Some(())
    })()
    .is_some();
    if !ok {
        let _ = fs::remove_file(&tmp);
    }
    ok
}

#[cfg(test)]
mod tests {
    use super::*;

    fn empty_sig() -> CacheSig {
        CacheSig {
            dirs: Vec::new(),
            meta: None,
            tags: None,
            mtime: None,
        }
    }

    #[test]
    fn reject_stale_v1_and_corrupt_v2_without_oom() {
        let base = std::env::temp_dir().join(format!("trove_cache_guard_{}", std::process::id()));
        let _ = fs::remove_dir_all(&base);
        fs::create_dir_all(&base).unwrap();
        let lib_path = base.join("sample.library");
        let sig = empty_sig();
        let cf = index_cache_file(&base, &lib_path);

        // 1) Legacy v1 header with hostile length bytes must return None immediately without OOM.
        let mut stale_v1 = Vec::new();
        stale_v1.extend_from_slice(&1u32.to_le_bytes());
        stale_v1.extend_from_slice(&u64::MAX.to_le_bytes());
        fs::write(&cf, &stale_v1).unwrap();
        assert!(try_load_cache(&base, &lib_path, &sig).is_none());

        // 2) Corrupted v2 payload claiming u64::MAX length must be rejected by bounded limit.
        let mut corrupt_v2 = Vec::new();
        corrupt_v2.extend_from_slice(&INDEX_CACHE_VERSION.to_le_bytes());
        corrupt_v2.extend_from_slice(&u64::MAX.to_le_bytes());
        fs::write(&cf, &corrupt_v2).unwrap();
        assert!(try_load_cache(&base, &lib_path, &sig).is_none());

        // 3) Valid v2 write_cache_atomic + try_load_cache round-trip succeeds.
        fs::create_dir_all(&lib_path).unwrap();
        let payload = IndexCachePayload {
            version: INDEX_CACHE_VERSION,
            lib: lib_path.to_string_lossy().into_owned(),
            sig: sig.clone(),
            corrupt: Vec::new(),
            items: vec![CachedItem {
                id: "ITM0001".to_string(),
                name: "test".to_string(),
                ext: "png".to_string(),
                width: Some(800.0),
                height: Some(600.0),
                size: Some(12345),
                btime: Some(1000),
                mtime: Some(1000),
                star: Some(4),
                duration: None,
                is_deleted: false,
                no_thumbnail: false,
                url: String::new(),
                annotation: String::new(),
                tags: vec!["ui".to_string()],
                folders: vec![],
                palettes: vec![([10, 20, 30], 100.0)],
                first_palette_color: Some([10, 20, 30]),
                has_hashkey_leak: false,
                dir: String::new(),
                meta_path: String::new(),
                thumb: None,
                original: None,
                thumb_max_dim: 400,
                thumb_mtime_ns: 999,
            }],
        };
        assert!(write_cache_atomic(&base, &lib_path, &payload));
        let loaded = try_load_cache(&base, &lib_path, &sig).expect("valid v2 cache should load");
        assert_eq!(loaded.items.len(), 1);
        assert_eq!(loaded.items[0].id, "ITM0001");
        assert_eq!(loaded.items[0].thumb_max_dim, 400);

        let _ = fs::remove_dir_all(&base);
    }
}
