//! AI generation metadata parsers: ComfyUI (including rgthree Power Lora Loader),
//! A1111/Forge, Flux, NovelAI, Midjourney, Draw Things, InvokeAI, SwarmUI, XMP & Video AI.

use serde_json::Value;
use std::collections::{HashMap, HashSet};

use super::AiMeta;

/// Parse AI video generator metadata (Sora, Kling, Runway, Veo, Luma, Pika, Wan, ComfyUI VideoHelperSuite)
/// from MP4/MOV container comments, descriptions, tool strings, or C2PA JUMBF strings.
pub(crate) fn parse_ai_from_video_text(raw: &str, tool_hint: Option<&str>) -> Option<AiMeta> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    // 1. Standard JSON / ComfyUI / A1111 / Midjourney formats (e.g. ComfyUI VideoHelperSuite `comment` JSON)
    if let Some(meta) = parse_ai_from_any_text(trimmed) {
        return Some(meta);
    }
    // 2. JSON wrapper with nested `prompt` / `workflow` keys (ComfyUI VHS writes `{"prompt": {...}, "workflow": {...}}`)
    if trimmed.starts_with('{') {
        if let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(trimmed) {
            let wf_str = obj
                .get("workflow")
                .map(|w| if let Some(s) = w.as_str() { s.to_string() } else { w.to_string() });
            if let Some(p_val) = obj.get("prompt") {
                if let Some(ps) = p_val.as_str() {
                    if let Some(meta) = parse_comfyui_prompt_json(ps, wf_str.as_deref()) {
                        return Some(meta);
                    }
                    if !ps.trim().is_empty() {
                        let gen = obj
                            .get("generator")
                            .or_else(|| obj.get("model"))
                            .or_else(|| obj.get("provider"))
                            .and_then(Value::as_str)
                            .map(str::to_string)
                            .or_else(|| detect_video_ai_generator(trimmed, tool_hint));
                        if gen.is_some() || obj.contains_key("negative_prompt") || obj.contains_key("seed") {
                            return Some(AiMeta {
                                generator: gen.or_else(|| Some("ai_video".to_string())),
                                prompt: ps.trim().to_string(),
                                negative_prompt: obj
                                    .get("negative_prompt")
                                    .and_then(Value::as_str)
                                    .unwrap_or("")
                                    .trim()
                                    .to_string(),
                                model_name: obj
                                    .get("model")
                                    .or_else(|| obj.get("model_name"))
                                    .and_then(Value::as_str)
                                    .map(str::to_string),
                                seed: obj.get("seed").and_then(|v| {
                                    v.as_str()
                                        .map(str::to_string)
                                        .or_else(|| v.as_i64().map(|n| n.to_string()))
                                }),
                                workflow_json: wf_str,
                                raw_params_text: Some(trimmed.to_string()),
                                ..Default::default()
                            });
                        }
                    }
                } else if p_val.is_object() {
                    let p_json = p_val.to_string();
                    if let Some(meta) = parse_comfyui_prompt_json(&p_json, wf_str.as_deref()) {
                        return Some(meta);
                    }
                }
            }
            if let Some(wf) = wf_str {
                return Some(AiMeta {
                    generator: Some("comfyui".to_string()),
                    workflow_json: Some(wf),
                    raw_params_text: Some(trimmed.to_string()),
                    ..Default::default()
                });
            }
        }
    }
    // 3. Explicit AI video generator markers in comment/tool/C2PA payload
    if let Some(gen) = detect_video_ai_generator(trimmed, tool_hint) {
        let prompt = if tool_hint == Some("c2pa") || trimmed.contains("trainedAlgorithmicMedia") {
            String::new()
        } else if let Some(rest) = trimmed
            .strip_prefix("Prompt:")
            .or_else(|| trimmed.strip_prefix("prompt:"))
        {
            rest.trim().to_string()
        } else if trimmed.len() <= 2048 && !trimmed.eq_ignore_ascii_case(&gen) {
            trimmed.to_string()
        } else {
            String::new()
        };
        return Some(AiMeta {
            generator: Some(gen),
            prompt,
            raw_params_text: if tool_hint == Some("c2pa") {
                None
            } else {
                Some(trimmed.to_string())
            },
            ..Default::default()
        });
    }
    None
}

fn detect_video_ai_generator(text: &str, tool_hint: Option<&str>) -> Option<String> {
    let combined = match tool_hint {
        Some(h) if !h.is_empty() => format!("{h} {text}"),
        _ => text.to_string(),
    };
    let low = combined.to_ascii_lowercase();
    if low.contains("sora") || (low.contains("openai") && low.contains("trainedalgorithmicmedia")) {
        Some("sora".to_string())
    } else if low.contains("kling") || low.contains("klingai") {
        Some("kling".to_string())
    } else if low.contains("runway") || low.contains("gen-3") || low.contains("gen-4") {
        Some("runway".to_string())
    } else if low.contains("veo") && (low.contains("google") || low.contains("deepmind") || low.contains("veo 2") || low.contains("veo 3")) {
        Some("veo".to_string())
    } else if low.contains("luma") && (low.contains("dream machine") || low.contains("ray")) {
        Some("luma".to_string())
    } else if low.contains("pika") && (low.contains("pika.art") || low.contains("pikalabs")) {
        Some("pika".to_string())
    } else if low.contains("wan2") || low.contains("wan 2") || low.contains("wanx") {
        Some("wan".to_string())
    } else if low.contains("hailuo") || low.contains("minimax") {
        Some("hailuo".to_string())
    } else if low.contains("trainedalgorithmicmedia") {
        Some("c2pa_ai".to_string())
    } else {
        None
    }
}

