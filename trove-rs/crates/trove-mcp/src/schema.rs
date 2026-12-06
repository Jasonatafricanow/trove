//! Declarative MCP 2.0 tool schema builders and cached derived-action lookup.
//!
//! Compact property constructors minimize static `serde_json::json!` codegen in
//! `libtrove_ffi.a` (`opt-level = "z"`), and `OnceLock` eliminates rebuilding
//! 57 catalog `Value` descriptors on every derived write-tool call.

use serde_json::{json, Map, Value};
use std::collections::HashMap;
use std::sync::OnceLock;
use trove_core::phash::{
    DEFAULT_THRESHOLD as PHASH_DEFAULT_THRESHOLD, MAX_THRESHOLD as PHASH_MAX_THRESHOLD,
};
use trove_write::actions::list_actions;

use crate::privacy::is_mcp_restricted_action;
use crate::thumb::{DEFAULT_THUMB_MAX_PX, MAX_THUMB_PX};
use crate::{DEFAULT_COLOR_SIMILAR_DIST, DEFAULT_SEMANTIC_LIMIT, MAX_LIMIT, MAX_SEMANTIC_LIMIT};

fn p_obj(ty: Option<&str>, desc: &str) -> Map<String, Value> {
    let mut m = Map::new();
    if let Some(t) = ty {
        m.insert("type".into(), Value::String(t.into()));
    }
    if !desc.is_empty() {
        m.insert("description".into(), Value::String(desc.into()));
    }
    m
}

fn p_str(desc: &str) -> Value {
    Value::Object(p_obj(Some("string"), desc))
}

fn p_str_enum(vals: &[&str], def: Option<&str>, desc: &str) -> Value {
    let mut m = p_obj(Some("string"), desc);
    m.insert("enum".into(), json!(vals));
    if let Some(d) = def {
        m.insert("default".into(), Value::String(d.into()));
    }
    Value::Object(m)
}

fn p_int(desc: &str) -> Value {
    Value::Object(p_obj(Some("integer"), desc))
}

fn p_int_spec(min: Option<i64>, max: Option<i64>, def: Option<i64>, desc: &str) -> Value {
    let mut m = p_obj(Some("integer"), desc);
    if let Some(v) = min {
        m.insert("minimum".into(), json!(v));
    }
    if let Some(v) = max {
        m.insert("maximum".into(), json!(v));
    }
    if let Some(v) = def {
        m.insert("default".into(), json!(v));
    }
    Value::Object(m)
}

fn p_num(desc: &str) -> Value {
    Value::Object(p_obj(Some("number"), desc))
}

fn p_num_spec(min: Option<f64>, max: Option<f64>, def: Option<f64>, desc: &str) -> Value {
    let mut m = p_obj(Some("number"), desc);
    if let Some(v) = min {
        m.insert("minimum".into(), json!(v));
    }
    if let Some(v) = max {
        m.insert("maximum".into(), json!(v));
    }
    if let Some(v) = def {
        m.insert("default".into(), json!(v));
    }
    Value::Object(m)
}

fn p_bool(def: Option<bool>, desc: &str) -> Value {
    let mut m = p_obj(Some("boolean"), desc);
    if let Some(v) = def {
        m.insert("default".into(), Value::Bool(v));
    }
    Value::Object(m)
}

fn p_arr(item_ty: Option<&str>, desc: &str) -> Value {
    let mut m = p_obj(Some("array"), desc);
    if let Some(it) = item_ty {
        m.insert("items".into(), json!({"type": it}));
    }
    Value::Object(m)
}

fn p_map(desc: &str) -> Value {
    Value::Object(p_obj(Some("object"), desc))
}

fn p_str_or_null(desc: &str) -> Value {
    let mut m = p_obj(None, desc);
    m.insert("type".into(), json!(["string", "null"]));
    Value::Object(m)
}

fn p_any(desc: &str) -> Value {
    Value::Object(p_obj(None, desc))
}

