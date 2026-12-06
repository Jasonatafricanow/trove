//! Out-of-library `STATE_DIR` derived state inheritance (`v7_meta`, `ocr`, `semantic`,
//! `facecache`, `vision`, and L0 ASTC prefix files).
//!
//! Safety guarantees:
//! - Strictly read-only on source `STATE_DIR` files and `library_registry.json` (never deletes
//!   or mutates source caches).
//! - Never parses Swift L0 ASTC binary headers; only matches filename prefix `l0_<old_key>_*`
//!   and clones/copies verbatim to `l0_<new_library_id>_*`.

use rusqlite::{params, TransactionBehavior};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sha2::{Digest as Sha2Digest, Sha256};
use std::collections::{HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use trove_core::platform::{canonicalize_best_effort, legacy_library_key, lexical_clean, norm_path_str};
use trove_store::{now_ms, Store};

use crate::clone_fs::{copy_tree_with_mode, place_entry, FileCopyMode};
use crate::MigrateResult;

/// Summary of derived `STATE_DIR` assets inherited during migration.
#[derive(Debug, Clone, Default, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct StateMigrationReport {
    pub matched_keys: Vec<String>,
    pub v7_meta_source: Option<String>,
    pub triage_migrated: usize,
    pub stacks_migrated: usize,
    pub tag_synonyms_migrated: usize,
    pub tag_parents_migrated: usize,
    pub shadow_tags_migrated: usize,
    pub exclusive_groups_migrated: usize,
    pub blueprints_migrated: usize,
    pub auto_rules_migrated: usize,
    pub moodboards_migrated: usize,
    pub moodboard_nodes_migrated: usize,
    pub ocr_entries_migrated: usize,
    pub ocr_empty_migrated: usize,
    pub people_migrated: usize,
    pub asset_people_migrated: usize,
    pub semantic_files_migrated: usize,
    pub facecache_files_migrated: usize,
    pub vision_files_migrated: usize,
    pub l0_atlas_files_migrated: usize,
    #[serde(default)]
    pub phash_files_migrated: usize,
    #[serde(default)]
    pub watch_state_files_migrated: usize,
    pub v7_state_files_cloned: usize,
    pub warnings: Vec<String>,
}

/// Deferred out-of-library `STATE_DIR` clone operations executed only after SQLite
/// commit and count verification succeed.
#[derive(Debug, Default)]
pub(crate) struct StateClonePlan {
    pub v7_meta_file: Option<PathBuf>,
    pub ocr_file: Option<PathBuf>,
    pub ocr_empty_file: Option<PathBuf>,
    pub semantic_dir: Option<PathBuf>,
    pub facecache_dir: Option<PathBuf>,
    pub vision_dir: Option<PathBuf>,
    pub l0_atlas_files: Vec<(PathBuf, String)>,
    pub phash_files: Vec<(PathBuf, String)>,
    pub watch_state_files: Vec<(PathBuf, String)>,
}

#[derive(Debug, Deserialize)]
struct RegistryEntryDoc {
    #[serde(default)]
    library_key: String,
    #[serde(default)]
    legacy_library_key: String,
    #[serde(default)]
    norm_path: String,
    #[serde(default)]
    dev: Option<u64>,
    #[serde(default)]
    ino: Option<u64>,
}