/// Universal AI metadata parser across ComfyUI JSON, Draw Things JSON, InvokeAI JSON,
/// SwarmUI JSON, NovelAI JSON, A1111/Forge/Flux text, and Midjourney CLI flag text.
pub fn parse_ai_from_any_text(raw: &str) -> Option<AiMeta> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    if trimmed.starts_with('{') {
        if let Ok(val) = serde_json::from_str::<Value>(trimmed) {
            if let Some(obj) = val.as_object() {
                // SwarmUI (`sui_image_params`)
                if let Some(sui) = obj.get("sui_image_params") {
                    if let Some(m) = parse_swarmui_json(sui, trimmed) {
                        return Some(m);
                    }
                }
                // InvokeAI (`positive_prompt` / `app_version` / `model` object)
                if obj.contains_key("positive_prompt")
                    || (obj.contains_key("generation_mode") && obj.contains_key("prompt"))
                {
                    if let Some(m) = parse_invokeai_json(obj, trimmed) {
                        return Some(m);
                    }
                }
                // Draw Things (`c` + `uc` + `steps`/`sampler`/`seed`/`model`)
                if (obj.contains_key("c") || obj.contains_key("prompt"))
                    && (obj.contains_key("model") || obj.contains_key("sampler"))
                    && (obj.contains_key("scale") || obj.contains_key("steps") || obj.contains_key("v2"))
                {
                    if obj.contains_key("c") {
                        if let Some(m) = parse_draw_things_json(obj, trimmed) {
                            return Some(m);
                        }
                    } else if obj.contains_key("uc") {
                        if let Some(m) = parse_novelai_comment(trimmed, None, None) {
                            return Some(m);
                        }
                    }
                }
                // ComfyUI API graph (`{"3": {"class_type": ...}}`)
                let looks_comfy = obj
                    .values()
                    .take(8)
                    .any(|v| v.as_object().is_some_and(|n| n.contains_key("class_type")));
                if looks_comfy {
                    if let Some(m) = parse_comfyui_prompt_json(trimmed, None) {
                        return Some(m);
                    }
                }
            }
        }
    }
    if let Some(m) = parse_a1111_parameters(trimmed) {
        return Some(m);
    }
    if looks_like_midjourney_prompt(trimmed) {
        return parse_midjourney_prompt(trimmed);
    }
    None
}

fn unescape_xml_basic(s: &str) -> String {
    s.replace("&quot;", "\"")
        .replace("&apos;", "'")
        .replace("&lt;", "<")
        .replace("&gt;", ">")
        .replace("&amp;", "&")
        .replace("&#10;", "\n")
        .replace("&#xA;", "\n")
}

/// Extract embedded AI metadata from XMP XML packets (`drawthings:v2`, `exif:UserComment`, `dc:description`).
pub(crate) fn extract_ai_from_xmp_text(xmp: &str) -> Option<AiMeta> {
    // 1. Check Draw Things `v2` JSON or `exif:UserComment`
    for tag in ["exif:UserComment", "dc:description", "xmp:Description"] {
        let open = format!("<{tag}");
        if let Some(start) = xmp.find(&open) {
            let sub = &xmp[start..];
            let close = format!("</{tag}>");
            if let Some(end) = sub.find(&close) {
                let block = &sub[..end];
                // Extract `<rdf:li ...>TEXT</rdf:li>` if present, else inner text
                let inner = if let Some(li_start) = block.find("<rdf:li") {
                    let after_li = &block[li_start..];
                    after_li
                        .find('>')
                        .and_then(|gt| {
                            let body = &after_li[gt + 1..];
                            body.find("</rdf:li>").map(|le| &body[..le])
                        })
                        .unwrap_or("")
                } else {
                    block.find('>').map(|gt| &block[gt + 1..]).unwrap_or("")
                };
                let decoded = unescape_xml_basic(inner);
                if let Some(meta) = parse_ai_from_any_text(&decoded) {
                    return Some(meta);
                }
            }
        }
    }
    // 2. Check attribute form `exif:UserComment="..."` or `dc:description="..."`
    for attr in ["exif:UserComment=\"", "dc:description=\""] {
        if let Some(s) = xmp.find(attr) {
            let rest = &xmp[s + attr.len()..];
            if let Some(e) = rest.find('"') {
                let decoded = unescape_xml_basic(&rest[..e]);
                if let Some(meta) = parse_ai_from_any_text(&decoded) {
                    return Some(meta);
                }
            }
        }
    }
    None
}