fn schema_props(entries: &[(&str, Value)], required: &[&str]) -> Value {
    let mut props = Map::with_capacity(entries.len());
    for (k, v) in entries {
        props.insert((*k).to_string(), v.clone());
    }
    json!({
        "type": "object",
        "properties": Value::Object(props),
        "required": required,
        "additionalProperties": false,
    })
}

fn tool_annotations(
    read_only: bool,
    destructive: bool,
    idempotent: bool,
    open_world: bool,
) -> Value {
    json!({
        "readOnlyHint": read_only,
        "destructiveHint": destructive,
        "idempotentHint": idempotent,
        "openWorldHint": open_world,
    })
}

fn tool_def(name: &str, desc: &str, input_schema: Value, annotations: Value) -> Value {
    json!({
        "name": name,
        "description": desc,
        "inputSchema": input_schema,
        "annotations": annotations,
    })
}

fn annotations_for_action(action_name: &str, needs_write: bool) -> Value {
    if !needs_write {
        return tool_annotations(true, false, true, false);
    }
    let destructive = matches!(
        action_name,
        "folder.delete"
            | "tag.delete"
            | "smartfolder.delete"
            | "taggroup.delete"
            | "trash.move"
            | "trash.empty"
            | "dup.merge"
            | "snapshot.restore"
            | "conflict.resolve"
    );
    let idempotent = matches!(
        action_name,
        "folder.rename"
            | "folder.sort"
            | "folder.set_order_by"
            | "tag.set"
            | "taggroup.update"
            | "smartfolder.update"
            | "trash.restore"
            | "item.update"
            | "item.batch_update"
            | "missing.relink"
            | "xmp.sync"
    );
    tool_annotations(false, destructive, idempotent, false)
}

pub(crate) fn derived_name(action_name: &str) -> String {
    action_name.replace('.', "_")
}

/// Process-wide cached lookup table (`derived_mcp_name -> catalog ActionDef JSON`).
/// Avoids rebuilding all 57 action `Value` descriptors on every derived RW tool call.
pub(crate) fn cached_derived_action(mcp_tool_name: &str) -> Option<&'static Value> {
    static BY_MCP: OnceLock<HashMap<String, Value>> = OnceLock::new();
    let map = BY_MCP.get_or_init(|| {
        let mut m = HashMap::new();
        for a in list_actions() {
            if let Some(n) = a.get("name").and_then(|v| v.as_str()) {
                m.insert(derived_name(n), a);
            }
        }
        m
    });
    map.get(mcp_tool_name)
}

fn json_type(type_str: &str) -> Map<String, Value> {
    let t = type_str.replace("|None", "");
    match t.trim() {
        "str" | "path" => p_obj(Some("string"), ""),
        "int" => p_obj(Some("integer"), ""),
        "float" => p_obj(Some("number"), ""),
        "bool" => p_obj(Some("boolean"), ""),
        "dict" => p_obj(Some("object"), ""),
        "list" | "list[list]" => p_obj(Some("array"), ""),
        "list[str]" => {
            let mut m = p_obj(Some("array"), "");
            m.insert("items".into(), json!({"type": "string"}));
            m
        }
        _ => Map::new(),
    }
}