#[derive(Debug, Deserialize)]
struct LibraryRegistryDoc {
    #[serde(default)]
    libraries: Vec<RegistryEntryDoc>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct V7StackDoc {
    #[serde(default)]
    id: String,
    #[serde(default)]
    name: String,
    #[serde(default, alias = "lead_asset_id", alias = "leadAssetId")]
    lead_item_id: String,
    #[serde(default, alias = "member_ids")]
    member_ids: Vec<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct V7ExclusiveGroupDoc {
    #[serde(default)]
    id: String,
    #[serde(default)]
    name: String,
    #[serde(default, alias = "folder_ids")]
    folder_ids: Vec<String>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct V7MoodboardNodeDoc {
    #[serde(default)]
    id: String,
    #[serde(default, alias = "assetId", alias = "asset_id", alias = "item_id")]
    item_id: String,
    #[serde(default)]
    x: f64,
    #[serde(default)]
    y: f64,
    #[serde(default)]
    w: f64,
    #[serde(default)]
    h: f64,
    #[serde(default, alias = "z_index")]
    z_index: i64,
    #[serde(default)]
    note: String,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct V7MoodboardDoc {
    #[serde(default)]
    id: String,
    #[serde(default)]
    name: String,
    #[serde(default, alias = "nodes")]
    items: Vec<V7MoodboardNodeDoc>,
    #[serde(default, alias = "canvas_state", alias = "canvasState")]
    canvas_state: Option<Value>,
    #[serde(default, alias = "updated_at", alias = "updatedAtMs", alias = "updated_at_ms")]
    updated_at: Option<f64>,
}

#[derive(Debug, Default, Deserialize)]
#[serde(rename_all = "camelCase")]
struct V7MetadataDoc {
    #[serde(default, alias = "triage_flags")]
    triage_flags: HashMap<String, i64>,
    #[serde(default)]
    stacks: Vec<V7StackDoc>,
    #[serde(default, alias = "tag_synonyms")]
    tag_synonyms: HashMap<String, String>,
    #[serde(default, alias = "tag_parents")]
    tag_parents: HashMap<String, Vec<String>>,
    #[serde(default, alias = "shadow_tags")]
    shadow_tags: HashMap<String, Vec<String>>,
    #[serde(default, alias = "exclusive_folder_groups")]
    exclusive_folder_groups: Vec<V7ExclusiveGroupDoc>,
    #[serde(default, alias = "folder_blueprints")]
    folder_blueprints: HashMap<String, Value>,
    #[serde(default, alias = "auto_triage_rules")]
    auto_triage_rules: Vec<Value>,
    #[serde(default)]
    moodboards: Vec<V7MoodboardDoc>,
}

#[derive(Debug, Default, Deserialize)]
struct FacePersonDoc {
    #[serde(default)]
    id: String,
    #[serde(default)]
    name: String,
    #[serde(default)]
    seq: i64,
    #[serde(default)]
    favorite: Option<bool>,
    #[serde(default)]
    hidden: Option<bool>,
}

#[derive(Debug, Default, Deserialize)]
struct FaceIndexDoc {
    #[serde(default)]
    people: Vec<FacePersonDoc>,
    #[serde(default)]
    assign: HashMap<String, Vec<String>>,
}

fn sanitize_key(raw: &str) -> Option<String> {
    let trimmed = raw.trim();
    if trimmed.is_empty()
        || trimmed.len() > 128
        || trimmed.contains('/')
        || trimmed.contains('\\')
        || trimmed.contains("..")
        || trimmed.contains('\0')
    {
        return None;
    }
    Some(trimmed.to_string())
}

fn standardized_path_str(path: &Path) -> String {
    let abs = if path.is_absolute() {
        path.to_path_buf()
    } else {
        std::env::current_dir()
            .map(|c| c.join(path))
            .unwrap_or_else(|_| path.to_path_buf())
    };
    let cleaned = lexical_clean(&abs);
    let raw = cleaned.to_string_lossy();
    let trimmed = raw.trim_end_matches('/');
    if trimmed.is_empty() {
        "/".to_string()
    } else {
        trimmed.to_string()
    }
}

/// Exact Rust replica of Swift `TrovePaths.legacyFNV64LibraryKey(for:)`.
pub fn legacy_fnv64_library_key(lib_path: &Path) -> String {
    let std = standardized_path_str(lib_path);
    let mut h1: u64 = 0xcbf29ce484222325;
    let mut h2: u64 = 0x84222325cbf29ce4;
    for byte in std.as_bytes() {
        h1 ^= *byte as u64;
        h1 = h1.wrapping_mul(0x100000001b3);
        h2 = h2.wrapping_mul(0x100000001b3);
        h2 ^= (*byte as u64).wrapping_add(0x9e3779b9);
    }
    let clean_path = Path::new(&std);
    let stem: String = clean_path
        .file_stem()
        .and_then(|s| s.to_str())
        .unwrap_or("")
        .replace('/', "_")
        .chars()
        .take(24)
        .collect();
    format!("{stem}_{:08x}{:08x}", h1 & 0xffff_ffff, h2 & 0xffff_ffff)
}

/// Exact replica of Swift `L0AstcAtlasStore.legacySha256LibraryHash(path:)` (first 16 hex chars).
fn legacy_sha256_l0_key(lib_path: &Path) -> String {
    let std = standardized_path_str(lib_path);
    let digest = Sha256::digest(std.as_bytes());
    let mut hex = String::with_capacity(16);
    for b in &digest[..8] {
        use std::fmt::Write as _;
        let _ = write!(&mut hex, "{b:02x}");
    }
    hex
}

fn path_dev_ino(path: &Path) -> Option<(u64, u64)> {
    #[cfg(unix)]
    {
        use std::os::unix::fs::MetadataExt;
        fs::metadata(path).ok().map(|m| (m.dev(), m.ino()))
    }
    #[cfg(not(unix))]
    {
        let _ = path;
        None
    }
}

/// Read-only lookup into `<state_dir>/library_registry.json` (never writes or creates the file).
fn lookup_registry_keys_readonly(state_dir: &Path, src_eagle_lib: &Path) -> (Option<String>, Option<String>) {
    let reg_path = state_dir.join("library_registry.json");
    let Ok(raw) = fs::read_to_string(&reg_path) else {
        return (None, None);
    };
    let Ok(reg) = serde_json::from_str::<LibraryRegistryDoc>(&raw) else {
        return (None, None);
    };

    let canon = canonicalize_best_effort(src_eagle_lib);
    let norm = norm_path_str(&canon);
    let dev_ino = path_dev_ino(&canon);

    let matched = dev_ino
        .and_then(|(d, i)| {
            reg.libraries
                .iter()
                .find(|e| e.dev == Some(d) && e.ino == Some(i))
        })
        .or_else(|| reg.libraries.iter().find(|e| e.norm_path == norm));

    match matched {
        Some(e) => (
            sanitize_key(&e.library_key),
            sanitize_key(&e.legacy_library_key),
        ),
        None => (None, None),
    }
}

/// Discover all historical and current `STATE_DIR` keys for `src_eagle_lib` in priority order.
pub fn discover_candidate_keys(
    src_eagle_lib: &Path,
    state_dir: &Path,
    exclude_key: &str,
) -> (Vec<String>, Vec<String>) {
    let mut keys = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    if !exclude_key.is_empty() {
        seen.insert(exclude_key.to_string());
    }

    let mut push_key = |cand: Option<String>| {
        if let Some(raw) = cand {
            if let Some(clean) = sanitize_key(&raw) {
                if seen.insert(clean.clone()) {
                    keys.push(clean);
                }
            }
        }
    };

    let (reg_stable, reg_legacy) = lookup_registry_keys_readonly(state_dir, src_eagle_lib);
    let canon = canonicalize_best_effort(src_eagle_lib);
    let sha1_40 = legacy_library_key(&canon, 40);
    let det_stable = format!("lib_{}", &sha1_40[..16.min(sha1_40.len())]);

    // 1. Registry stable key (`lib_<16hex>`)
    push_key(reg_stable);
    // 2. Deterministic stable key fallback (`lib_<sha1[..16]>`)
    push_key(Some(det_stable));
    // 3. Swift `legacyFNV64LibraryKey` on both standardized and symlink-resolved paths
    push_key(Some(legacy_fnv64_library_key(src_eagle_lib)));
    push_key(Some(legacy_fnv64_library_key(&canon)));
    // 4. Registry historical legacy key & 40-char SHA-1 key
    push_key(reg_legacy);
    push_key(Some(sha1_40));

    // Additional legacy SHA-256 16-hex keys used only by pre-v0.7 `L0AstcAtlasStore`.
    let mut l0_keys = keys.clone();
    let mut l0_seen = seen;
    for p in [src_eagle_lib, canon.as_path()] {
        let k = legacy_sha256_l0_key(p);
        if l0_seen.insert(k.clone()) {
            l0_keys.push(k);
        }
    }

    (keys, l0_keys)
}

fn first_existing_file(dir: &Path, keys: &[String], suffix: &str) -> Option<(String, PathBuf)> {
    for k in keys {
        let p = dir.join(format!("{k}{suffix}"));
        if p.is_file() {
            return Some((k.clone(), p));
        }
    }
    None
}

fn first_nonempty_dir(dir: &Path, keys: &[String]) -> Option<(String, PathBuf)> {
    for k in keys {
        let p = dir.join(k);
        if p.is_dir() {
            let has_entries = fs::read_dir(&p)
                .ok()
                .and_then(|mut rd| rd.next())
                .is_some();
            if has_entries {
                return Some((k.clone(), p));
            }
        }
    }
    None
}

fn convert_timestamp_ms(raw: Option<f64>, fallback: i64) -> i64 {
    match raw {
        Some(v) if v.is_finite() && v > 0.0 => {
            if v < 100_000_000_000.0 {
                (v * 1000.0) as i64
            } else {
                v as i64
            }
        }
        _ => fallback,
    }
}

fn ensure_shadow_tag_id(tx: &rusqlite::Transaction<'_>, tag_name: &str, now: i64) -> rusqlite::Result<i64> {
    let trimmed = tag_name.trim();
    let lower = trimmed.to_lowercase();
    tx.execute(
        "INSERT OR IGNORE INTO tags (name, name_lower, is_starred, in_history, color, updated_at_ms)
         VALUES (?1, ?2, 0, 0, NULL, ?3)",
        params![trimmed, lower, now],
    )?;
    tx.query_row(
        "SELECT id FROM tags WHERE name_lower = ?1",
        params![lower],
        |r| r.get(0),
    )
}

/// Phase A: Parse `STATE_DIR` metadata (`v7_meta`, `ocr`, `facecache/index.json`) into the
/// staging `.trovelib` SQLite database and build the deferred `StateClonePlan` for out-of-library
/// derived cache files (`semantic`, `facecache`, `vision`, `thumbcache/native`, `v7_meta`, `ocr`).
#[allow(clippy::too_many_arguments)]
pub(crate) fn migrate_state_into_sqlite(
    store: Option<&mut Store>,
    src_eagle_lib: &Path,
    state_dir: &Path,
    new_library_id: &str,
    valid_asset_ids: &HashSet<String>,
    valid_folder_ids: &HashSet<String>,
    migrate_ai_cache: bool,
) -> MigrateResult<(StateMigrationReport, StateClonePlan)> {
    let mut report = StateMigrationReport::default();
    let mut plan = StateClonePlan::default();

    if !state_dir.is_dir() {
        return Ok((report, plan));
    }

    let (candidate_keys, l0_keys) =
        discover_candidate_keys(src_eagle_lib, state_dir, new_library_id);
    let mut matched_set: HashSet<String> = HashSet::new();
    let mut record_match = |k: &str| {
        if matched_set.insert(k.to_string()) {
            report.matched_keys.push(k.to_string());
        }
    };

    // Locate v7_meta, ocr, facecache, semantic, vision, L0 atlas files (strictly read-only).
    let v7_found = first_existing_file(&state_dir.join("v7_meta"), &candidate_keys, ".json");
    if let Some((ref k, ref p)) = v7_found {
        record_match(k);
        report.v7_meta_source = Some(p.to_string_lossy().into_owned());
        plan.v7_meta_file = Some(p.clone());
    }

    let ocr_found = first_existing_file(&state_dir.join("ocr"), &candidate_keys, ".json");
    if let Some((ref k, ref p)) = ocr_found {
        record_match(k);
        plan.ocr_file = Some(p.clone());
    }

    let ocr_empty_found = first_existing_file(&state_dir.join("ocr"), &candidate_keys, ".empty.json");
    if let Some((ref k, ref p)) = ocr_empty_found {
        record_match(k);
        plan.ocr_empty_file = Some(p.clone());
    }

    let face_found = first_nonempty_dir(&state_dir.join("facecache"), &candidate_keys);
    if let Some((ref k, ref p)) = face_found {
        record_match(k);
        if migrate_ai_cache {
            plan.facecache_dir = Some(p.clone());
        }
    }

    if migrate_ai_cache {
        if let Some((ref k, ref p)) =
            first_nonempty_dir(&state_dir.join("semantic"), &candidate_keys)
        {
            record_match(k);
            plan.semantic_dir = Some(p.clone());
        }
        if let Some((ref k, ref p)) = first_nonempty_dir(&state_dir.join("vision"), &candidate_keys)
        {
            record_match(k);
            plan.vision_dir = Some(p.clone());
        }
        // Scan `thumbcache/native/` for `l0_<old_key>_*` prefix files WITHOUT parsing binary headers.
        let thumb_native = state_dir.join("thumbcache").join("native");
        if thumb_native.is_dir() {
            if let Ok(rd) = fs::read_dir(&thumb_native) {
                let files: Vec<(String, PathBuf)> = rd
                    .flatten()
                    .filter(|e| e.file_type().is_ok_and(|t| t.is_file()))
                    .filter_map(|e| {
                        let name = e.file_name().to_str()?.to_string();
                        Some((name, e.path()))
                    })
                    .collect();
                for old_key in &l0_keys {
                    let prefix = format!("l0_{old_key}_");
                    let matched: Vec<(PathBuf, String)> = files
                        .iter()
                        .filter_map(|(name, path)| {
                            let rest = name.strip_prefix(&prefix)?;
                            if rest.is_empty() {
                                return None;
                            }
                            Some((path.clone(), format!("l0_{new_library_id}_{rest}")))
                        })
                        .collect();
                    if !matched.is_empty() {
                        record_match(old_key);
                        plan.l0_atlas_files = matched;
                        break;
                    }
                }
            }
        }
    }

    // Inherit `phash/` cache (`<old_key>.sqlite` + `-wal`/`-shm` or legacy `.json`)
    plan.phash_files = collect_keyed_cache_files(
        &state_dir.join("phash"),
        &candidate_keys,
        new_library_id,
        &mut record_match,
    );

    // Inherit `watch-state/` dedup ledger (`<old_key>.sqlite` + `-wal`/`-shm` or legacy `.json`)
    plan.watch_state_files = collect_keyed_cache_files(
        &state_dir.join("watch-state"),
        &candidate_keys,
        new_library_id,
        &mut record_match,
    );

    // Parse v7_meta JSON (if found)
    let v7_doc: Option<V7MetadataDoc> = match v7_found {
        Some((_, ref p)) => match fs::read_to_string(p) {
            Ok(raw) => match serde_json::from_str::<V7MetadataDoc>(&raw) {
                Ok(doc) => Some(doc),
                Err(e) => {
                    report
                        .warnings
                        .push(format!("failed parsing v7_meta {}: {e}", p.display()));
                    None
                }
            },
            Err(e) => {
                report
                    .warnings
                    .push(format!("failed reading v7_meta {}: {e}", p.display()));
                None
            }
        },
        None => None,
    };

    // Parse OCR JSONs (if found)
    let ocr_map: HashMap<String, String> = match ocr_found {
        Some((_, ref p)) => match fs::read_to_string(p)
            .ok()
            .and_then(|s| serde_json::from_str::<HashMap<String, String>>(&s).ok())
        {
            Some(m) => m,
            None => {
                report
                    .warnings
                    .push(format!("failed parsing ocr cache {}", p.display()));
                HashMap::new()
            }
        },
        None => HashMap::new(),
    };

    let ocr_empty_map: HashMap<String, String> = match ocr_empty_found {
        Some((_, ref p)) => match fs::read_to_string(p)
            .ok()
            .and_then(|s| serde_json::from_str::<HashMap<String, String>>(&s).ok())
        {
            Some(m) => m,
            None => {
                report
                    .warnings
                    .push(format!("failed parsing ocr empty cache {}", p.display()));
                HashMap::new()
            }
        },
        None => HashMap::new(),
    };

    // Parse facecache index.json for `people` & `asset_people`
    let face_doc: Option<FaceIndexDoc> = match face_found {
        Some((_, ref dir)) => {
            let idx_path = dir.join("index.json");
            if idx_path.is_file() {
                match fs::read_to_string(&idx_path)
                    .ok()
                    .and_then(|s| serde_json::from_str::<FaceIndexDoc>(&s).ok())
                {
                    Some(doc) => Some(doc),
                    None => {
                        report.warnings.push(format!(
                            "failed parsing facecache index {}",
                            idx_path.display()
                        ));
                        None
                    }
                }
            } else {
                None
            }
        }
        None => None,
    };

    let now = now_ms();

    // If dry_run (store == None), tally expected counts without writing to SQLite.
    let Some(store) = store else {
        if let Some(ref doc) = v7_doc {
            report.triage_migrated = doc
                .triage_flags
                .iter()
                .filter(|(id, &f)| valid_asset_ids.contains(*id) && (0..=2).contains(&f))
                .count();
            report.stacks_migrated = doc
                .stacks
                .iter()
                .filter(|s| {
                    !s.id.trim().is_empty()
                        && s.member_ids.iter().any(|m| valid_asset_ids.contains(m))
                })
                .count();
            report.tag_synonyms_migrated = doc.tag_synonyms.len();
            report.tag_parents_migrated = doc.tag_parents.values().map(Vec::len).sum();
            report.shadow_tags_migrated = doc
                .shadow_tags
                .iter()
                .filter(|(id, _)| valid_asset_ids.contains(*id))
                .map(|(_, tags)| tags.len())
                .sum();
            report.exclusive_groups_migrated = doc.exclusive_folder_groups.len();
            report.blueprints_migrated = doc
                .folder_blueprints
                .keys()
                .filter(|fid| valid_folder_ids.contains(*fid))
                .count();
            report.auto_rules_migrated = doc.auto_triage_rules.len();
            report.moodboards_migrated = doc.moodboards.len();
            report.moodboard_nodes_migrated = doc.moodboards.iter().map(|b| b.items.len()).sum();
        }
        report.ocr_entries_migrated = ocr_map
            .iter()
            .filter(|(id, txt)| valid_asset_ids.contains(*id) && !txt.trim().is_empty())
            .count();
        report.ocr_empty_migrated = ocr_empty_map
            .iter()
            .filter(|(id, stamp)| {
                valid_asset_ids.contains(*id)
                    && !stamp.trim().is_empty()
                    && !ocr_map
                        .get(*id)
                        .is_some_and(|t| !t.trim().is_empty())
            })
            .count();
        if let Some(ref fdoc) = face_doc {
            let pids: HashSet<&str> = fdoc
                .people
                .iter()
                .map(|p| p.id.trim())
                .filter(|s| !s.is_empty())
                .collect();
            report.people_migrated = pids.len();
            report.asset_people_migrated = fdoc
                .assign
                .iter()
                .filter(|(aid, _)| valid_asset_ids.contains(*aid))
                .map(|(_, ps)| ps.iter().filter(|p| pids.contains(p.trim())).count())
                .sum();
        }
        return Ok((report, plan));
    };

    // Single ACID transaction for all `STATE_DIR` metadata -> SQLite tables.
    let tx = store
        .conn_mut()
        .transaction_with_behavior(TransactionBehavior::Immediate)?;

    if let Some(doc) = v7_doc {
        // 1. Triage flags -> assets.triage
        {
            let mut stmt = tx.prepare("UPDATE assets SET triage = ?1 WHERE id = ?2")?;
            for (aid, flag) in &doc.triage_flags {
                if valid_asset_ids.contains(aid) && (0..=2).contains(flag) {
                    let changed = stmt.execute(params![flag, aid])?;
                    if changed > 0 {
                        report.triage_migrated += 1;
                    }
                }
            }
        }

        // 2. Stacks -> stacks & stack_members
        {
            let mut stmt_stack = tx.prepare(
                "INSERT OR REPLACE INTO stacks (id, name, lead_asset_id, created_at_ms)
                 VALUES (?1, ?2, ?3, ?4)",
            )?;
            let mut stmt_mem = tx.prepare(
                "INSERT OR IGNORE INTO stack_members (stack_id, asset_id, position)
                 VALUES (?1, ?2, ?3)",
            )?;
            let mut assigned_stack_assets: HashSet<String> = HashSet::new();
            for stk in &doc.stacks {
                let sid = stk.id.trim();
                if sid.is_empty() {
                    continue;
                }
                let mut valid_members = Vec::new();
                for mid in &stk.member_ids {
                    if valid_asset_ids.contains(mid) && assigned_stack_assets.insert(mid.clone()) {
                        valid_members.push(mid.clone());
                    }
                }
                if valid_members.is_empty() {
                    continue;
                }
                let lead = if valid_members.iter().any(|m| m == &stk.lead_item_id) {
                    stk.lead_item_id.clone()
                } else {
                    valid_members[0].clone()
                };
                stmt_stack.execute(params![sid, stk.name, lead, now])?;
                for (pos, mid) in valid_members.iter().enumerate() {
                    stmt_mem.execute(params![sid, mid, pos as i64])?;
                }
                report.stacks_migrated += 1;
            }
        }

        // 3. Tag synonyms -> tag_synonyms
        {
            let mut stmt = tx.prepare(
                "INSERT OR REPLACE INTO tag_synonyms (alias_lower, canonical) VALUES (?1, ?2)",
            )?;
            for (alias, canonical) in &doc.tag_synonyms {
                let a = alias.trim().to_lowercase();
                let c = canonical.trim();
                if !a.is_empty() && !c.is_empty() && a != c.to_lowercase() {
                    stmt.execute(params![a, c])?;
                    report.tag_synonyms_migrated += 1;
                }
            }
        }

        // 4. Tag parents -> tag_parents
        {
            let mut stmt = tx.prepare(
                "INSERT OR IGNORE INTO tag_parents (child_lower, parent_canonical) VALUES (?1, ?2)",
            )?;
            for (child, parents) in &doc.tag_parents {
                let c = child.trim().to_lowercase();
                if c.is_empty() {
                    continue;
                }
                for p in parents {
                    let pt = p.trim();
                    if !pt.is_empty() && pt.to_lowercase() != c {
                        let n = stmt.execute(params![c, pt])?;
                        if n > 0 {
                            report.tag_parents_migrated += 1;
                        }
                    }
                }
            }
        }

        // 5. Shadow tags -> asset_tags (is_shadow = 1)
        {
            let mut stmt_link = tx.prepare(
                "INSERT OR IGNORE INTO asset_tags (asset_id, tag_id, is_shadow)
                 VALUES (?1, ?2, 1)",
            )?;
            for (aid, tags) in &doc.shadow_tags {
                if !valid_asset_ids.contains(aid) {
                    continue;
                }
                for tag in tags {
                    let t = tag.trim();
                    if t.is_empty() {
                        continue;
                    }
                    let tag_id = ensure_shadow_tag_id(&tx, t, now)?;
                    let n = stmt_link.execute(params![aid, tag_id])?;
                    if n > 0 {
                        report.shadow_tags_migrated += 1;
                    }
                }
            }
        }

        // 6. Exclusive folder groups -> exclusive_folder_groups
        {
            let mut stmt = tx.prepare(
                "INSERT OR REPLACE INTO exclusive_folder_groups (id, name, folder_ids_json)
                 VALUES (?1, ?2, ?3)",
            )?;
            for grp in &doc.exclusive_folder_groups {
                let gid = grp.id.trim();
                if gid.is_empty() {
                    continue;
                }
                let fjson = serde_json::to_string(&grp.folder_ids)?;
                stmt.execute(params![gid, grp.name, fjson])?;
                report.exclusive_groups_migrated += 1;
            }
        }

        // 7. Folder blueprints -> folders.blueprint_json
        {
            let mut stmt = tx.prepare("UPDATE folders SET blueprint_json = ?1 WHERE id = ?2")?;
            for (fid, bp_val) in &doc.folder_blueprints {
                if !valid_folder_ids.contains(fid) || bp_val.is_null() {
                    continue;
                }
                let bp_json = serde_json::to_string(bp_val)?;
                let n = stmt.execute(params![bp_json, fid])?;
                if n > 0 {
                    report.blueprints_migrated += 1;
                }
            }
        }

        // 8. Auto-triage rules -> auto_triage_rules
        {
            let mut stmt = tx.prepare(
                "INSERT OR REPLACE INTO auto_triage_rules (id, name, enabled, rule_json, sort_order)
                 VALUES (?1, ?2, ?3, ?4, ?5)",
            )?;
            for (idx, rule_val) in doc.auto_triage_rules.iter().enumerate() {
                let id = rule_val
                    .get("id")
                    .and_then(|v| v.as_str())
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(str::to_string)
                    .unwrap_or_else(|| format!("rule_{idx}"));
                let name = rule_val
                    .get("name")
                    .and_then(|v| v.as_str())
                    .unwrap_or("")
                    .to_string();
                let enabled = rule_val
                    .get("enabled")
                    .and_then(|v| v.as_bool())
                    .unwrap_or(true);
                let rule_json = serde_json::to_string(rule_val)?;
                stmt.execute(params![id, name, i64::from(enabled), rule_json, idx as i64])?;
                report.auto_rules_migrated += 1;
            }
        }

        // 9. Moodboards -> moodboards & moodboard_nodes
        {
            let mut stmt_mb = tx.prepare(
                "INSERT OR REPLACE INTO moodboards (id, name, canvas_state_json, updated_at_ms)
                 VALUES (?1, ?2, ?3, ?4)",
            )?;
            let mut stmt_node = tx.prepare(
                "INSERT OR REPLACE INTO moodboard_nodes (id, board_id, asset_id, x, y, w, h, z_index, note)
                 VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9)",
            )?;
            for (bidx, board) in doc.moodboards.iter().enumerate() {
                let bid = if board.id.trim().is_empty() {
                    format!("mb_{bidx}")
                } else {
                    board.id.trim().to_string()
                };
                let canvas_json = match &board.canvas_state {
                    Some(v) if !v.is_null() => Some(serde_json::to_string(v)?),
                    _ => None,
                };
                let updated_ms = convert_timestamp_ms(board.updated_at, now);
                stmt_mb.execute(params![bid, board.name, canvas_json, updated_ms])?;
                report.moodboards_migrated += 1;

                for (nidx, node) in board.items.iter().enumerate() {
                    if node.item_id.trim().is_empty() {
                        continue;
                    }
                    let nid = if node.id.trim().is_empty() {
                        format!("{bid}_n_{nidx}")
                    } else {
                        node.id.trim().to_string()
                    };
                    stmt_node.execute(params![
                        nid,
                        bid,
                        node.item_id.trim(),
                        node.x,
                        node.y,
                        node.w,
                        node.h,
                        node.z_index,
                        node.note,
                    ])?;
                    report.moodboard_nodes_migrated += 1;
                }
            }
        }
    }

    // 10. OCR text + empty negative cache -> asset_ocr
    if !ocr_map.is_empty() || !ocr_empty_map.is_empty() {
        let mut stmt = tx.prepare(
            "INSERT OR REPLACE INTO asset_ocr (asset_id, text, empty_stamp, lang, updated_at_ms)
             VALUES (?1, ?2, ?3, NULL, ?4)",
        )?;
        let mut written_text: HashSet<String> = HashSet::new();
        for (aid, txt) in &ocr_map {
            if valid_asset_ids.contains(aid) && !txt.trim().is_empty() {
                stmt.execute(params![aid, txt, Option::<String>::None, now])?;
                written_text.insert(aid.clone());
                report.ocr_entries_migrated += 1;
            }
        }
        for (aid, stamp) in &ocr_empty_map {
            if valid_asset_ids.contains(aid)
                && !stamp.trim().is_empty()
                && !written_text.contains(aid)
            {
                stmt.execute(params![aid, "", Some(stamp.as_str()), now])?;
                report.ocr_empty_migrated += 1;
            }
        }
    }

    // 11. Face people & assignments -> people & asset_people
    if let Some(fdoc) = face_doc {
        let mut stmt_person = tx.prepare(
            "INSERT OR REPLACE INTO people (id, name, seq, favorite, hidden)
             VALUES (?1, ?2, ?3, ?4, ?5)",
        )?;
        let mut stmt_ap = tx.prepare(
            "INSERT OR IGNORE INTO asset_people (asset_id, person_id)
             VALUES (?1, ?2)",
        )?;
        let mut inserted_pids: HashSet<String> = HashSet::new();
        for p in &fdoc.people {
            let pid = p.id.trim();
            if pid.is_empty() {
                continue;
            }
            stmt_person.execute(params![
                pid,
                p.name,
                p.seq,
                i64::from(p.favorite.unwrap_or(false)),
                i64::from(p.hidden.unwrap_or(false)),
            ])?;
            if inserted_pids.insert(pid.to_string()) {
                report.people_migrated += 1;
            }
        }
        for (aid, pids) in &fdoc.assign {
            if !valid_asset_ids.contains(aid) {
                continue;
            }
            for pid in pids {
                let p = pid.trim();
                if inserted_pids.contains(p) {
                    let n = stmt_ap.execute(params![aid, p])?;
                    if n > 0 {
                        report.asset_people_migrated += 1;
                    }
                }
            }
        }
    }

    tx.commit()?;
    Ok((report, plan))
}

/// Phase B: Clone/copy out-of-library `STATE_DIR` derived files (`v7_meta`, `ocr`, `semantic`,
/// `facecache`, `vision`, and L0 ASTC prefix files) to the new `<new_library_id>` locations.
/// Source caches are NEVER deleted or modified.
/// Returns a list of newly created paths for rollback if final atomic rename fails.
pub(crate) fn execute_state_clone_plan(
    plan: &StateClonePlan,
    state_dir: &Path,
    new_library_id: &str,
    file_mode: FileCopyMode,
    report: &mut StateMigrationReport,
) -> Vec<PathBuf> {
    let mut created: Vec<PathBuf> = Vec::new();

    // Clone v7_meta & ocr JSONs so M2 Swift ExtendedMetadataStore also picks them up immediately.
    if let Some(ref src) = plan.v7_meta_file {
        let dst = state_dir
            .join("v7_meta")
            .join(format!("{new_library_id}.json"));
        if !dst.exists() {
            match place_entry(src, &dst, file_mode) {
                Ok(_) => {
                    report.v7_state_files_cloned += 1;
                    created.push(dst);
                }
                Err(e) => report
                    .warnings
                    .push(format!("clone v7_meta json failed: {e}")),
            }
        }
    }

    if let Some(ref src) = plan.ocr_file {
        let dst = state_dir
            .join("ocr")
            .join(format!("{new_library_id}.json"));
        if !dst.exists() {
            match place_entry(src, &dst, file_mode) {
                Ok(_) => {
                    report.v7_state_files_cloned += 1;
                    created.push(dst);
                }
                Err(e) => report.warnings.push(format!("clone ocr json failed: {e}")),
            }
        }
    }

    if let Some(ref src) = plan.ocr_empty_file {
        let dst = state_dir
            .join("ocr")
            .join(format!("{new_library_id}.empty.json"));
        if !dst.exists() {
            match place_entry(src, &dst, file_mode) {
                Ok(_) => {
                    report.v7_state_files_cloned += 1;
                    created.push(dst);
                }
                Err(e) => report
                    .warnings
                    .push(format!("clone ocr empty json failed: {e}")),
            }
        }
    }

    // Clone AI / Vision / FaceCache directories
    if let Some(ref src_dir) = plan.semantic_dir {
        let dst_dir = state_dir.join("semantic").join(new_library_id);
        if !dst_dir.exists() {
            match copy_tree_with_mode(src_dir, &dst_dir, file_mode) {
                Ok(st) => {
                    report.semantic_files_migrated = st.files;
                    if dst_dir.exists() {
                        created.push(dst_dir);
                    }
                }
                Err(e) => report
                    .warnings
                    .push(format!("clone semantic cache failed: {e}")),
            }
        }
    }

    if let Some(ref src_dir) = plan.facecache_dir {
        let dst_dir = state_dir.join("facecache").join(new_library_id);
        if !dst_dir.exists() {
            match copy_tree_with_mode(src_dir, &dst_dir, file_mode) {
                Ok(st) => {
                    report.facecache_files_migrated = st.files;
                    if dst_dir.exists() {
                        created.push(dst_dir);
                    }
                }
                Err(e) => report
                    .warnings
                    .push(format!("clone facecache failed: {e}")),
            }
        }
    }

    if let Some(ref src_dir) = plan.vision_dir {
        let dst_dir = state_dir.join("vision").join(new_library_id);
        if !dst_dir.exists() {
            match copy_tree_with_mode(src_dir, &dst_dir, file_mode) {
                Ok(st) => {
                    report.vision_files_migrated = st.files;
                    if dst_dir.exists() {
                        created.push(dst_dir);
                    }
                }
                Err(e) => report
                    .warnings
                    .push(format!("clone vision cache failed: {e}")),
            }
        }
    }

    // Clone L0 ASTC prefix files verbatim (zero binary header parsing, source preserved)
    if !plan.l0_atlas_files.is_empty() {
        let thumb_native = state_dir.join("thumbcache").join("native");
        for (src_file, dst_name) in &plan.l0_atlas_files {
            let dst_file = thumb_native.join(dst_name);
            if dst_file.exists() {
                continue;
            }
            match place_entry(src_file, &dst_file, file_mode) {
                Ok(_) => {
                    report.l0_atlas_files_migrated += 1;
                    created.push(dst_file);
                }
                Err(e) => report
                    .warnings
                    .push(format!("clone L0 atlas {} failed: {e}", dst_name)),
            }
        }
    }

    // Clone perceptual hash cache (`STATE_DIR/phash/<new_library_id>.{sqlite,json}`)
    if !plan.phash_files.is_empty() {
        let phash_dir = state_dir.join("phash");
        for (src_file, dst_name) in &plan.phash_files {
            let dst_file = phash_dir.join(dst_name);
            if dst_file.exists() {
                continue;
            }
            match place_entry(src_file, &dst_file, file_mode) {
                Ok(_) => {
                    report.phash_files_migrated += 1;
                    created.push(dst_file);
                }
                Err(e) => report
                    .warnings
                    .push(format!("clone phash cache {} failed: {e}", dst_name)),
            }
        }
    }

    // Clone Watch Folder dedup ledger (`STATE_DIR/watch-state/<new_library_id>.{sqlite,json}`)
    if !plan.watch_state_files.is_empty() {
        let ws_dir = state_dir.join("watch-state");
        for (src_file, dst_name) in &plan.watch_state_files {
            let dst_file = ws_dir.join(dst_name);
            if dst_file.exists() {
                continue;
            }
            match place_entry(src_file, &dst_file, file_mode) {
                Ok(_) => {
                    report.watch_state_files_migrated += 1;
                    created.push(dst_file);
                }
                Err(e) => report
                    .warnings
                    .push(format!("clone watch-state ledger {} failed: {e}", dst_name)),
            }
        }
    }

    created
}

fn collect_keyed_cache_files<F>(
    dir: &Path,
    candidate_keys: &[String],
    new_library_id: &str,
    record_match: &mut F,
) -> Vec<(PathBuf, String)>
where
    F: FnMut(&str),
{
    if !dir.is_dir() {
        return Vec::new();
    }
    let mut out = Vec::new();
    for old_key in candidate_keys {
        let sqlite_p = dir.join(format!("{old_key}.sqlite"));
        let json_p = dir.join(format!("{old_key}.json"));
        let mut found_any = false;
        if sqlite_p.is_file() {
            found_any = true;
            out.push((sqlite_p, format!("{new_library_id}.sqlite")));
            for side in ["-wal", "-shm"] {
                let sp = dir.join(format!("{old_key}.sqlite{side}"));
                if sp.is_file() {
                    out.push((sp, format!("{new_library_id}.sqlite{side}")));
                }
            }
        }
        if json_p.is_file() {
            found_any = true;
            out.push((json_p, format!("{new_library_id}.json")));
        }
        if found_any {
            record_match(old_key);
            break;
        }
    }
    out
}

/// Build a clone plan for inheriting out-of-library `STATE_DIR` derived caches directly
/// from an existing `old_library_id` (e.g. In-Place → `.trovelib` archival upgrade).
pub(crate) fn build_state_clone_plan_for_key(
    src_root: &Path,
    old_library_id: &str,
    state_dir: &Path,
    new_library_id: &str,
    migrate_ai_cache: bool,
) -> (StateMigrationReport, StateClonePlan) {
    let mut report = StateMigrationReport::default();
    let mut plan = StateClonePlan::default();
    if !state_dir.is_dir() {
        return (report, plan);
    }

    let (mut cand_keys, mut l0_keys) = discover_candidate_keys(src_root, state_dir, new_library_id);
    if !old_library_id.is_empty() && old_library_id != new_library_id {
        if !cand_keys.iter().any(|k| k == old_library_id) {
            cand_keys.insert(0, old_library_id.to_string());
        }
        if !l0_keys.iter().any(|k| k == old_library_id) {
            l0_keys.insert(0, old_library_id.to_string());
        }
    }

    let mut matched_set: HashSet<String> = HashSet::new();
    let mut record_match = |k: &str| {
        if matched_set.insert(k.to_string()) {
            report.matched_keys.push(k.to_string());
        }
    };

    if migrate_ai_cache {
        if let Some((k, p)) = first_nonempty_dir(&state_dir.join("semantic"), &cand_keys) {
            record_match(&k);
            plan.semantic_dir = Some(p);
        }
        if let Some((k, p)) = first_nonempty_dir(&state_dir.join("facecache"), &cand_keys) {
            record_match(&k);
            plan.facecache_dir = Some(p);
        }
        if let Some((k, p)) = first_nonempty_dir(&state_dir.join("vision"), &cand_keys) {
            record_match(&k);
            plan.vision_dir = Some(p);
        }
        let thumb_native = state_dir.join("thumbcache").join("native");
        if thumb_native.is_dir() {
            if let Ok(rd) = fs::read_dir(&thumb_native) {
                let files: Vec<(String, PathBuf)> = rd
                    .flatten()
                    .filter(|e| e.file_type().is_ok_and(|t| t.is_file()))
                    .filter_map(|e| Some((e.file_name().to_str()?.to_string(), e.path())))
                    .collect();
                for old_key in &l0_keys {
                    let prefix = format!("l0_{old_key}_");
                    let matched: Vec<(PathBuf, String)> = files
                        .iter()
                        .filter_map(|(name, path)| {
                            let rest = name.strip_prefix(&prefix)?;
                            if rest.is_empty() {
                                return None;
                            }
                            Some((path.clone(), format!("l0_{new_library_id}_{rest}")))
                        })
                        .collect();
                    if !matched.is_empty() {
                        record_match(old_key);
                        plan.l0_atlas_files = matched;
                        break;
                    }
                }
            }
        }
    }

    plan.phash_files = collect_keyed_cache_files(
        &state_dir.join("phash"),
        &cand_keys,
        new_library_id,
        &mut record_match,
    );
    plan.watch_state_files = collect_keyed_cache_files(
        &state_dir.join("watch-state"),
        &cand_keys,
        new_library_id,
        &mut record_match,
    );

    (report, plan)
}

/// Remove newly created `STATE_DIR` clone outputs on rollback (never touches source files).
pub(crate) fn rollback_created_state_paths(paths: &[PathBuf]) {
    for p in paths {
        if p.is_dir() {
            let _ = fs::remove_dir_all(p);
        } else if p.is_file() {
            let _ = fs::remove_file(p);
        }
    }
}