fn parse_draw_things_json(obj: &serde_json::Map<String, Value>, raw: &str) -> Option<AiMeta> {
    let prompt = obj.get("c").and_then(Value::as_str).unwrap_or("").trim().to_string();
    let negative_prompt = obj.get("uc").and_then(Value::as_str).unwrap_or("").trim().to_string();
    let model_name = obj.get("model").and_then(Value::as_str).map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
    let sampler = obj.get("sampler").and_then(Value::as_str).map(str::to_string);
    let seed = value_as_id_str(obj.get("seed"));
    let steps = value_as_i64(obj.get("steps"));
    let cfg_scale = value_as_f64(obj.get("scale").or_else(|| obj.get("cfgScale")));
    let mut loras = Vec::new();
    if let Some(arr) = obj.get("v2").and_then(|v| v.get("loras")).or_else(|| obj.get("loras")).and_then(Value::as_array) {
        for item in arr {
            if let Some(lo) = item.as_object() {
                if let Some(name) = lo.get("file").or_else(|| lo.get("model")).and_then(Value::as_str) {
                    let clean = name.trim();
                    if !clean.is_empty() {
                        if let Some(w) = value_as_f64(lo.get("weight")) {
                            loras.push(format!("{clean}:{w:.2}").trim_end_matches('0').trim_end_matches('.').to_string());
                        } else {
                            loras.push(clean.to_string());
                        }
                    }
                }
            }
        }
    }
    let meta = AiMeta {
        generator: Some("draw_things".to_string()),
        prompt,
        negative_prompt,
        model_name,
        model_hash: None,
        sampler,
        scheduler: None,
        seed,
        steps,
        cfg_scale,
        loras,
        workflow_json: None,
        raw_params_text: Some(raw.to_string()),
    };
    if meta.is_empty() { None } else { Some(meta) }
}

fn parse_invokeai_json(obj: &serde_json::Map<String, Value>, raw: &str) -> Option<AiMeta> {
    let prompt = obj
        .get("positive_prompt")
        .or_else(|| obj.get("prompt"))
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let negative_prompt = obj
        .get("negative_prompt")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let model_name = obj
        .get("model")
        .and_then(|m| m.as_str().or_else(|| m.get("name").and_then(Value::as_str)))
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty());
    let sampler = obj
        .get("scheduler")
        .or_else(|| obj.get("sampler"))
        .and_then(Value::as_str)
        .map(str::to_string);
    let seed = value_as_id_str(obj.get("seed"));
    let steps = value_as_i64(obj.get("steps"));
    let cfg_scale = value_as_f64(obj.get("cfg_scale").or_else(|| obj.get("guidance")));
    let mut loras = Vec::new();
    if let Some(arr) = obj.get("loras").and_then(Value::as_array) {
        for item in arr {
            if let Some(lo) = item.as_object() {
                let name = lo
                    .get("model")
                    .and_then(|m| m.as_str().or_else(|| m.get("name").and_then(Value::as_str)))
                    .or_else(|| lo.get("name").and_then(Value::as_str));
                if let Some(n) = name.map(str::trim).filter(|s| !s.is_empty()) {
                    if let Some(w) = value_as_f64(lo.get("weight")) {
                        loras.push(format!("{n}:{w}"));
                    } else {
                        loras.push(n.to_string());
                    }
                }
            }
        }
    }
    let meta = AiMeta {
        generator: Some("invokeai".to_string()),
        prompt,
        negative_prompt,
        model_name,
        model_hash: None,
        sampler,
        scheduler: None,
        seed,
        steps,
        cfg_scale,
        loras,
        workflow_json: None,
        raw_params_text: Some(raw.to_string()),
    };
    if meta.is_empty() { None } else { Some(meta) }
}

fn parse_swarmui_json(val: &Value, raw: &str) -> Option<AiMeta> {
    let obj = val.as_object()?;
    let prompt = obj.get("prompt").and_then(Value::as_str).unwrap_or("").trim().to_string();
    let negative_prompt = obj.get("negativeprompt").and_then(Value::as_str).unwrap_or("").trim().to_string();
    let model_name = obj.get("model").and_then(Value::as_str).map(|s| s.trim().to_string()).filter(|s| !s.is_empty());
    let sampler = obj.get("sampler").and_then(Value::as_str).map(str::to_string);
    let scheduler = obj.get("scheduler").and_then(Value::as_str).map(str::to_string);
    let seed = value_as_id_str(obj.get("seed"));
    let steps = value_as_i64(obj.get("steps"));
    let cfg_scale = value_as_f64(obj.get("cfgscale"));
    let mut loras = Vec::new();
    let mut seen = HashSet::new();
    if let Some(arr) = obj.get("loras").and_then(Value::as_array) {
        let weights = obj.get("loraweights").and_then(Value::as_array);
        for (i, item) in arr.iter().enumerate() {
            if let Some(n) = item.as_str().map(str::trim).filter(|s| !s.is_empty()) {
                if seen.insert(n.to_ascii_lowercase()) {
                    if let Some(w) = weights.and_then(|ws| ws.get(i)).and_then(|v| value_as_f64(Some(v))) {
                        loras.push(format!("{n}:{w}"));
                    } else {
                        loras.push(n.to_string());
                    }
                }
            }
        }
    }
    extract_inline_loras(&prompt, &mut loras, &mut seen);
    let meta = AiMeta {
        generator: Some("swarmui".to_string()),
        prompt,
        negative_prompt,
        model_name,
        model_hash: None,
        sampler,
        scheduler,
        seed,
        steps,
        cfg_scale,
        loras,
        workflow_json: None,
        raw_params_text: Some(raw.to_string()),
    };
    if meta.is_empty() { None } else { Some(meta) }
}

