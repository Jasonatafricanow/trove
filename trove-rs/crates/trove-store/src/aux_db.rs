//! Lightweight out-of-library SQLite auxiliary stores (`STATE_DIR/phash/<lib_id>.sqlite`
//! and `STATE_DIR/watch-state/ledger.sqlite`) sharing `trove-store`'s system `libsqlite3`
//! linkage and macOS WAL PRAGMA contract.

use rusqlite::{params, Connection, OpenFlags, TransactionBehavior};
use std::collections::HashMap;
use std::fs;
use std::path::Path;

use crate::schema::apply_connection_pragmas;
use crate::{now_ms, StoreResult};

// ============================================================================
// 1. Out-of-Library pHash Cache (`STATE_DIR/phash/<lib_id>.sqlite`)
// ============================================================================

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhashDbRow {
    pub item_id: String,
    pub size_bytes: u64,
    pub mtime_ns: i64,
    pub dhash: u64,
}

pub struct PhashCacheDb {
    conn: Connection,
}

impl PhashCacheDb {
    pub fn open(db_path: &Path) -> StoreResult<Self> {
        if let Some(parent) = db_path.parent() {
            fs::create_dir_all(parent)?;
        }
        let conn = Connection::open_with_flags(
            db_path,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE,
        )?;
        apply_connection_pragmas(&conn)?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS phash_cache (
                item_id    TEXT PRIMARY KEY,
                size_bytes INTEGER NOT NULL,
                mtime_ns   INTEGER NOT NULL,
                dhash      INTEGER NOT NULL,
                updated_ms INTEGER NOT NULL
            ) STRICT;
            CREATE TABLE IF NOT EXISTS phash_meta (
                key   TEXT PRIMARY KEY,
                value TEXT NOT NULL
            ) STRICT;",
        )?;
        Ok(Self { conn })
    }

    pub fn load_all(&self) -> StoreResult<HashMap<String, (u64, i64, u64)>> {
        let mut out = HashMap::new();
        let mut stmt = self
            .conn
            .prepare("SELECT item_id, size_bytes, mtime_ns, dhash FROM phash_cache")?;
        let mut rows = stmt.query([])?;
        while let Some(r) = rows.next()? {
            let id: String = r.get(0)?;
            let sz = r.get::<_, i64>(1)?.max(0) as u64;
            let mt: i64 = r.get(2)?;
            let dh = r.get::<_, i64>(3)? as u64;
            out.insert(id, (sz, mt, dh));
        }
        Ok(out)
    }

    pub fn upsert_batch(&mut self, rows: &[PhashDbRow], prune_missing_ids: Option<&std::collections::HashSet<String>>) -> StoreResult<()> {
        if rows.is_empty() && prune_missing_ids.is_none() {
            return Ok(());
        }
        let now = now_ms();
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        {
            let mut stmt = tx.prepare_cached(
                "INSERT INTO phash_cache (item_id, size_bytes, mtime_ns, dhash, updated_ms)
                 VALUES (?1, ?2, ?3, ?4, ?5)
                 ON CONFLICT(item_id) DO UPDATE SET
                    size_bytes = excluded.size_bytes,
                    mtime_ns = excluded.mtime_ns,
                    dhash = excluded.dhash,
                    updated_ms = excluded.updated_ms",
            )?;
            for r in rows {
                stmt.execute(params![
                    r.item_id,
                    r.size_bytes as i64,
                    r.mtime_ns,
                    r.dhash as i64,
                    now
                ])?;
            }
        }
        if let Some(alive) = prune_missing_ids {
            let existing: Vec<String> = {
                let mut stmt = tx.prepare("SELECT item_id FROM phash_cache")?;
                let iter = stmt.query_map([], |r| r.get::<_, String>(0))?;
                iter.filter_map(Result::ok).collect()
            };
            let mut del = tx.prepare_cached("DELETE FROM phash_cache WHERE item_id = ?1")?;
            for id in existing {
                if !alive.contains(&id) {
                    let _ = del.execute(params![id]);
                }
            }
        }
        tx.commit()?;
        Ok(())
    }

    pub fn set_meta(&self, key: &str, value: &str) -> StoreResult<()> {
        self.conn.execute(
            "INSERT INTO phash_meta (key, value) VALUES (?1, ?2)
             ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            params![key, value],
        )?;
        Ok(())
    }
}

// ============================================================================
// 2. Out-of-Library Watch Ledger (`STATE_DIR/watch-state/ledger.sqlite`)
//    with bounded LRU timestamp eviction (eliminates 200k total-wipe bug!)
// ============================================================================