fn action_schema(a: &Value) -> Value {
    let mut props = Map::new();
    let mut required = Vec::new();
    if let Some(pobj) = a.get("params").and_then(|v| v.as_object()) {
        for (k, spec) in pobj {
            let mut p = json_type(spec.get("type").and_then(|v| v.as_str()).unwrap_or(""));
            let doc = spec.get("doc").and_then(|v| v.as_str()).unwrap_or("");
            let full_doc = if let Some(def) = spec.get("default").filter(|v| !v.is_null()) {
                format!("{doc}（默认 {def}）").trim().to_string()
            } else {
                doc.to_string()
            };
            if !full_doc.is_empty() {
                p.insert("description".into(), json!(full_doc));
            }
            props.insert(k.clone(), Value::Object(p));
            if spec.get("required").and_then(|v| v.as_bool()).unwrap_or(false) {
                required.push(k.clone());
            }
        }
    }
    let needs_write = a.get("needs_write").and_then(|v| v.as_bool()).unwrap_or(false);
    if needs_write {
        props.insert(
            "dry_run".into(),
            p_bool(
                None,
                "True（默认）= 只预览 would_change，不写库；要真正写必须显式传 false",
            ),
        );
    }
    let mut out = json!({
        "type": "object",
        "properties": props,
        "required": required,
        "additionalProperties": false,
    });
    if let Some(ret) = a.get("returns").filter(|v| !v.is_null()) {
        out.as_object_mut()
            .unwrap()
            .insert("x-returns".into(), ret.clone());
    }
    out
}