fn looks_like_midjourney_prompt(s: &str) -> bool {
    (s.contains("Job ID:") && s.contains("--"))
        || (s.contains("--v ") || s.contains("--version ") || s.contains("--ar ") || s.contains("--sref ") || s.contains("--cref ") || s.contains("--niji "))
}

/// Full Midjourney prompt parser supporting `--v`/`--version`/`--niji`, `--ar`, `--sref`, `--cref`,
/// `--no`, `--seed`, `--stylize`/`--s`, `--chaos`/`--c`.
pub fn parse_midjourney_prompt(raw: &str) -> Option<AiMeta> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let body = trimmed.split("Job ID:").next().unwrap_or(trimmed).trim();
    let mut prompt_parts: Vec<&str> = Vec::new();
    let mut neg_parts: Vec<String> = Vec::new();
    let mut model_name: Option<String> = None;
    let mut seed: Option<String> = None;
    let mut extra_tags: Vec<String> = Vec::new();

    // Split on `--` flags while keeping main prompt before first `--`
    let mut segments = body.split(" --");
    if let Some(first) = segments.next() {
        if let Some(stripped) = first.strip_prefix("--") {
            // Rare case: starts directly with a flag
            let mut tmp = vec![stripped];
            tmp.extend(segments);
            for seg in tmp {
                parse_mj_flag(seg, &mut model_name, &mut seed, &mut neg_parts, &mut extra_tags);
            }
        } else {
            let p = first.trim();
            if !p.is_empty() {
                prompt_parts.push(p);
            }
            for seg in segments {
                parse_mj_flag(seg, &mut model_name, &mut seed, &mut neg_parts, &mut extra_tags);
            }
        }
    }

    let prompt = prompt_parts.join(" ").trim().to_string();
    let negative_prompt = neg_parts.join(", ");
    Some(AiMeta {
        generator: Some("midjourney".to_string()),
        prompt,
        negative_prompt,
        model_name: model_name.or_else(|| Some("Midjourney".to_string())),
        model_hash: None,
        sampler: None,
        scheduler: None,
        seed,
        steps: None,
        cfg_scale: None,
        loras: extra_tags,
        workflow_json: None,
        raw_params_text: Some(trimmed.to_string()),
    })
}

fn parse_mj_flag(
    seg: &str,
    model_name: &mut Option<String>,
    seed: &mut Option<String>,
    neg_parts: &mut Vec<String>,
    extra_tags: &mut Vec<String>,
) {
    let seg = seg.trim();
    if seg.is_empty() {
        return;
    }
    let (flag, val) = match seg.split_once(char::is_whitespace) {
        Some((f, v)) => (f.to_ascii_lowercase(), v.trim()),
        None => (seg.to_ascii_lowercase(), ""),
    };
    match flag.as_str() {
        "v" | "version" if !val.is_empty() => {
            *model_name = Some(format!("Midjourney v{val}"));
        }
        "niji" => {
            *model_name = Some(if val.is_empty() {
                "Midjourney Niji".to_string()
            } else {
                format!("Midjourney Niji {val}")
            });
        }
        "seed" if !val.is_empty() => {
            *seed = Some(val.split_whitespace().next().unwrap_or(val).to_string());
        }
        "no" if !val.is_empty() => {
            neg_parts.push(val.to_string());
        }
        "sref" if !val.is_empty() => {
            extra_tags.push(format!("sref:{val}"));
        }
        "cref" if !val.is_empty() => {
            extra_tags.push(format!("cref:{val}"));
        }
        _ => {}
    }
}

pub(crate) fn extract_ai_from_text_chunks(chunks: &[(String, String)]) -> Option<AiMeta> {
    if chunks.is_empty() {
        return None;
    }
    let mut map: HashMap<String, String> = HashMap::new();
    for (k, v) in chunks {
        map.entry(k.trim().to_ascii_lowercase())
            .or_insert_with(|| v.clone());
    }

    // 1. ComfyUI (`prompt` and/or `workflow`)
    if map.contains_key("prompt") || map.contains_key("workflow") {
        let prompt_str = map.get("prompt").map(String::as_str);
        let workflow_str = map.get("workflow").map(String::as_str);
        if let Some(p) = prompt_str {
            if let Some(meta) = parse_comfyui_prompt_json(p, workflow_str) {
                return Some(meta);
            }
        }
        if let Some(wf) = workflow_str {
            if wf.trim_start().starts_with('{') {
                return Some(AiMeta {
                    generator: Some("comfyui".to_string()),
                    workflow_json: Some(wf.to_string()),
                    ..Default::default()
                });
            }
        }
    }

    // 2. InvokeAI (`invokeai_metadata` / `sd-metadata`)
    for key in ["invokeai_metadata", "sd-metadata"] {
        if let Some(raw) = map.get(key) {
            if let Ok(Value::Object(obj)) = serde_json::from_str::<Value>(raw) {
                if let Some(meta) = parse_invokeai_json(&obj, raw) {
                    return Some(meta);
                }
            }
        }
    }

    // 3. A1111 / Forge / SwarmUI / Flux (`parameters`)
    if let Some(params) = map.get("parameters") {
        if params.trim_start().starts_with('{') {
            if let Some(meta) = parse_ai_from_any_text(params) {
                return Some(meta);
            }
        }
        if let Some(mut meta) = parse_a1111_parameters(params) {
            if let Some(sw) = map.get("software") {
                if sw.to_ascii_lowercase().contains("flux") {
                    meta.generator = Some("flux".to_string());
                }
            }
            return Some(meta);
        }
    }

    // 4. Draw Things / XMP embedded in PNG `XML:com.adobe.xmp`
    if let Some(xmp) = map.get("xml:com.adobe.xmp") {
        if let Some(meta) = extract_ai_from_xmp_text(xmp) {
            return Some(meta);
        }
    }

    // 5. NovelAI (`Software: NovelAI` or `Comment` JSON with `uc`/`steps`/`sampler`)
    let is_novelai = map
        .get("software")
        .is_some_and(|s| s.to_ascii_lowercase().contains("novelai"));
    if let Some(comment) = map.get("comment") {
        if is_novelai || (comment.trim_start().starts_with('{') && comment.contains("\"uc\"")) {
            if let Some(meta) = parse_novelai_comment(
                comment,
                map.get("description").map(String::as_str),
                map.get("source").map(String::as_str),
            ) {
                return Some(meta);
            }
        }
        if let Some(meta) = parse_ai_from_any_text(comment) {
            return Some(meta);
        }
    }

    // 6. Midjourney (`Description` containing `--v`/`--ar`/`--sref`/`--cref`/`Job ID:` or `Author`/`Software`)
    if let Some(desc) = map.get("description") {
        let is_mj = map
            .get("software")
            .or_else(|| map.get("author"))
            .is_some_and(|s| s.to_ascii_lowercase().contains("midjourney"))
            || looks_like_midjourney_prompt(desc);
        if is_mj {
            if let Some(meta) = parse_midjourney_prompt(desc) {
                return Some(meta);
            }
        }
    }

    None
}