pub struct WatchLedgerDb {
    conn: Connection,
}

impl WatchLedgerDb {
    pub fn open(db_path: &Path) -> StoreResult<Self> {
        if let Some(parent) = db_path.parent() {
            fs::create_dir_all(parent)?;
        }
        let conn = Connection::open_with_flags(
            db_path,
            OpenFlags::SQLITE_OPEN_READ_WRITE | OpenFlags::SQLITE_OPEN_CREATE,
        )?;
        apply_connection_pragmas(&conn)?;
        conn.execute_batch(
            "CREATE TABLE IF NOT EXISTS watch_ledger (
                entry_key    TEXT PRIMARY KEY,
                size_bytes   INTEGER NOT NULL,
                mtime_ns     INTEGER NOT NULL,
                last_seen_ms INTEGER NOT NULL
            ) STRICT;
            CREATE INDEX IF NOT EXISTS idx_watch_ledger_lru ON watch_ledger(last_seen_ms ASC);",
        )?;
        Ok(Self { conn })
    }

    pub fn contains(&self, key: &str, size_bytes: u64, mtime_ns: i64) -> StoreResult<bool> {
        let mut stmt = self.conn.prepare_cached(
            "SELECT size_bytes, mtime_ns FROM watch_ledger WHERE entry_key = ?1",
        )?;
        let row: Option<(i64, i64)> = rusqlite::OptionalExtension::optional(
            stmt.query_row(params![key], |r| Ok((r.get(0)?, r.get(1)?))),
        )?;
        Ok(row == Some((size_bytes as i64, mtime_ns)))
    }

    pub fn record(&self, key: &str, size_bytes: u64, mtime_ns: i64, max_entries: usize) -> StoreResult<()> {
        let now = now_ms();
        self.conn.execute(
            "INSERT INTO watch_ledger (entry_key, size_bytes, mtime_ns, last_seen_ms)
             VALUES (?1, ?2, ?3, ?4)
             ON CONFLICT(entry_key) DO UPDATE SET
                size_bytes = excluded.size_bytes,
                mtime_ns = excluded.mtime_ns,
                last_seen_ms = excluded.last_seen_ms",
            params![key, size_bytes as i64, mtime_ns, now],
        )?;
        self.evict_if_over(max_entries)?;
        Ok(())
    }

    pub fn record_batch(
        &mut self,
        entries: &[(String, u64, i64)],
        max_entries: usize,
    ) -> StoreResult<()> {
        if entries.is_empty() {
            return Ok(());
        }
        let now = now_ms();
        let tx = self
            .conn
            .transaction_with_behavior(TransactionBehavior::Immediate)?;
        {
            let mut stmt = tx.prepare_cached(
                "INSERT INTO watch_ledger (entry_key, size_bytes, mtime_ns, last_seen_ms)
                 VALUES (?1, ?2, ?3, ?4)
                 ON CONFLICT(entry_key) DO UPDATE SET
                    size_bytes = excluded.size_bytes,
                    mtime_ns = excluded.mtime_ns,
                    last_seen_ms = excluded.last_seen_ms",
            )?;
            for (k, sz, mt) in entries {
                stmt.execute(params![k, *sz as i64, *mt, now])?;
            }
        }
        tx.commit()?;
        self.evict_if_over(max_entries)?;
        Ok(())
    }

    pub fn count(&self) -> StoreResult<usize> {
        let n: i64 = self
            .conn
            .query_row("SELECT COUNT(*) FROM watch_ledger", [], |r| r.get(0))?;
        Ok(n.max(0) as usize)
    }

    /// Evict ONLY the oldest ~10% overflow entries by `last_seen_ms` instead of wiping all 200k entries!
    pub fn evict_if_over(&self, max_entries: usize) -> StoreResult<usize> {
        let limit = max_entries.max(100) as i64;
        let cur: i64 = self
            .conn
            .query_row("SELECT COUNT(*) FROM watch_ledger", [], |r| r.get(0))?;
        if cur <= limit {
            return Ok(0);
        }
        let drop_n = (cur - limit) + (limit / 10).max(1);
        let deleted = self.conn.execute(
            "DELETE FROM watch_ledger WHERE entry_key IN (
                SELECT entry_key FROM watch_ledger ORDER BY last_seen_ms ASC LIMIT ?1
             )",
            params![drop_n],
        )?;
        Ok(deleted)
    }
}