pub fn build_tools(allow_write: bool) -> Vec<Value> {
    let ro = tool_annotations(true, false, true, false);
    let empty_schema = schema_props(&[], &[]);
    let mut tools = vec![
        tool_def(
            "library_info",
            "Trove 资源库概况：名称、路径、存储模式、条目数/存活数、文件夹数、智能文件夹、标签分组、标签与扩展名分布、缺失文件数（遵守 NO_MCP 隔离）。",
            empty_schema.clone(),
            ro.clone(),
        ),
        tool_def(
            "stats",
            "资源库统计面板：条目/回收站/无缩略图/调色板异常/有原文件/标签数/损坏条目（遵守 NO_MCP 隔离）。",
            empty_schema.clone(),
            ro.clone(),
        ),
        tool_def(
            "library_health_check",
            "执行资源库只读健康体检：SQLite quick_check 完整性、外键检查、schema 版本、缺失资产、云同步冲突检测（零隐私文件名泄露）。",
            empty_schema.clone(),
            ro.clone(),
        ),
        tool_def(
            "search_items",
            "按查询语法、文件夹、标签、扩展名、人物或条件树搜索条目，返回 brief 行（含 id/name/尺寸/标签/审片状态/路径，严格过滤 mcp_visible=0）。",
            schema_props(
                &[
                    ("q", p_str("查询串（支持关键词、OCR、正文、AI Prompt、domain:/rep:/trait:/has:/compound:/font:/bpm:/tag:/ext:/person:/camera:/prompt:/star>= 等 DSL v3 语法）")),
                    ("domain", p_str("可选：按资产域筛选（visual_2d/motion_video/audio_sound/spatial_3d/creative_ai/typography/text_code/web_archive）")),
                    ("representation", p_str("可选：按存储形态筛选（atomic/compound/virtual/reference）")),
                    ("folder", p_str("文件夹 id 或可见显示名称")),
                    ("tag", p_str("")),
                    ("ext", p_str("")),
                    ("person", p_str("按人物姓名或 ID 筛选（隐私目录条目自动排除）")),
                    ("sort", p_str("")),
                    ("offset", p_int("")),
                    ("limit", p_int("")),
                    ("ids", p_arr(Some("string"), "")),
                    ("includeDeleted", p_bool(None, "")),
                    ("deletedOnly", p_bool(None, "")),
                    ("untagged", p_bool(None, "")),
                    ("unfiled", p_bool(None, "")),
                    ("missing", p_bool(None, "")),
                    ("conditions", p_arr(None, "")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "item_get",
            "单条目完整信息：brief 字段 + 调色板 + 原始 metadata + 完整 AIGC 元数据（含 workflowJson 与 loras）；可选 include_thumbnail=true 附带 <=512px 多模态图像块。",
            schema_props(
                &[
                    ("id", p_str("条目 ID")),
                    ("include_thumbnail", p_bool(None, "是否随响应附带 <=512px Base64 缩略图（type: image）供视觉 Agent 直接看图")),
                    ("thumbnail_max_px", p_int_spec(Some(32), Some(MAX_THUMB_PX as i64), Some(DEFAULT_THUMB_MAX_PX as i64), "缩略图最长边像素（32..=512，默认 512）")),
                ],
                &["id"],
            ),
            ro.clone(),
        ),
        tool_def(
            "item_thumbnail",
            "获取单条目的 <=512px 多模态 Base64 缩略图（type: image）供视觉 Agent 直接看图，严格遵守 NO_MCP 隔离。",
            schema_props(
                &[
                    ("id", p_str("条目 ID")),
                    ("max_px", p_int_spec(Some(32), Some(MAX_THUMB_PX as i64), Some(DEFAULT_THUMB_MAX_PX as i64), "缩略图最长边像素（32..=512，默认 512）")),
                ],
                &["id"],
            ),
            ro.clone(),
        ),
        tool_def(
            "ocr_search",
            "直接查询本地 OCR 索引（catalog.sqlite asset_ocr / 内存投影），支持多词元与文件夹/标签/扩展名过滤，无需 GUI 运行，严格遵守 MCP 隐私隔离。",
            schema_props(
                &[
                    ("q", p_str("OCR 关键词（空格分隔多词元，全部命中才返回）")),
                    ("folder", p_str("可选：限定文件夹 ID 或名称")),
                    ("tag", p_str("可选：限定标签名")),
                    ("ext", p_str("可选：限定扩展名")),
                    ("includeDeleted", p_bool(None, "是否包含回收站（默认 false）")),
                    ("offset", p_int("分页偏移（默认 0）")),
                    ("limit", p_int("最多返回条数（默认 50，上限 500）")),
                ],
                &["q"],
            ),
            ro.clone(),
        ),
        tool_def(
            "workflow_query",
            "按审片状态（triage: pick/reject/none/all）与叠放组（stacks）检索工作流数据，严格过滤 mcp_visible=0 资产与叠放组。",
            schema_props(
                &[
                    ("triage", p_str_enum(&["pick", "reject", "none", "all"], None, "可选：按审片状态筛选（pick=精选 / reject=淘汰 / none=未标记 / all=全部）")),
                    ("stacks", p_bool(Some(true), "是否返回叠放组列表（默认 true）")),
                    ("stackId", p_str("可选：按指定叠放组 ID 筛选")),
                    ("folder", p_str("可选：限定文件夹 ID 或名称")),
                    ("tag", p_str("可选：限定标签名")),
                    ("includeDeleted", p_bool(None, "是否包含回收站（默认 false）")),
                    ("offset", p_int("分页偏移（默认 0）")),
                    ("limit", p_int("最多返回条数（默认 120，上限 500）")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "semantic_search",
            "统一三层跨模态语义检索：支持直连只读本地 VecIndex/Swift 向量 + RRF（vector / similar_to_id）、实时 loopback 桥接运行中 TroveNative.app ANE SigLIP 2（query/q + negative_query）以及无 GUI 时的 FTS5/OCR/Prompt 词法回退；全程强制 NO_MCP 双重零泄漏隔离。",
            schema_props(
                &[
                    ("q", p_str("自然语言查询或词法混合查询（与 query 等价）")),
                    ("query", p_str("q 的别名：自然语言视觉描述（支持中英文）")),
                    ("negative_query", p_str("可选：负向排除词（用于实时 GUI SigLIP 2 桥接）")),
                    ("negativeQuery", p_str("negative_query 的 camelCase 别名")),
                    ("vector", p_arr(Some("number"), "可选浮点查询向量（直连本地 VecIndex / 向量索引）")),
                    ("similar_to_id", p_str("可选参照条目 ID：复用该条目向量查找语义最相似资产")),
                    ("folder", p_str("限定文件夹 id 或名字")),
                    ("tag", p_str("限定标签")),
                    ("ext", p_str("限定扩展名")),
                    ("limit", p_int_spec(Some(1), Some(MAX_SEMANTIC_LIMIT as i64), Some(DEFAULT_SEMANTIC_LIMIT as i64), "")),
                    ("min_score", p_num("最低相似度/RRF 分数阈值")),
                    ("rrf_k", p_num_spec(None, None, Some(60.0), "")),
                    ("vec_weight", p_num_spec(None, None, Some(1.0), "")),
                    ("fts_weight", p_num_spec(None, None, Some(1.0), "")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "color_similar",
            "基于感知均匀 OKLab/OKLCH 色彩空间按目标色（#RRGGBB/#RGB/[r,g,b]）或参照条目 ID 检索主色/调色板最接近的素材（兼支持别名 color_search），严格过滤 NO_MCP。",
            schema_props(
                &[
                    ("color", p_any("目标颜色：HEX 字符串如 \"#FF5500\" / \"#F50\" 或 [r,g,b] 数组")),
                    ("hex", p_str("color 的 HEX 字符串别名")),
                    ("item_id", p_str("可选参照条目 ID（取其主色作为目标色）")),
                    ("max_distance", p_num_spec(Some(0.0), Some(2.0), Some(DEFAULT_COLOR_SIMILAR_DIST), "OKLab 欧氏距离上限（默认 0.25，越小越严格）")),
                    ("tolerance", p_num_spec(Some(0.0), Some(2.0), None, "max_distance 的别名（0.0..=2.0）")),
                    ("folder", p_str("可选：限定文件夹 ID 或名称")),
                    ("tag", p_str("")),
                    ("ext", p_str("")),
                    ("includeDeleted", p_bool(None, "是否包含回收站（默认 false）")),
                    ("offset", p_int("分页偏移（默认 0）")),
                    ("limit", p_int_spec(Some(1), Some(MAX_LIMIT as i64), Some(40), "")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "people_list",
            "读取资源库人物表（people / asset_people 及 Eagle 内存覆盖层）与可见资产出现统计（兼支持别名 list_people），严格剔除 NO_MCP 受保护资产与仅存在于私密目录中的人物。",
            schema_props(
                &[
                    ("q", p_str("可选：按人物名称或 ID 子串过滤")),
                    ("include_hidden", p_bool(Some(false), "是否包含用户标记隐藏的人物（仍严格遵守 NO_MCP）")),
                    ("includeHidden", p_bool(None, "include_hidden 的 camelCase 别名")),
                    ("includeDeleted", p_bool(Some(false), "是否计入回收站中的可见资产（默认 false）")),
                    ("person_id", p_str("可选：指定人物 ID，附带其 MCP 可见的条目 ID 列表")),
                    ("limit", p_int_spec(Some(1), Some(MAX_LIMIT as i64), Some(100), "")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "list_folders",
            "文件夹：扁平清单（含层级路径与计数）、树、智能文件夹（遵守 NO_MCP 隔离）。",
            empty_schema.clone(),
            ro.clone(),
        ),
        tool_def(
            "list_tags",
            "标签清单与全库标签计数（遵守 NO_MCP 隔离）。",
            empty_schema.clone(),
            ro.clone(),
        ),
        tool_def(
            "duplicates",
            "重复文件与视觉相似图片分组（exact 按大小+前缀+SHA-1 精确查重；similar 按 64-bit dHash 感知哈希汉明距离近似查重，严格遵守 MCP 隐私隔离）。",
            schema_props(
                &[
                    ("mode", p_str_enum(&["exact", "similar"], Some("exact"), "查重模式：exact（精确字节哈希）或 similar（64-bit dHash 视觉近似）")),
                    ("threshold", p_int_spec(Some(0), Some(PHASH_MAX_THRESHOLD as i64), Some(PHASH_DEFAULT_THRESHOLD as i64), "similar 模式的汉明距离阈值（0..=7，默认 3；越小越严格）")),
                    ("minSize", p_int("参与查重的最小文件字节数（exact 默认 1024，similar 默认 0）")),
                ],
                &[],
            ),
            ro.clone(),
        ),
        tool_def(
            "prompt_render",
            "读取轻量 Prompt 模板虚拟资产并按 vars 填充 {{var}} 占位符（只读，严格遵守 NO_MCP 隔离，零存在性预言机）。",
            schema_props(
                &[
                    ("id", p_str("Prompt 模板虚拟资产 ID")),
                    ("vars", p_map("可选变量键值映射，用于替换模板中的 {{var}}")),
                ],
                &["id"],
            ),
            ro.clone(),
        ),
        tool_def(
            "text_search",
            "跨文本正文（asset_text_content：文档/代码/音频转写/字幕/归档目录）、轻量虚拟资产正文与 OCR 索引的统一全文检索（严格过滤 NO_MCP，返回时间戳与摘要片段）。",
            schema_props(
                &[
                    ("q", p_str("搜索关键词（支持中英文与短词）")),
                    ("source_kind", p_str("可选来源限定：document / code / transcript / subtitle / archive_names / payload / ocr")),
                    ("domain", p_str("可选资产域筛选")),
                    ("folder", p_str("可选文件夹 ID 或名称")),
                    ("tag", p_str("可选标签名")),
                    ("includeDeleted", p_bool(Some(false), "")),
                    ("offset", p_int_spec(None, None, Some(0), "")),
                    ("limit", p_int_spec(None, Some(MAX_LIMIT as i64), Some(50), "")),
                ],
                &["q"],
            ),
            ro.clone(),
        ),
        tool_def(
            "compound_members",
            "读取复合资产包（RAW+JPG / 图像序列 / PBR 材质集 / 字体家族等）的全部成员列表与角色信息（只读，严格遵守 NO_MCP 隔离）。",
            schema_props(&[("id", p_str("复合资产主条目 ID"))], &["id"]),
            ro.clone(),
        ),
        tool_def(
            "archive_inspect",
            "只读检视归档包（ZIP/7z/RAR 等）已索引的目录清单与条目列表，绝不向磁盘解压任何文件（严格遵守 NO_MCP 隔离）。",
            schema_props(
                &[
                    ("id", p_str("归档资产条目 ID")),
                    ("q", p_str("可选：按归档内路径关键词过滤")),
                    ("limit", p_int_spec(None, Some(1000), Some(200), "")),
                ],
                &["id"],
            ),
            ro.clone(),
        ),
        tool_def(
            "actions",
            "领域 action 注册表（与 CLI / HTTP 同一份定义，已过滤 MCP 受限管理动作）。",
            empty_schema,
            ro,
        ),
    ];

    if allow_write {
        let rw_non_dest = tool_annotations(false, false, false, false);
        tools.push(tool_def(
            "item_update",
            "[action item.update · 写库操作] 通用安全资产元数据更新（支持 id/iid/ids/patch、star/annotation/url/tags/tags_add/tags_remove/folders/folders_add/folders_remove/name/triage/is_deleted）。默认 dry_run=true 预览变更，传 false 落盘并写入 SQLite 真 Undo/Redo 或 SHA-256 撤销日志；严格拒绝修改 mcp_visible=0 资产、归入 mcp_visible=0 文件夹及原位物理目录虚映射。",
            schema_props(
                &[
                    ("id", p_str("单个目标条目 ID（与 iid / ids 任选其一）")),
                    ("iid", p_str("id 的兼容别名")),
                    ("ids", p_arr(Some("string"), "批量目标条目 ID 列表")),
                    ("patch", p_map("可选：嵌套更新字段对象")),
                    ("name", p_str("新显示标题（In-Place 仅改显示标题 alias，不动磁盘文件）")),
                    ("star", p_int_spec(Some(0), Some(5), None, "星级评分 0..=5")),
                    ("triage", p_any("审片状态：\"pick\" | \"reject\" | \"none\" 或整数 0..=2（仅原生 .trovelib / In-Place）")),
                    ("annotation", p_str_or_null("备注文本（null 或空串清除）")),
                    ("url", p_str_or_null("来源 URL（null 或空串清除）")),
                    ("is_deleted", p_bool(None, "回收站/隐藏状态")),
                    ("isDeleted", p_bool(None, "is_deleted 的 camelCase 别名")),
                    ("tags", p_arr(Some("string"), "全量替换标签列表")),
                    ("tags_add", p_arr(Some("string"), "增量添加标签")),
                    ("tags_remove", p_arr(Some("string"), "增量移除标签")),
                    ("addTags", p_arr(Some("string"), "tags_add 别名")),
                    ("removeTags", p_arr(Some("string"), "tags_remove 别名")),
                    ("folders", p_arr(Some("string"), "全量替换文件夹 ID 列表（拒绝隐藏文件夹与原位物理目录）")),
                    ("folders_add", p_arr(Some("string"), "增量归入文件夹 ID 列表（拒绝隐藏文件夹与原位物理目录）")),
                    ("folders_remove", p_arr(Some("string"), "增量移出文件夹 ID 列表")),
                    ("addFolders", p_arr(Some("string"), "folders_add 别名")),
                    ("removeFolders", p_arr(Some("string"), "folders_remove 别名")),
                    ("dry_run", p_bool(Some(true), "true（默认）= 仅预览 would_change 不落盘；false = 真实提交并记录可撤销历史")),
                    ("journal_dir", p_str("可选：Eagle Legacy 模式撤销日志目录")),
                    ("force", p_bool(Some(false), "跳过 Eagle 占用守卫（默认 false）")),
                ],
                &[],
            ),
            annotations_for_action("item.update", true),
        ));

        for a in list_actions() {
            if !a.get("needs_write").and_then(|v| v.as_bool()).unwrap_or(false) {
                continue;
            }
            let aname = a["name"].as_str().unwrap_or("");
            if is_mcp_restricted_action(aname) || aname == "item.update" {
                continue;
            }
            let doc = a["doc"].as_str().unwrap_or("");
            tools.push(tool_def(
                &derived_name(aname),
                &format!("[action {aname} · 写库操作] {doc}默认 dry_run=true，传 false 才落盘。"),
                action_schema(&a),
                annotations_for_action(aname, true),
            ));
        }

        tools.push(tool_def(
            "moodboard_create",
            "[原生工作流 · 写库操作] 创建情绪板并自动排布节点（仅 .trovelib / 原位库；严格遵守 NO_MCP，默认 dry_run=true）。",
            schema_props(
                &[
                    ("name", p_str("情绪板名称")),
                    ("item_ids", p_arr(Some("string"), "可选：要自动网格排布的条目 ID 列表")),
                    ("nodes", p_arr(Some("object"), "可选：显式节点数组 [{item_id, x, y, w, h, note, kind}]")),
                    ("dry_run", p_bool(None, "True（默认）= 只预览 would_change，不写库；传 false 才落盘")),
                ],
                &["name"],
            ),
            rw_non_dest.clone(),
        ));
        tools.push(tool_def(
            "stack_create",
            "[原生工作流 · 写库操作] 将 2 个以上素材归入同一叠放组（仅 .trovelib / 原位库；严格遵守 NO_MCP，默认 dry_run=true）。",
            schema_props(
                &[
                    ("ids", p_arr(Some("string"), "成员条目 ID 列表（至少 2 条）")),
                    ("name", p_str("可选叠放组名称")),
                    ("lead_id", p_str("可选封面主图条目 ID（默认取 ids[0]）")),
                    ("dry_run", p_bool(None, "True（默认）= 只预览 would_change，不写库；传 false 才落盘")),
                ],
                &["ids"],
            ),
            rw_non_dest,
        ));
    }
    tools
}