/// Parse Automatic1111 / Forge / Flux `parameters` text block.
pub fn parse_a1111_parameters(raw: &str) -> Option<AiMeta> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return None;
    }
    let lines: Vec<&str> = trimmed.lines().collect();
    // Locate the key-value parameter line (usually the last line starting with `Steps:` or containing `Sampler:`/`Seed:`).
    let params_line_idx = lines.iter().rposition(|line| {
        let l = line.trim_start();
        l.starts_with("Steps:")
            || (l.contains("Sampler:") && l.contains("Seed:"))
            || (l.contains("Steps:") && l.contains("CFG scale:"))
            || (l.contains("Steps:") && l.contains("Distilled CFG Scale:"))
    })?;

    let params_line = lines[params_line_idx].trim();
    let header_lines = &lines[..params_line_idx];
    let mut pos_lines: Vec<&str> = Vec::new();
    let mut neg_lines: Vec<&str> = Vec::new();
    let mut in_neg = false;
    for &line in header_lines {
        if !in_neg {
            if let Some(rest) = line.strip_prefix("Negative prompt:") {
                in_neg = true;
                neg_lines.push(rest.trim_start());
            } else {
                pos_lines.push(line);
            }
        } else {
            neg_lines.push(line);
        }
    }

    let prompt = pos_lines.join("\n").trim().to_string();
    let negative_prompt = neg_lines.join("\n").trim().to_string();

    let kv = split_a1111_kv(params_line);
    let mut steps: Option<i64> = None;
    let mut sampler: Option<String> = None;
    let mut scheduler: Option<String> = None;
    let mut cfg_scale: Option<f64> = None;
    let mut distilled_cfg: Option<f64> = None;
    let mut seed: Option<String> = None;
    let mut model_name: Option<String> = None;
    let mut model_hash: Option<String> = None;
    let mut loras: Vec<String> = Vec::new();
    let mut seen_lora: HashSet<String> = HashSet::new();

    for (k, v) in &kv {
        let kl = k.to_ascii_lowercase();
        match kl.as_str() {
            "steps" => steps = v.parse::<i64>().ok(),
            "sampler" => sampler = Some(v.clone()),
            "schedule type" | "scheduler" => scheduler = Some(v.clone()),
            "cfg scale" => cfg_scale = v.parse::<f64>().ok().filter(|x| x.is_finite()),
            "distilled cfg scale" | "guidance" => {
                distilled_cfg = v.parse::<f64>().ok().filter(|x| x.is_finite());
            }
            "seed" => seed = Some(v.clone()),
            "model" => model_name = Some(v.clone()),
            "model hash" => model_hash = Some(v.clone()),
            "lora hashes" => {
                let inner = v.trim_matches('"');
                for pair in inner.split(',') {
                    if let Some((name, _)) = pair.split_once(':') {
                        let clean = name.trim();
                        if !clean.is_empty() && seen_lora.insert(clean.to_ascii_lowercase()) {
                            loras.push(clean.to_string());
                        }
                    }
                }
            }
            _ => {}
        }
    }

    // Also extract inline `<lora:name:weight>` mentions from prompt
    extract_inline_loras(&prompt, &mut loras, &mut seen_lora);

    let is_flux = distilled_cfg.is_some()
        && model_name
            .as_deref()
            .is_some_and(|m| m.to_ascii_lowercase().contains("flux"));
    let generator = if is_flux {
        Some("flux".to_string())
    } else {
        Some("a1111".to_string())
    };

    let meta = AiMeta {
        generator,
        prompt,
        negative_prompt,
        model_name,
        model_hash,
        sampler,
        scheduler,
        seed,
        steps,
        cfg_scale: cfg_scale.or(distilled_cfg),
        loras,
        workflow_json: None,
        raw_params_text: Some(trimmed.to_string()),
    };
    if meta.is_empty() { None } else { Some(meta) }
}

