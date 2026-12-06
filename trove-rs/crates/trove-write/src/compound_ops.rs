//! Phase 0/1 Compound Asset, Traits, and Cross-Asset Link operations
//! (`compound.group`, `compound.dissolve`, `compound.set_primary`, `compound.edit_members`,
//! `compound.reconcile`, `asset.set_traits`, `asset.link`) via `trove-store`.

use serde_json::{json, Map, Value};
use std::collections::{BTreeSet, HashMap, HashSet};
use std::path::Path;
use trove_core::Library;
use trove_types::{trait_bit_from_name, CompoundKind};

use crate::actions::catalog::str_list_opt;
use crate::atomic::{WResult, WriteError};
use crate::store_ops::{
    ensure_store_v3, map_store_err_not_found as map_se, with_locked_writable_store,
    with_managed_store,
};

fn kw_force(kw: &Map<String, Value>) -> bool {
    kw.get("force").and_then(|v| v.as_bool()).unwrap_or(false)
}

fn parse_roles_map(val: Option<&Value>) -> HashMap<String, String> {
    let mut out = HashMap::new();
    if let Some(obj) = val.and_then(|v| v.as_object()) {
        for (k, v) in obj {
            if let Some(s) = v.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                out.insert(k.clone(), s.to_string());
            }
        }
    }
    out
}

