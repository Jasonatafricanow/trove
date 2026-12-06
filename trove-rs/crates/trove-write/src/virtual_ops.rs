//! Phase 0 Virtual / Inline asset operations (`virtual.create`, `virtual.update`, `virtual.materialize`)
//! with 1:1 open-file anti-lock-in materialization (`.prompt.md` / `.md` / `.<lang>` / `.tokens.json` /
//! `.webloc` + `.url` / `.workflow.json`) and strict out-of-library path boundaries.

use serde_json::{json, Map, Value};
use std::fs;
use std::path::{Path, PathBuf};
use trove_core::asset::clean_name;
use trove_core::Library;
use trove_store::{AssetPayloadRow, VirtualAssetCreate, VirtualAssetUpdate};

use crate::actions::catalog::str_list_opt;
use crate::atomic::{WResult, WriteError};
use crate::export::validate_out_dir;
use crate::store_ops::{
    ensure_store_v3, map_store_err_not_found as map_se, with_locked_writable_store,
    with_managed_store,
};

pub fn virtual_create(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Value> {
    ensure_store_v3(lib, loaded_lib, "virtual.create")?;
    let payload_kind = kw
        .get("payload_kind")
        .or_else(|| kw.get("payloadKind"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| WriteError::BadRequest("virtual.create：缺少 payload_kind".into()))?
        .to_string();
    let name = kw
        .get("name")
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let body_text = kw
        .get("body_text")
        .or_else(|| kw.get("bodyText"))
        .and_then(|v| v.as_str())
        .unwrap_or("")
        .to_string();
    let body_json = match kw.get("body_json").or_else(|| kw.get("bodyJson")) {
        Some(Value::String(s)) => Some(s.clone()),
        Some(v) if !v.is_null() => Some(serde_json::to_string(v).unwrap_or_default()),
        _ => None,
    };
    let url = kw
        .get("url")
        .and_then(|v| v.as_str())
        .map(str::to_string);
    let annotation = kw
        .get("annotation")
        .and_then(|v| v.as_str())
        .map(str::to_string);
    let code_lang = kw
        .get("code_lang")
        .or_else(|| kw.get("codeLang"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let thumb_rel_path = kw
        .get("thumb_rel_path")
        .or_else(|| kw.get("thumbRelPath"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);
    let tags = str_list_opt(kw, "tags").unwrap_or_default();
    let folder_ids = str_list_opt(kw, "folders")
        .or_else(|| str_list_opt(kw, "folder_ids"))
        .unwrap_or_default();
    let star = kw.get("star").and_then(|v| v.as_i64());
    let domain = match kw
        .get("domain")
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        Some(raw) => match trove_types::AssetDomain::from_key(raw) {
            Some(d) if d != trove_types::AssetDomain::Unknown => Some(d as u8),
            _ => {
                return Err(WriteError::BadRequest(format!(
                    "virtual.create：不支持的 domain：{raw}"
                )));
            }
        },
        None => None,
    };

    let req = VirtualAssetCreate {
        payload_kind: payload_kind.clone(),
        name,
        body_text,
        body_json,
        url,
        annotation,
        tags,
        folder_ids,
        star,
        thumb_rel_path,
        code_lang,
        domain,
        ..Default::default()
    };

    let force = kw.get("force").and_then(|v| v.as_bool()).unwrap_or(false);
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let (id, rep) = store
            .create_virtual_asset(req, "新建轻量资产")
            .map_err(map_se)?;
        Ok(json!({
            "action": "virtual.create",
            "id": id,
            "payloadKind": payload_kind,
            "seq": rep.seq,
            "touchedAssetIds": rep.touched_asset_ids,
            "history": rep.history,
        }))
    })
}

pub fn virtual_update(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Value> {
    ensure_store_v3(lib, loaded_lib, "virtual.update")?;
    let asset_id = kw
        .get("iid")
        .or_else(|| kw.get("id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| WriteError::BadRequest("virtual.update：缺少 iid".into()))?
        .to_string();

    let body_json = if kw.contains_key("body_json") || kw.contains_key("bodyJson") {
        match kw.get("body_json").or_else(|| kw.get("bodyJson")) {
            Some(Value::Null) => Some(None),
            Some(Value::String(s)) => Some(Some(s.clone())),
            Some(v) => Some(Some(serde_json::to_string(v).unwrap_or_default())),
            None => None,
        }
    } else {
        None
    };

    let req = VirtualAssetUpdate {
        asset_id: asset_id.clone(),
        name: kw.get("name").and_then(|v| v.as_str()).map(str::to_string),
        body_text: kw
            .get("body_text")
            .or_else(|| kw.get("bodyText"))
            .and_then(|v| v.as_str())
            .map(str::to_string),
        body_json,
        preview_text: kw
            .get("preview_text")
            .or_else(|| kw.get("previewText"))
            .and_then(|v| v.as_str())
            .map(str::to_string),
        url: kw.get("url").and_then(|v| v.as_str()).map(str::to_string),
        annotation: kw
            .get("annotation")
            .and_then(|v| v.as_str())
            .map(str::to_string),
        code_lang: kw
            .get("code_lang")
            .or_else(|| kw.get("codeLang"))
            .and_then(|v| v.as_str())
            .map(str::to_string),
        ..Default::default()
    };

    let force = kw.get("force").and_then(|v| v.as_bool()).unwrap_or(false);
    with_locked_writable_store(lib, loaded_lib, force, |store, _| {
        let rep = store
            .update_virtual_asset(req, "更新轻量资产")
            .map_err(map_se)?;
        Ok(json!({
            "action": "virtual.update",
            "id": asset_id,
            "seq": rep.seq,
            "touchedAssetIds": rep.touched_asset_ids,
            "history": rep.history,
        }))
    })
}

fn code_snippet_ext(code_lang: Option<&str>) -> &'static str {
    match code_lang.unwrap_or("").to_ascii_lowercase().as_str() {
        "swift" => "swift",
        "rust" | "rs" => "rs",
        "python" | "py" => "py",
        "javascript" | "js" => "js",
        "typescript" | "ts" => "ts",
        "css" => "css",
        "html" => "html",
        "glsl" => "glsl",
        "wgsl" => "wgsl",
        "metal" => "metal",
        "hlsl" => "hlsl",
        "json" => "json",
        "yaml" | "yml" => "yaml",
        "toml" => "toml",
        _ => "txt",
    }
}

/// Predict the open-standard materialized filename(s) for a Virtual asset given a sanitized stem.
pub fn preview_materialized_filenames(
    safe_stem: &str,
    payload_kind: &str,
    code_lang: Option<&str>,
) -> Vec<String> {
    match payload_kind {
        "prompt_template" => vec![format!("{safe_stem}.prompt.md")],
        "markdown_note" => vec![format!("{safe_stem}.md")],
        "code_snippet" => vec![format!("{safe_stem}.{}", code_snippet_ext(code_lang))],
        "palette" | "gradient" | "easing_curve" | "design_tokens" => {
            vec![format!("{safe_stem}.tokens.json")]
        }
        "comfy_workflow" => vec![format!("{safe_stem}.workflow.json")],
        "web_bookmark" | "cloud_ref" => {
            vec![format!("{safe_stem}.webloc"), format!("{safe_stem}.url")]
        }
        _ => vec![format!("{safe_stem}.json")],
    }
}

/// Write a Virtual asset payload out to `out_dir` as open, tool-independent standard files
/// (anti-lock-in guarantee: `.prompt.md` / `.md` / `.<lang>` / `.tokens.json` / `.webloc`+`.url` / `.workflow.json`).
/// Never overwrites existing files (auto-suffixes `-1`, `-2`, ...).
pub fn materialize_payload_to_dir(
    name: &str,
    url: &str,
    tags: &[String],
    payload: &AssetPayloadRow,
    code_lang: Option<&str>,
    out_dir: &Path,
) -> WResult<Vec<PathBuf>> {
    materialize_payload_to_dir_with_stem(name, None, url, tags, payload, code_lang, out_dir)
}

/// Same as [`materialize_payload_to_dir`], allowing callers (e.g. `export.transform` with
/// `filename_template`) to supply an explicit sanitized output filename stem.
pub fn materialize_payload_to_dir_with_stem(
    name: &str,
    stem_override: Option<&str>,
    url: &str,
    tags: &[String],
    payload: &AssetPayloadRow,
    code_lang: Option<&str>,
    out_dir: &Path,
) -> WResult<Vec<PathBuf>> {
    fs::create_dir_all(out_dir).map_err(|e| WriteError::Io(e.to_string()))?;
    let safe_base = stem_override
        .and_then(|s| clean_name(s).ok())
        .filter(|c| !c.is_empty())
        .or_else(|| clean_name(name).ok().filter(|c| !c.is_empty()))
        .unwrap_or_else(|| payload.asset_id.clone());

    let alloc_path = |base: &str, ext: &str| -> PathBuf {
        let mut cand = out_dir.join(format!("{base}.{ext}"));
        if !cand.exists() {
            return cand;
        }
        for n in 1..=200 {
            cand = out_dir.join(format!("{base}-{n}.{ext}"));
            if !cand.exists() {
                return cand;
            }
        }
        out_dir.join(format!("{base}-{}.{ext}", crate::atomic::now_ms()))
    };

    let write_bytes = |dst: &Path, bytes: &[u8]| -> WResult<()> {
        fs::write(dst, bytes).map_err(|e| WriteError::Io(e.to_string()))
    };

    let mut written = Vec::new();
    match payload.payload_kind.as_str() {
        "prompt_template" => {
            let dst = alloc_path(&safe_base, "prompt.md");
            let mut doc = String::new();
            doc.push_str("---\n");
            doc.push_str(&format!("title: {}\n", serde_json::to_string(name).unwrap_or_else(|_| "\"\"".into())));
            doc.push_str("kind: prompt_template\n");
            if !tags.is_empty() {
                doc.push_str(&format!("tags: {}\n", serde_json::to_string(tags).unwrap_or_else(|_| "[]".into())));
            }
            doc.push_str("---\n\n");
            doc.push_str(&payload.body_text);
            if !doc.ends_with('\n') {
                doc.push('\n');
            }
            write_bytes(&dst, doc.as_bytes())?;
            written.push(dst);
        }
        "markdown_note" => {
            let dst = alloc_path(&safe_base, "md");
            write_bytes(&dst, payload.body_text.as_bytes())?;
            written.push(dst);
        }
        "code_snippet" => {
            let ext = code_snippet_ext(code_lang);
            let dst = alloc_path(&safe_base, ext);
            write_bytes(&dst, payload.body_text.as_bytes())?;
            written.push(dst);
        }
        "palette" | "gradient" | "easing_curve" | "design_tokens" => {
            let dst = alloc_path(&safe_base, "tokens.json");
            let content = payload
                .body_json
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(payload.body_text.as_str());
            write_bytes(&dst, content.as_bytes())?;
            written.push(dst);
        }
        "comfy_workflow" => {
            let dst = alloc_path(&safe_base, "workflow.json");
            let content = payload
                .body_json
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(payload.body_text.as_str());
            write_bytes(&dst, content.as_bytes())?;
            written.push(dst);
        }
        "web_bookmark" | "cloud_ref" => {
            let target_url = if !url.trim().is_empty() {
                url.trim()
            } else {
                payload.body_text.trim()
            };
            let url_dst = alloc_path(&safe_base, "url");
            write_bytes(&url_dst, format!("[InternetShortcut]\nURL={target_url}\n").as_bytes())?;
            written.push(url_dst);

            let webloc_dst = alloc_path(&safe_base, "webloc");
            let escaped = trove_store::xml_escape(target_url);
            let plist = format!(
                "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n<plist version=\"1.0\">\n<dict>\n\t<key>URL</key>\n\t<string>{escaped}</string>\n</dict>\n</plist>\n"
            );
            write_bytes(&webloc_dst, plist.as_bytes())?;
            written.push(webloc_dst);
        }
        _ => {
            let dst = alloc_path(&safe_base, "json");
            let content = payload
                .body_json
                .as_deref()
                .filter(|s| !s.trim().is_empty())
                .unwrap_or(payload.body_text.as_str());
            write_bytes(&dst, content.as_bytes())?;
            written.push(dst);
        }
    }
    Ok(written)
}

pub fn virtual_materialize(
    lib: &Path,
    loaded_lib: Option<&Library>,
    kw: &Map<String, Value>,
) -> WResult<Value> {
    ensure_store_v3(lib, loaded_lib, "virtual.materialize")?;
    let asset_id = kw
        .get("iid")
        .or_else(|| kw.get("id"))
        .and_then(|v| v.as_str())
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| WriteError::BadRequest("virtual.materialize：缺少 iid".into()))?;
    let out_dir_raw = kw
        .get("out_dir")
        .and_then(|v| v.as_str())
        .unwrap_or("");
    let out_dir = validate_out_dir(lib, out_dir_raw)?;

    with_managed_store(lib, loaded_lib, |store| {
        let payload = store
            .load_asset_payload(asset_id)
            .map_err(map_se)?
            .ok_or_else(|| WriteError::NotFound(format!("虚拟资产不存在：{asset_id}")))?;
        let dm = store.load_asset_domain_meta(asset_id).map_err(map_se)?;
        let (deltas, _) = store
            .load_asset_deltas_by_ids(&[asset_id.to_string()])
            .map_err(map_se)?;
        let d = deltas
            .first()
            .ok_or_else(|| WriteError::NotFound(format!("条目不存在：{asset_id}")))?;
        let paths = materialize_payload_to_dir(
            &d.asset.name,
            &d.asset.url,
            &d.tags,
            &payload,
            dm.as_ref().and_then(|m| m.code_lang.as_deref()),
            &out_dir,
        )?;
        let out_strs: Vec<String> = paths.iter().map(|p| p.to_string_lossy().into_owned()).collect();
        Ok(json!({
            "action": "virtual.materialize",
            "id": asset_id,
            "payloadKind": payload.payload_kind,
            "files": out_strs,
        }))
    })
}