fn split_a1111_kv(line: &str) -> Vec<(String, String)> {
    let mut parts: Vec<String> = Vec::new();
    let mut cur = String::new();
    let mut in_quotes = false;
    let mut brace_depth = 0usize;
    let mut bracket_depth = 0usize;
    let mut prev_escape = false;

    for ch in line.chars() {
        if prev_escape {
            cur.push(ch);
            prev_escape = false;
            continue;
        }
        if ch == '\\' && in_quotes {
            cur.push(ch);
            prev_escape = true;
            continue;
        }
        match ch {
            '"' => {
                in_quotes = !in_quotes;
                cur.push(ch);
            }
            '{' if !in_quotes => {
                brace_depth += 1;
                cur.push(ch);
            }
            '}' if !in_quotes => {
                brace_depth = brace_depth.saturating_sub(1);
                cur.push(ch);
            }
            '[' if !in_quotes => {
                bracket_depth += 1;
                cur.push(ch);
            }
            ']' if !in_quotes => {
                bracket_depth = bracket_depth.saturating_sub(1);
                cur.push(ch);
            }
            ',' if !in_quotes && brace_depth == 0 && bracket_depth == 0 => {
                parts.push(std::mem::take(&mut cur));
            }
            _ => cur.push(ch),
        }
    }
    if !cur.trim().is_empty() {
        parts.push(cur);
    }

    let mut out = Vec::new();
    for p in parts {
        if let Some((k, v)) = p.split_once(':') {
            let kt = k.trim();
            let vt = v.trim();
            if !kt.is_empty() && !vt.is_empty() {
                out.push((kt.to_string(), vt.to_string()));
            }
        }
    }
    out
}

fn extract_inline_loras(prompt: &str, loras: &mut Vec<String>, seen: &mut HashSet<String>) {
    let mut rest = prompt;
    while let Some(idx) = rest.find("<lora:") {
        let after = &rest[idx + 6..];
        if let Some(end) = after.find('>') {
            let inside = &after[..end];
            let name = inside.split(':').next().unwrap_or("").trim();
            if !name.is_empty() && seen.insert(name.to_ascii_lowercase()) {
                loras.push(name.to_string());
            }
            rest = &after[end + 1..];
        } else {
            break;
        }
    }
}