pub fn compound_group(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Value> {
    ensure_store_v3(lib, loaded_lib, "compound.group")?;
    let mut member_ids = str_list_opt(kw, "member_ids").unwrap_or_default();
    let ids_list = str_list_opt(kw, "ids").unwrap_or_default();
    let explicit_primary = kw
        .get("primary_id")
        .or_else(|| kw.get("primaryId"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let primary_id = explicit_primary
        .or_else(|| ids_list.first().cloned())
        .or_else(|| member_ids.first().cloned())
        .ok_or_else(|| WriteError::BadRequest("compound.group：缺少 primary_id 或 ids".into()))?;
    for id in ids_list {
        if id != primary_id && !member_ids.contains(&id) {
            member_ids.push(id);
        }
    }
    member_ids.retain(|id| id != &primary_id);
    if member_ids.is_empty() {
        return Err(WriteError::BadRequest(
            "compound.group：至少需要 2 个不同条目才能合并为复合资产".into(),
        ));
    }
    let kind_raw = kw
        .get("compound_kind")
        .or_else(|| kw.get("compoundKind"))
        .and_then(|v| v.as_str())
        .unwrap_or("custom_bundle");
    let kind = CompoundKind::from_key(kind_raw).ok_or_else(|| {
        WriteError::BadRequest(format!("compound.group：无效的 compound_kind：{kind_raw}"))
    })?;
    let roles = parse_roles_map(kw.get("roles"));
    let roles_opt = if roles.is_empty() { None } else { Some(&roles) };

    with_locked_writable_store(lib, loaded_lib, kw_force(kw), |store, _| {
        let rep = store
            .group_compound_assets(&primary_id, &member_ids, kind, roles_opt, "合并为复合资产")
            .map_err(map_se)?;
        Ok(json!({
            "action": "compound.group",
            "primaryId": primary_id,
            "compoundKind": kind.key(),
            "seq": rep.seq,
            "touchedAssetIds": rep.touched_asset_ids,
            "history": rep.history,
        }))
    })
}

pub fn compound_dissolve(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Value> {
    ensure_store_v3(lib, loaded_lib, "compound.dissolve")?;
    let iid = kw
        .get("iid")
        .or_else(|| kw.get("id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| WriteError::BadRequest("compound.dissolve：缺少 iid".into()))?;

    with_locked_writable_store(lib, loaded_lib, kw_force(kw), |store, _| {
        let (restored_ids, rep) = store
            .dissolve_compound_asset(iid, "拆散复合资产")
            .map_err(map_se)?;
        Ok(json!({
            "action": "compound.dissolve",
            "id": iid,
            "restoredIds": restored_ids,
            "seq": rep.seq,
            "touchedAssetIds": rep.touched_asset_ids,
            "history": rep.history,
        }))
    })
}

pub fn compound_set_primary(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Value> {
    ensure_store_v3(lib, loaded_lib, "compound.set_primary")?;
    let iid = kw
        .get("iid")
        .or_else(|| kw.get("id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| WriteError::BadRequest("compound.set_primary：缺少 iid".into()))?;
    let member = kw
        .get("member")
        .or_else(|| kw.get("member_id"))
        .or_else(|| kw.get("rel_path"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| WriteError::BadRequest("compound.set_primary：缺少 member".into()))?;

    with_locked_writable_store(lib, loaded_lib, kw_force(kw), |store, _| {
        let rep = store
            .set_compound_primary(iid, member, "切换复合资产主文件")
            .map_err(map_se)?;
        Ok(json!({
            "action": "compound.set_primary",
            "id": iid,
            "member": member,
            "seq": rep.seq,
            "touchedAssetIds": rep.touched_asset_ids,
            "history": rep.history,
        }))
    })
}

pub fn compound_edit_members(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Value> {
    ensure_store_v3(lib, loaded_lib, "compound.edit_members")?;
    let iid = kw
        .get("iid")
        .or_else(|| kw.get("id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| WriteError::BadRequest("compound.edit_members：缺少 iid".into()))?;
    let add_ids = str_list_opt(kw, "add_ids").unwrap_or_default();
    let remove_ids = str_list_opt(kw, "remove_ids").unwrap_or_default();
    let role_updates = parse_roles_map(kw.get("roles"));

    with_locked_writable_store(lib, loaded_lib, kw_force(kw), |store, _| {
        let rep = store
            .edit_compound_members(iid, &add_ids, &remove_ids, &role_updates, "编辑复合资产成员")
            .map_err(map_se)?;
        Ok(json!({
            "action": "compound.edit_members",
            "id": iid,
            "seq": rep.seq,
            "touchedAssetIds": rep.touched_asset_ids,
            "history": rep.history,
        }))
    })
}

fn normalize_reconcile_dir(raw: &str) -> WResult<String> {
    let norm = raw.trim().replace('\\', "/");
    let trimmed = norm.trim_matches('/');
    if trimmed.is_empty() || trimmed == "." {
        return Ok(String::new());
    }
    if trimmed.split('/').any(|seg| seg == "..") {
        return Err(WriteError::BadRequest(format!(
            "compound.reconcile：目录路径禁止包含上级跳转（..）：{raw}"
        )));
    }
    Ok(trimmed.to_string())
}

fn parse_reconcile_scope(kw: &Map<String, Value>) -> WResult<(Option<String>, Option<BTreeSet<String>>)> {
    let root_id = kw
        .get("root_id")
        .or_else(|| kw.get("rootId"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    if root_id.as_deref() == Some("virtual") {
        return Err(WriteError::BadRequest(
            "compound.reconcile：不支持对 virtual 虚拟资产根执行文件级复合对账".into(),
        ));
    }

    let mut dirs_set: BTreeSet<String> = BTreeSet::new();
    let mut has_explicit_dirs = false;
    if let Some(arr) = kw.get("dirs").and_then(|v| v.as_array()) {
        has_explicit_dirs = true;
        for item in arr {
            if let Some(s) = item.as_str() {
                dirs_set.insert(normalize_reconcile_dir(s)?);
            }
        }
    }
    if let Some(single) = kw.get("dir").and_then(|v| v.as_str()) {
        has_explicit_dirs = true;
        dirs_set.insert(normalize_reconcile_dir(single)?);
    }
    let dir_filter = if has_explicit_dirs {
        Some(dirs_set)
    } else {
        None
    };
    Ok((root_id, dir_filter))
}

pub fn preview_compound_reconcile(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<(Vec<String>, Value)> {
    ensure_store_v3(lib, loaded_lib, "compound.reconcile")?;
    let (root_id_opt, dir_filter) = parse_reconcile_scope(kw)?;
    with_managed_store(lib, loaded_lib, |store| {
        let targets = store
            .collect_reconcile_targets_v2(root_id_opt.as_deref(), dir_filter.as_ref())
            .map_err(map_se)?;
        let mut root_ids: Vec<String> = Vec::with_capacity(targets.len());
        let mut dirs_scanned: usize = 0;
        let mut bundles_formed: usize = 0;
        let mut members_absorbed: usize = 0;
        let mut planned_summaries: Vec<Value> = Vec::new();
        let mut lines: Vec<String> = Vec::new();

        for (rid, dirs) in &targets {
            root_ids.push(rid.clone());
            dirs_scanned += dirs.len();
            let hints = store.load_compound_exif_hints(rid).map_err(map_se)?;
            let planned = store
                .preview_compound_reconcile_v2(rid, dirs, &hints)
                .map_err(map_se)?;
            for b in planned {
                let mcount = b.members.len();
                let absorbed = mcount.saturating_sub(1);
                bundles_formed += 1;
                members_absorbed += absorbed;
                if planned_summaries.len() < 64 {
                    planned_summaries.push(json!({
                        "rootId": rid,
                        "dirRel": b.dir_rel,
                        "groupKey": b.group_key,
                        "compoundKind": b.compound_kind.key(),
                        "primaryAssetId": b.primary_asset_id,
                        "memberCount": mcount,
                    }));
                }
                if lines.len() < 20 {
                    lines.push(format!(
                        "[{}] {}{} -> {} 个成员（主资产 {}）",
                        b.compound_kind.key(),
                        if b.dir_rel.is_empty() { "" } else { &b.dir_rel },
                        if b.dir_rel.is_empty() {
                            b.group_key.clone()
                        } else {
                            format!("/{}", b.group_key)
                        },
                        mcount,
                        b.primary_asset_id
                    ));
                }
            }
        }

        let header = format!(
            "复合重对账预览：扫描 {} 个目录（{} 个库根），计划聚合 {} 组复合资产，吸收 {} 个从属成员（遵循拆散豁免与锁定策略，原位零磁盘写入）",
            dirs_scanned,
            root_ids.len(),
            bundles_formed,
            members_absorbed
        );
        lines.insert(0, header);
        let extra = json!({
            "rootIds": root_ids,
            "dirsScanned": dirs_scanned,
            "bundlesFormed": bundles_formed,
            "membersAbsorbed": members_absorbed,
            "plannedBundles": planned_summaries,
        });
        Ok((lines, extra))
    })
}

pub fn compound_reconcile(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Value> {
    ensure_store_v3(lib, loaded_lib, "compound.reconcile")?;
    let (root_id_opt, dir_filter) = parse_reconcile_scope(kw)?;

    with_locked_writable_store(lib, loaded_lib, kw_force(kw), |store, _| {
        if !store.is_writable() {
            return Err(WriteError::Refused(
                "拒绝写入：当前库处于只读保护或离线预览态".into(),
            ));
        }

        let targets = store
            .collect_reconcile_targets_v2(root_id_opt.as_deref(), dir_filter.as_ref())
            .map_err(map_se)?;
        let mut root_ids: Vec<String> = Vec::with_capacity(targets.len());
        let mut dirs_scanned: usize = 0;
        let mut bundles_formed: usize = 0;
        let mut members_absorbed: usize = 0;
        let mut primaries_promoted: usize = 0;
        let mut touched_asset_ids: Vec<String> = Vec::new();
        let mut seen_touched: HashSet<String> = HashSet::new();

        for (rid, dirs) in &targets {
            root_ids.push(rid.clone());
            dirs_scanned += dirs.len();
            if dirs.is_empty() {
                continue;
            }
            let hints = store.load_compound_exif_hints(rid).map_err(map_se)?;
            let rep = store
                .reconcile_compound_dirs(rid, dirs, &hints)
                .map_err(map_se)?;
            bundles_formed += rep.bundles_formed;
            members_absorbed += rep.members_absorbed;
            primaries_promoted += rep.primaries_promoted;
            for aid in rep.touched_asset_ids {
                if seen_touched.insert(aid.clone()) {
                    touched_asset_ids.push(aid);
                }
            }
        }

        let history = store.history_state().map_err(map_se)?;
        Ok(json!({
            "action": "compound.reconcile",
            "rootIds": root_ids,
            "dirsScanned": dirs_scanned,
            "bundlesFormed": bundles_formed,
            "membersAbsorbed": members_absorbed,
            "primariesPromoted": primaries_promoted,
            "touchedAssetIds": touched_asset_ids,
            "history": history,
        }))
    })
}

fn parse_traits_mask(val: Option<&Value>) -> WResult<u64> {
    let Some(v) = val else {
        return Ok(0);
    };
    if v.is_null() {
        return Ok(0);
    }
    if let Some(n) = v.as_u64() {
        return Ok(n);
    }
    if let Some(s) = v.as_str() {
        let mut mask = 0u64;
        for part in s.split(|c: char| c == ',' || c.is_whitespace()) {
            let t = part.trim();
            if t.is_empty() {
                continue;
            }
            let bit = trait_bit_from_name(t)
                .ok_or_else(|| WriteError::BadRequest(format!("未知的 trait 名称：{t}")))?;
            mask |= bit;
        }
        return Ok(mask);
    }
    if let Some(arr) = v.as_array() {
        let mut mask = 0u64;
        for item in arr {
            if let Some(s) = item.as_str() {
                let bit = trait_bit_from_name(s)
                    .ok_or_else(|| WriteError::BadRequest(format!("未知的 trait 名称：{s}")))?;
                mask |= bit;
            } else if let Some(b) = item.as_u64() {
                if b < 64 {
                    mask |= 1u64 << b;
                }
            }
        }
        return Ok(mask);
    }
    Err(WriteError::BadRequest("traits 参数格式无效".into()))
}

pub fn asset_set_traits(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Value> {
    ensure_store_v3(lib, loaded_lib, "asset.set_traits")?;
    let mut ids = str_list_opt(kw, "ids").unwrap_or_default();
    if let Some(iid) = kw
        .get("iid")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        if !ids.iter().any(|x| x == iid) {
            ids.push(iid.to_string());
        }
    }
    if ids.is_empty() {
        return Err(WriteError::BadRequest("asset.set_traits：缺少 ids 或 iid".into()));
    }
    let add_mask = parse_traits_mask(kw.get("add_traits").or_else(|| kw.get("addTraits")))?;
    let remove_mask = parse_traits_mask(kw.get("remove_traits").or_else(|| kw.get("removeTraits")))?;
    if add_mask == 0 && remove_mask == 0 {
        return Err(WriteError::BadRequest(
            "asset.set_traits：add_traits 与 remove_traits 不能同时为空".into(),
        ));
    }

    with_locked_writable_store(lib, loaded_lib, kw_force(kw), |store, _| {
        let rep = store
            .set_asset_traits_batch(&ids, add_mask, remove_mask, "更新资产特征标记")
            .map_err(map_se)?;
        Ok(json!({
            "action": "asset.set_traits",
            "addMask": add_mask,
            "removeMask": remove_mask,
            "seq": rep.seq,
            "touchedAssetIds": rep.touched_asset_ids,
            "history": rep.history,
        }))
    })
}

pub fn asset_link(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Value> {
    ensure_store_v3(lib, loaded_lib, "asset.link")?;
    let src_id = kw
        .get("src_id")
        .or_else(|| kw.get("srcId"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| WriteError::BadRequest("asset.link：缺少 src_id".into()))?;
    let dst_id = kw
        .get("dst_id")
        .or_else(|| kw.get("dstId"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| WriteError::BadRequest("asset.link：缺少 dst_id".into()))?;
    let link_kind = kw
        .get("link_kind")
        .or_else(|| kw.get("linkKind"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .unwrap_or("related");
    let remove = kw.get("remove").and_then(|v| v.as_bool()).unwrap_or(false);
    let meta_json = match kw.get("meta_json").or_else(|| kw.get("metaJson")) {
        Some(Value::String(s)) => Some(s.clone()),
        Some(v) if !v.is_null() => Some(serde_json::to_string(v).unwrap_or_default()),
        _ => None,
    };

    with_locked_writable_store(lib, loaded_lib, kw_force(kw), |store, _| {
        let rep = store
            .link_assets(
                src_id,
                dst_id,
                link_kind,
                meta_json,
                remove,
                if remove { "解除资产关联" } else { "建立资产关联" },
            )
            .map_err(map_se)?;
        Ok(json!({
            "action": "asset.link",
            "srcId": src_id,
            "dstId": dst_id,
            "linkKind": link_kind,
            "removed": remove,
            "seq": rep.seq,
            "touchedAssetIds": rep.touched_asset_ids,
            "history": rep.history,
        }))
    })
}
