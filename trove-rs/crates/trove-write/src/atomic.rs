//! Atomic JSON/byte persistence helpers aligned with `src/eagle_atomic.py`.

use chrono::Local;
use rand::Rng;
use serde_json::Value;
use std::fs::{self, File, OpenOptions};
use std::io::{BufReader, Write};
use std::path::Path;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Duration;

const ID_ALPHABET: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789";
static TMP_SEQ: AtomicU64 = AtomicU64::new(1);

#[derive(Debug, Clone)]
pub enum WriteError {
    Refused(String),
    UndoRefused(String),
    NotFound(String),
    BadRequest(String),
    Io(String),
}

impl std::fmt::Display for WriteError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            WriteError::Refused(s)
            | WriteError::UndoRefused(s)
            | WriteError::NotFound(s)
            | WriteError::BadRequest(s)
            | WriteError::Io(s) => f.write_str(s),
        }
    }
}

impl std::error::Error for WriteError {}

pub type WResult<T> = Result<T, WriteError>;

pub fn now_ms() -> i64 {
    trove_store::now_ms()
}

pub fn ts_name() -> String {
    Local::now().format("%Y%m%d-%H%M%S-%3f").to_string()
}

pub fn new_id(used: &std::collections::HashSet<String>) -> String {
    let mut rng = rand::thread_rng();
    for _ in 0..1000 {
        let mut s = String::with_capacity(13);
        for _ in 0..13 {
            let idx = rng.gen_range(0..ID_ALPHABET.len());
            s.push(ID_ALPHABET[idx] as char);
        }
        if !used.contains(&s) {
            return s;
        }
    }
    format!("T{}", now_ms())
}

pub fn jload(path: &Path) -> WResult<Value> {
    let f = File::open(path).map_err(|e| WriteError::NotFound(format!("read {} failed: {e}", path.display())))?;
    serde_json::from_reader(BufReader::new(f))
        .map_err(|e| WriteError::BadRequest(format!("invalid JSON in {}: {e}", path.display())))
}

pub fn atomic_write_bytes(data: &[u8], path: &Path) -> WResult<()> {
    let fname = path.file_name().and_then(|s| s.to_str()).unwrap_or("tmp");
    let pid = std::process::id();
    let seq = TMP_SEQ.fetch_add(1, Ordering::Relaxed);
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    let tmp = parent.join(format!(".{fname}.tmp-{pid}-{seq:08x}"));

    let mut file = match OpenOptions::new().write(true).create_new(true).open(&tmp) {
        Ok(f) => f,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
            if let Some(p) = path.parent() {
                fs::create_dir_all(p)
                    .map_err(|ce| WriteError::Io(format!("mkdir {}: {ce}", p.display())))?;
            }
            OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&tmp)
                .map_err(|oe| WriteError::Io(format!("write temp {}: {oe}", tmp.display())))?
        }
        Err(e) => return Err(WriteError::Io(format!("write temp {}: {e}", tmp.display()))),
    };

    let write_res = (|| -> std::io::Result<()> {
        file.write_all(data)?;
        file.flush()?;
        // On macOS, std's `File::sync_data()` / `sync_all()` invoke `F_FULLFSYNC` (~4ms barrier per
        // file on APFS/NVMe), regressing batch writes 10x vs Python's `os.fsync`. Use POSIX `fsync`
        // on Unix for exact durability and performance parity.
        #[cfg(unix)]
        {
            use std::os::unix::io::AsRawFd;
            if unsafe { libc::fsync(file.as_raw_fd()) } != 0 {
                return Err(std::io::Error::last_os_error());
            }
        }
        #[cfg(not(unix))]
        file.sync_data()?;
        Ok(())
    })();
    drop(file);
    if let Err(e) = write_res {
        let _ = fs::remove_file(&tmp);
        return Err(WriteError::Io(format!("write temp {}: {e}", tmp.display())));
    }

    for attempt in 0..8 {
        match fs::rename(&tmp, path) {
            Ok(()) => return Ok(()),
            Err(_) if attempt < 7 => {
                std::thread::sleep(Duration::from_millis(20 * (attempt as u64 + 1)));
            }
            Err(e) => {
                let _ = fs::remove_file(&tmp);
                return Err(WriteError::Io(format!("atomic replace {}: {e}", path.display())));
            }
        }
    }
    Ok(())
}

pub fn atomic_write_json(val: &Value, path: &Path) -> WResult<()> {
    let bytes = serde_json::to_vec(val)
        .map_err(|e| WriteError::Io(format!("serialize JSON {}: {e}", path.display())))?;
    atomic_write_bytes(&bytes, path)
}