/// Parse ComfyUI `prompt` API graph JSON (and optional `workflow` UI graph JSON).
pub fn parse_comfyui_prompt_json(prompt_json: &str, workflow_json: Option<&str>) -> Option<AiMeta> {
    let root: Value = serde_json::from_str(prompt_json).ok()?;
    let nodes = root.as_object()?;
    if nodes.is_empty() {
        return None;
    }

    let mut prompt_text = String::new();
    let mut negative_text = String::new();
    let mut model_name: Option<String> = None;
    let mut sampler: Option<String> = None;
    let mut scheduler: Option<String> = None;
    let mut seed: Option<String> = None;
    let mut steps: Option<i64> = None;
    let mut cfg_scale: Option<f64> = None;
    let mut loras: Vec<String> = Vec::new();
    let mut seen_lora: HashSet<String> = HashSet::new();
    let mut has_flux_node = false;

    // Sort node IDs deterministically (numeric first, then lexicographic)
    let mut ids: Vec<&String> = nodes.keys().collect();
    ids.sort_by(|a, b| {
        match (a.parse::<u64>(), b.parse::<u64>()) {
            (Ok(na), Ok(nb)) => na.cmp(&nb),
            _ => a.cmp(b),
        }
    });

    for id in &ids {
        let Some(node) = nodes.get(*id).and_then(Value::as_object) else {
            continue;
        };
        let class_type = node.get("class_type").and_then(Value::as_str).unwrap_or("");
        let Some(inputs) = node.get("inputs").and_then(Value::as_object) else {
            continue;
        };

        if class_type.contains("Flux") {
            has_flux_node = true;
        }

        // Model loaders
        if model_name.is_none() {
            if matches!(
                class_type,
                "CheckpointLoaderSimple"
                    | "CheckpointLoader"
                    | "CheckpointLoaderNF4"
                    | "UNETLoader"
                    | "DiffusionModelLoader"
                    | "UnetLoaderGGUF"
            ) {
                model_name = inputs
                    .get("ckpt_name")
                    .or_else(|| inputs.get("unet_name"))
                    .or_else(|| inputs.get("model_name"))
                    .and_then(Value::as_str)
                    .map(|s| s.trim().to_string())
                    .filter(|s| !s.is_empty());
            }
        }

        // LoRA loaders (standard LoraLoader, LoraLoaderModelOnly, and rgthree Power Lora Loader!)
        if matches!(
            class_type,
            "LoraLoader"
                | "LoraLoaderModelOnly"
                | "Power Lora Loader (rgthree)"
                | "LoraLoaderStack"
                | "CR LoRA Stack"
        ) || class_type.contains("LoraLoader")
        {
            if let Some(lname) = inputs.get("lora_name").and_then(Value::as_str) {
                let clean = lname.trim();
                if !clean.is_empty() && clean != "None" && seen_lora.insert(clean.to_ascii_lowercase()) {
                    if let Some(st) = value_as_f64(inputs.get("strength_model").or_else(|| inputs.get("strength"))) {
                        let w_str = format!("{st:.3}").trim_end_matches('0').trim_end_matches('.').to_string();
                        loras.push(format!("{clean}:{w_str}"));
                    } else {
                        loras.push(clean.to_string());
                    }
                }
            }
            // Power Lora Loader (rgthree): dynamic keys `lora_1`, `lora_2`, ... = {"on": true, "lora": "...", "strength": 0.8}
            let mut dyn_keys: Vec<&String> = inputs
                .keys()
                .filter(|k| k.starts_with("lora_"))
                .collect();
            dyn_keys.sort();
            for dk in dyn_keys {
                if let Some(lobj) = inputs.get(dk).and_then(Value::as_object) {
                    let enabled = lobj.get("on").and_then(Value::as_bool).unwrap_or(true);
                    if !enabled {
                        continue;
                    }
                    if let Some(lname) = lobj.get("lora").or_else(|| lobj.get("name")).and_then(Value::as_str) {
                        let clean = lname.trim();
                        if !clean.is_empty() && clean != "None" && seen_lora.insert(clean.to_ascii_lowercase()) {
                            if let Some(st) = value_as_f64(lobj.get("strength").or_else(|| lobj.get("strength_model"))) {
                                let w_str = format!("{st:.3}").trim_end_matches('0').trim_end_matches('.').to_string();
                                loras.push(format!("{clean}:{w_str}"));
                            } else {
                                loras.push(clean.to_string());
                            }
                        }
                    }
                }
            }
        }

        // FluxGuidance
        if class_type == "FluxGuidance" && cfg_scale.is_none() {
            if let Some(g) = value_as_f64(inputs.get("guidance")) {
                cfg_scale = Some(g);
            }
        }

        // Samplers / Schedulers / Noise
        if matches!(
            class_type,
            "KSampler" | "KSamplerAdvanced" | "SamplerCustom" | "SamplerCustomAdvanced"
        ) {
            if seed.is_none() {
                seed = value_as_id_str(inputs.get("seed").or_else(|| inputs.get("noise_seed")));
            }
            if steps.is_none() {
                steps = value_as_i64(inputs.get("steps"));
            }
            if cfg_scale.is_none() {
                cfg_scale = value_as_f64(inputs.get("cfg"));
            }
            if sampler.is_none() {
                sampler = inputs
                    .get("sampler_name")
                    .and_then(Value::as_str)
                    .map(str::to_string)
                    .or_else(|| resolve_comfy_sampler_name(nodes, inputs.get("sampler"), 0));
            }
            if scheduler.is_none() {
                scheduler = inputs
                    .get("scheduler")
                    .and_then(Value::as_str)
                    .map(str::to_string);
            }
            if prompt_text.is_empty() {
                if let Some(t) = resolve_comfy_text(nodes, inputs.get("positive").or_else(|| inputs.get("guider")), 0) {
                    prompt_text = t;
                }
            }
            if negative_text.is_empty() {
                if let Some(t) = resolve_comfy_text(nodes, inputs.get("negative"), 0) {
                    negative_text = t;
                }
            }
            // Also pull guidance/steps/scheduler/seed from SamplerCustomAdvanced linked nodes
            if let Some(sigmas) = inputs.get("sigmas") {
                if let Some(sn) = follow_comfy_node(nodes, sigmas) {
                    if let Some(si) = sn.get("inputs").and_then(Value::as_object) {
                        if steps.is_none() {
                            steps = value_as_i64(si.get("steps"));
                        }
                        if scheduler.is_none() {
                            scheduler = si.get("scheduler").and_then(Value::as_str).map(str::to_string);
                        }
                    }
                }
            }
            if let Some(noise) = inputs.get("noise") {
                if let Some(nn) = follow_comfy_node(nodes, noise) {
                    if let Some(ni) = nn.get("inputs").and_then(Value::as_object) {
                        if seed.is_none() {
                            seed = value_as_id_str(ni.get("noise_seed").or_else(|| ni.get("seed")));
                        }
                    }
                }
            }
        } else if class_type == "BasicScheduler" {
            if steps.is_none() {
                steps = value_as_i64(inputs.get("steps"));
            }
            if scheduler.is_none() {
                scheduler = inputs.get("scheduler").and_then(Value::as_str).map(str::to_string);
            }
        } else if class_type == "RandomNoise" && seed.is_none() {
            seed = value_as_id_str(inputs.get("noise_seed").or_else(|| inputs.get("seed")));
        } else if class_type == "KSamplerSelect" && sampler.is_none() {
            sampler = inputs.get("sampler_name").and_then(Value::as_str).map(str::to_string);
        }
    }

    // Fallback: if no sampler linked prompt, collect first CLIPTextEncode text
    if prompt_text.is_empty() {
        for id in &ids {
            let Some(node) = nodes.get(*id).and_then(Value::as_object) else {
                continue;
            };
            let ct = node.get("class_type").and_then(Value::as_str).unwrap_or("");
            if ct.starts_with("CLIPTextEncode") {
                if let Some(t) = extract_text_from_comfy_node(nodes, node, 0) {
                    if !t.is_empty() {
                        prompt_text = t;
                        break;
                    }
                }
            }
        }
    }

    let generator = if has_flux_node && workflow_json.is_none() && sampler.is_none() {
        Some("flux".to_string())
    } else {
        Some("comfyui".to_string())
    };
    let stored_wf = workflow_json
        .map(str::to_string)
        .or_else(|| Some(prompt_json.to_string()));

    let meta = AiMeta {
        generator,
        prompt: prompt_text,
        negative_prompt: negative_text,
        model_name,
        model_hash: None,
        sampler,
        scheduler,
        seed,
        steps,
        cfg_scale,
        loras,
        workflow_json: stored_wf,
        raw_params_text: None,
    };
    if meta.is_empty() { None } else { Some(meta) }
}

fn follow_comfy_node<'a>(
    nodes: &'a serde_json::Map<String, Value>,
    val: &Value,
) -> Option<&'a serde_json::Map<String, Value>> {
    let arr = val.as_array()?;
    let target_id = match arr.first()? {
        Value::String(s) => s.clone(),
        Value::Number(n) => n.to_string(),
        _ => return None,
    };
    nodes.get(&target_id)?.as_object()
}

fn resolve_comfy_sampler_name(
    nodes: &serde_json::Map<String, Value>,
    val: Option<&Value>,
    depth: usize,
) -> Option<String> {
    if depth > 6 {
        return None;
    }
    let v = val?;
    if let Some(s) = v.as_str() {
        return Some(s.to_string());
    }
    let node = follow_comfy_node(nodes, v)?;
    let inputs = node.get("inputs")?.as_object()?;
    inputs
        .get("sampler_name")
        .and_then(Value::as_str)
        .map(str::to_string)
}

fn resolve_comfy_text(
    nodes: &serde_json::Map<String, Value>,
    val: Option<&Value>,
    depth: usize,
) -> Option<String> {
    if depth > 8 {
        return None;
    }
    let v = val?;
    if let Some(s) = v.as_str() {
        let t = s.trim();
        return if t.is_empty() { None } else { Some(t.to_string()) };
    }
    let node = follow_comfy_node(nodes, v)?;
    extract_text_from_comfy_node(nodes, node, depth + 1)
}

fn extract_text_from_comfy_node(
    nodes: &serde_json::Map<String, Value>,
    node: &serde_json::Map<String, Value>,
    depth: usize,
) -> Option<String> {
    if depth > 8 {
        return None;
    }
    let inputs = node.get("inputs")?.as_object()?;
    for key in ["text", "t5xxl", "clip_l", "text_g", "text_l", "string", "prompt"] {
        if let Some(val) = inputs.get(key) {
            if let Some(t) = resolve_comfy_text(nodes, Some(val), depth + 1) {
                return Some(t);
            }
        }
    }
    for key in ["conditioning", "conditioning_1", "positive"] {
        if let Some(val) = inputs.get(key) {
            if let Some(t) = resolve_comfy_text(nodes, Some(val), depth + 1) {
                return Some(t);
            }
        }
    }
    None
}

/// Parse NovelAI PNG `Comment` JSON + optional `Description` and `Source` chunks.
pub fn parse_novelai_comment(
    comment_json: &str,
    description: Option<&str>,
    source: Option<&str>,
) -> Option<AiMeta> {
    let val: Value = serde_json::from_str(comment_json).ok()?;
    let obj = val.as_object()?;
    let prompt = obj
        .get("prompt")
        .and_then(Value::as_str)
        .or(description)
        .unwrap_or("")
        .trim()
        .to_string();
    let negative_prompt = obj
        .get("uc")
        .and_then(Value::as_str)
        .unwrap_or("")
        .trim()
        .to_string();
    let steps = value_as_i64(obj.get("steps"));
    let sampler = obj.get("sampler").and_then(Value::as_str).map(str::to_string);
    let scheduler = obj
        .get("noise_schedule")
        .and_then(Value::as_str)
        .map(str::to_string);
    let seed = value_as_id_str(obj.get("seed"));
    let cfg_scale = value_as_f64(obj.get("scale"));
    let model_name = source
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_string);

    let meta = AiMeta {
        generator: Some("novelai".to_string()),
        prompt,
        negative_prompt,
        model_name,
        model_hash: None,
        sampler,
        scheduler,
        seed,
        steps,
        cfg_scale,
        loras: Vec::new(),
        workflow_json: None,
        raw_params_text: Some(comment_json.to_string()),
    };
    if meta.is_empty() { None } else { Some(meta) }
}

fn value_as_f64(v: Option<&Value>) -> Option<f64> {
    match v? {
        Value::Number(n) => n.as_f64().filter(|x| x.is_finite()),
        Value::String(s) => s.trim().parse::<f64>().ok().filter(|x| x.is_finite()),
        _ => None,
    }
}

fn value_as_i64(v: Option<&Value>) -> Option<i64> {
    match v? {
        Value::Number(n) => n.as_i64().or_else(|| n.as_f64().map(|x| x as i64)),
        Value::String(s) => s.trim().parse::<i64>().ok(),
        _ => None,
    }
}

fn value_as_id_str(v: Option<&Value>) -> Option<String> {
    match v? {
        Value::String(s) if !s.trim().is_empty() => Some(s.trim().to_string()),
        Value::Number(n) => Some(n.to_string()),
        _ => None,
    }
}
