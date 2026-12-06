import AppKit
import CoreGraphics
import CoreText
import Foundation
import PDFKit

// MARK: - Deterministic VLM Copilot Workflow Types

enum VLMWorkflowKind: String, CaseIterable, Identifiable, Sendable {
    case smartQuery
    case semanticRename
    case artDirectionBrief
    case mediaSummary

    var id: String { rawValue }

    var title: String {
        switch self {
        case .smartQuery:
            return TroveL10n.t("vlm.copilot.wf.smart_query", fallback: "自然语言筛选")
        case .semanticRename:
            return TroveL10n.t("vlm.copilot.wf.rename", fallback: "语义批量重命名")
        case .artDirectionBrief:
            return TroveL10n.t("vlm.copilot.wf.brief", fallback: "情绪板视觉指导卡")
        case .mediaSummary:
            return TroveL10n.t("vlm.copilot.wf.summary", fallback: "长媒体一键摘要")
        }
    }

    var systemImage: String {
        switch self {
        case .smartQuery: return "line.3.horizontal.decrease.circle"
        case .semanticRename: return "character.cursor.ibeam"
        case .artDirectionBrief: return "rectangle.3.group.bubble"
        case .mediaSummary: return "doc.text.magnifyingglass"
        }
    }

    var subtitle: String {
        switch self {
        case .smartQuery:
            return TroveL10n.t(
                "vlm.copilot.wf.smart_query.sub",
                fallback: "将自然语言转译为 82 项属性规则与查询 DSL，严格校验并实时预览命中数"
            )
        case .semanticRename:
            return TroveL10n.t(
                "vlm.copilot.wf.rename.sub",
                fallback: "提取主体 / 光影 / 构图按模板生成命名对比表，原位库仅改标题且支持 ⌘Z 撤销"
            )
        case .artDirectionBrief:
            return TroveL10n.t(
                "vlm.copilot.wf.brief.sub",
                fallback: "汇总情绪板画面、色板、字体与材质元数据，生成可复制或存为虚拟资产的 Art Direction Brief"
            )
        case .mediaSummary:
            return TroveL10n.t(
                "vlm.copilot.wf.summary.sub",
                fallback: "汇总长视频关键帧拼图、PDF 目录文本或时间码转写稿，一键生成摘要并写入 AI 富化库"
            )
        }
    }
}

// MARK: - Pipeline 1: 82-Attribute Smart Folder / Query DSL Models & Strict Validator

enum VLMConditionPropKind: String, Sendable {
    case string
    case number
    case date
    case set
    case enumValue
    case color
    case fontActivation
}

struct VLMConditionPropCatalogEntry: Sendable {
    let name: String
    let label: String
    let kind: VLMConditionPropKind
    let allowedMethods: [String]
    let enumOptions: [String]
    let units: [String]
    let defaultUnit: String?
}

struct VLMValidatedConditionRule: Identifiable, Hashable, Sendable {
    var id: UUID = UUID()
    var property: String
    var method: String
    var stringValue: String = ""
    var listValues: [String] = []
    var numberMin: Double = 0
    var numberMax: Double = 0
    var unit: String? = nil

    var summaryText: String {
        let propLabel = VLMCopilotEngine.propertySpec(for: property)?.label ?? property
        let mLabel = VLMCopilotEngine.methodDisplayLabel(method)
        if VLMCopilotEngine.isNoValueMethod(method) {
            return "\(propLabel) \(mLabel)"
        }
        guard let spec = VLMCopilotEngine.propertySpec(for: property) else {
            return "\(propLabel) \(mLabel) \(stringValue)"
        }
        switch spec.kind {
        case .set:
            return "\(propLabel) \(mLabel) [\(listValues.joined(separator: ", "))]"
        case .number:
            let unitSuffix = unit.map { " \($0)" } ?? ""
            if method == "between" {
                return "\(propLabel) \(Self.fmtNum(numberMin)) ~ \(Self.fmtNum(numberMax))\(unitSuffix)"
            }
            return "\(propLabel) \(mLabel) \(Self.fmtNum(numberMin))\(unitSuffix)"
        case .date:
            if method == "within" {
                return "\(propLabel) \(mLabel) \(max(1, Int(numberMin.rounded()))) 天"
            }
            return "\(propLabel) \(mLabel) \(stringValue.isEmpty ? Self.fmtNum(numberMin) : stringValue)"
        case .string, .enumValue, .color, .fontActivation:
            return "\(propLabel) \(mLabel) \(stringValue)"
        }
    }

    private static func fmtNum(_ v: Double) -> String {
        if abs(v.rounded() - v) < 1e-4 {
            return String(Int(v.rounded()))
        }
        return String(format: "%.2f", v)
    }

    /// Serializes cleanly to the exact Rust `trove-conditions` v0.9.5 (82-property) wire format.
    func toConditionJSONObject() -> [String: Any] {
        let canonProp = VLMCopilotEngine.canonicalPropertyName(property)
        var obj: [String: Any] = [
            "property": canonProp,
            "method": method,
        ]
        if VLMCopilotEngine.isNoValueMethod(method) {
            return obj
        }
        guard let spec = VLMCopilotEngine.propertySpec(for: canonProp) else {
            obj["value"] = stringValue
            return obj
        }
        switch spec.kind {
        case .set:
            let clean = listValues
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            obj["value"] = clean
        case .number:
            let second = (method == "between") ? numberMax : numberMin
            obj["value"] = [numberMin, second]
            if let defU = spec.defaultUnit {
                let effectiveUnit = (unit != nil && spec.units.contains(unit!)) ? unit! : defU
                obj["unit"] = effectiveUnit
            }
        case .date:
            if method == "within" {
                obj["value"] = [max(1, Int(numberMin.rounded()))]
            } else {
                obj["value"] = [numberMin, numberMax]
            }
        case .enumValue:
            let cleaned = stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if canonProp == "rating" {
                obj["value"] = (cleaned.isEmpty || cleaned == "0") ? "none" : cleaned
            } else if canonProp == "type" {
                obj["value"] = cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "."))
            } else {
                obj["value"] = cleaned
            }
        case .string, .color, .fontActivation:
            obj["value"] = stringValue
        }
        return obj
    }
}

struct VLMSmartQueryPlan: Equatable, Sendable {
    var suggestedName: String
    var queryDSL: String
    var matchMode: String // "AND" | "OR"
    var rules: [VLMValidatedConditionRule]
    var explanation: String
    var validationWarnings: [String]

    func toConditionsPayload() -> [[String: Any]] {
        guard !rules.isEmpty else { return [] }
        return [[
            "match": matchMode.uppercased() == "OR" ? "OR" : "AND",
            "rules": rules.map { $0.toConditionJSONObject() },
        ]]
    }

    func toConditionsJSONString() -> String? {
        let payload = toConditionsPayload()
        guard !payload.isEmpty else { return nil }
        return FFIJSON.encode(payload, context: "vlm.smartQuery.conditions")
    }
}

// MARK: - Pipeline 2: Semantic Batch Rename Models

struct VLMSemanticRenameRow: Identifiable, Hashable, Sendable {
    var id: String { itemId }
    let itemId: String
    let itemIdx: UInt32
    let originalName: String
    let ext: String
    var subject: String
    var lighting: String
    var composition: String
    var style: String
    var mood: String
    var proposedName: String
    var isIncluded: Bool
    var sourceBadge: String
    var warning: String?
}

// MARK: - Pipeline 3: Moodboard Art Direction Brief Models

struct VLMArtDirectionBrief: Identifiable, Equatable, Sendable {
    let id: UUID = UUID()
    var title: String
    var conceptSummary: String
    var visualKeywords: [String]
    var colorRationale: String
    var colorHexes: [String]
    var lightingAndAtmosphere: String
    var typographyNotes: String
    var materialAndTextureNotes: String
    var dos: [String]
    var donts: [String]
    var deliverableNotes: String
    var sourceSummary: String

    func toMarkdown() -> String {
        var lines: [String] = []
        lines.append("# \(title)")
        lines.append("")
        if !conceptSummary.isEmpty {
            lines.append("## 核心视觉方向")
            lines.append(conceptSummary)
            lines.append("")
        }
        if !visualKeywords.isEmpty {
            lines.append("**视觉关键词**：\(visualKeywords.joined(separator: " · "))")
            lines.append("")
        }
        if !colorHexes.isEmpty || !colorRationale.isEmpty {
            lines.append("## 色彩策略")
            if !colorHexes.isEmpty {
                lines.append("- 色板：\(colorHexes.map { "`\($0)`" }.joined(separator: " "))")
            }
            if !colorRationale.isEmpty {
                lines.append("- 说明：\(colorRationale)")
            }
            lines.append("")
        }
        if !lightingAndAtmosphere.isEmpty {
            lines.append("## 光影与氛围")
            lines.append(lightingAndAtmosphere)
            lines.append("")
        }
        if !typographyNotes.isEmpty {
            lines.append("## 字体与排版建议")
            lines.append(typographyNotes)
            lines.append("")
        }
        if !materialAndTextureNotes.isEmpty {
            lines.append("## 材质与纹理参考")
            lines.append(materialAndTextureNotes)
            lines.append("")
        }
        if !dos.isEmpty || !donts.isEmpty {
            lines.append("## 执行边界（Do / Don't）")
            for item in dos { lines.append("- [x] **Do**：\(item)") }
            for item in donts { lines.append("- [ ] **Don't**：\(item)") }
            lines.append("")
        }
        if !deliverableNotes.isEmpty {
            lines.append("## 交付与后续建议")
            lines.append(deliverableNotes)
            lines.append("")
        }
        if !sourceSummary.isEmpty {
            lines.append("---")
            lines.append("*\(sourceSummary)*")
        }
        return lines.joined(separator: "\n")
    }

    func toBodyJSON() -> [String: Any] {
        [
            "schema": "trove.art_direction_brief.v1",
            "title": title,
            "conceptSummary": conceptSummary,
            "visualKeywords": visualKeywords,
            "colorRationale": colorRationale,
            "colorHexes": colorHexes,
            "lightingAndAtmosphere": lightingAndAtmosphere,
            "typographyNotes": typographyNotes,
            "materialAndTextureNotes": materialAndTextureNotes,
            "dos": dos,
            "donts": donts,
            "deliverableNotes": deliverableNotes,
            "sourceSummary": sourceSummary,
        ]
    }
}

// MARK: - Pipeline 4: Long Media Summary Models

enum VLMMediaSummarySourceMode: String, CaseIterable, Identifiable, Sendable {
    case auto
    case videoContactSheet
    case pdfOutline
    case transcript

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return TroveL10n.t("vlm.summary.mode.auto", fallback: "自动识别")
        case .videoContactSheet: return TroveL10n.t("vlm.summary.mode.video", fallback: "视频关键帧拼图")
        case .pdfOutline: return TroveL10n.t("vlm.summary.mode.pdf", fallback: "PDF 目录与正文")
        case .transcript: return TroveL10n.t("vlm.summary.mode.transcript", fallback: "时间码转写稿")
        }
    }
}

struct VLMMediaChapter: Identifiable, Hashable, Sendable {
    var id: String { "\(marker)|\(headline)" }
    let marker: String
    let headline: String
    let detail: String
}

struct VLMMediaSummaryResult: Identifiable, Equatable, Sendable {
    let id: UUID = UUID()
    let itemId: String
    let itemName: String
    let modeUsed: VLMMediaSummarySourceMode
    var caption: String
    var style: String
    var lighting: String
    var mood: String
    var shadowTags: [String]
    var chapters: [VLMMediaChapter]
    var takeaways: [String]
    let modelId: String
    let sourceMetaSummary: String
}

// MARK: - Deterministic VLM Copilot Engine (Strictly 127.0.0.1 Loopback)

enum VLMCopilotEngine {
    // MARK: 82-Property Master Catalog (1:1 with trove-conditions/src/spec.rs + #24 v0.9.5 additions)

    private static let stringMethods = ["equal", "startWith", "endWith", "contain", "uncontain", "empty", "not-empty", "regex"]
    private static let numericMethods = ["=", ">=", "<=", ">", "<", "between"]
    private static let dateMethods = ["on", "before", "after", "between", "within"]
    private static let setMethods = ["union", "intersection", "equal", "identity", "empty", "not-empty"]
    private static let ratingMethods = ["equal", "unequal", "contain"]
    private static let enumEqMethods = ["equal", "unequal"]
    private static let colorMethods = ["similar", "accuracy", "grayscale"]
    private static let fontMethods = ["activate", "deactivate"]

    static let all82PropertyCatalog: [VLMConditionPropCatalogEntry] = [
        // Core strings (14 incl. unlocked `comments`)
        .init(name: "name", label: "标题", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "url", label: "链接", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "annotation", label: "注释", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "folderName", label: "文件夹名", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "comments", label: "评论 / 书签备注", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "camera", label: "相机", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "lens", label: "镜头", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "colorSpace", label: "色彩空间", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "prompt", label: "AI 提示词", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "model", label: "AI 模型", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "generator", label: "AI 生成器", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "sampler", label: "采样器", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "seed", label: "随机种子", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "lora", label: "LoRA", kind: .set, allowedMethods: setMethods, enumOptions: [], units: [], defaultUnit: nil),
        // Core numbers (11)
        .init(name: "width", label: "宽度", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "height", label: "高度", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "fileSize", label: "文件大小", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: ["kb", "mb"], defaultUnit: "mb"),
        .init(name: "duration", label: "时长", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: ["s", "m", "h"], defaultUnit: "s"),
        .init(name: "bpm", label: "BPM", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "iso", label: "ISO", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "aperture", label: "光圈", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "focalLength", label: "焦距", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "shutter", label: "快门", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "steps", label: "AI 步数", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "cfgScale", label: "CFG", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        // Dates (5)
        .init(name: "createTime", label: "创建日期", kind: .date, allowedMethods: dateMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "btime", label: "添加日期", kind: .date, allowedMethods: dateMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "mtime", label: "修改日期", kind: .date, allowedMethods: dateMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "timestamp", label: "时间戳", kind: .date, allowedMethods: dateMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "takenAt", label: "拍摄日期", kind: .date, allowedMethods: dateMethods, enumOptions: [], units: [], defaultUnit: nil),
        // Sets & Enums & Color (12)
        .init(name: "tags", label: "标签", kind: .set, allowedMethods: setMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "folders", label: "文件夹", kind: .set, allowedMethods: setMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "person", label: "人物", kind: .set, allowedMethods: setMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "type", label: "类型", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: [
            "video", "audio", "font", "image", "office", "raw", "design", "3d", "other", "url",
            "jpg", "jpeg", "png", "gif", "svg", "psd", "ai", "pdf", "bmp", "ico", "tif", "webp",
            "avif", "heic", "jxl", "glb", "usdz",
        ], units: [], defaultUnit: nil),
        .init(name: "triage", label: "审片状态", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["none", "pick", "reject"], units: [], defaultUnit: nil),
        .init(name: "hasGps", label: "含 GPS 定位", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["true", "false"], units: [], defaultUnit: nil),
        .init(name: "isMissing", label: "文件缺失", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["true", "false"], units: [], defaultUnit: nil),
        .init(name: "aiPrivacy", label: "AI 索引权限", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["allowed", "blocked"], units: [], defaultUnit: nil),
        .init(name: "rating", label: "评分", kind: .enumValue, allowedMethods: ratingMethods, enumOptions: ["none", "1", "2", "3", "4", "5"], units: [], defaultUnit: nil),
        .init(name: "shape", label: "形状", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: [
            "landscape", "portrait", "square", "panoramic-landscape", "panoramic-portrait", "custom",
        ], units: [], defaultUnit: nil),
        .init(name: "color", label: "颜色", kind: .color, allowedMethods: colorMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "fontActivated", label: "字体已激活", kind: .fontActivation, allowedMethods: fontMethods, enumOptions: [], units: [], defaultUnit: nil),
        // v0.9.0 Taxonomy & Compound (6)
        .init(name: "domain", label: "资产域", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: [
            "visual_2d", "motion_video", "audio_sound", "spatial_3d", "creative_ai", "typography", "text_code", "web_archive", "unknown",
        ], units: [], defaultUnit: nil),
        .init(name: "representation", label: "资产形态", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["atomic", "compound", "virtual", "reference"], units: [], defaultUnit: nil),
        .init(name: "subtype", label: "资产子类", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "traits", label: "能力特征", kind: .set, allowedMethods: setMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "compoundKind", label: "复合类型", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: [
            "none", "raw_jpg_pair", "image_sequence", "pbr_material_set", "font_family", "live_photo",
            "project_preview_pair", "audio_stems", "icon_pack", "sprite_sheet", "model_3d_bundle",
            "mockup_pack", "web_archive_pair", "archive_container", "rig_2d_bundle", "custom_bundle",
        ], units: [], defaultUnit: nil),
        .init(name: "memberCount", label: "成员数量", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        // v0.9.0 Font / Audio / 3D / Code / Docs (12)
        .init(name: "fontFamily", label: "字体家族", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "fontStyle", label: "字体风格", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["sans", "serif", "mono", "display", "handwriting"], units: [], defaultUnit: nil),
        .init(name: "fontLicense", label: "字体授权", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "fontCjk", label: "CJK 覆盖", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["any", "sc", "tc", "jp", "kr", "none"], units: [], defaultUnit: nil),
        .init(name: "audioKey", label: "音乐调性", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "audioLufs", label: "响度 (LUFS)", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "audioUcs", label: "UCS 分类", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "meshTriangles", label: "三角面数", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "pbrSlots", label: "PBR 通道", kind: .set, allowedMethods: setMethods, enumOptions: ["albedo", "normal", "roughness", "metallic", "ao", "height", "emissive", "opacity"], units: [], defaultUnit: nil),
        .init(name: "aigcArch", label: "AI 模型架构", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "codeLang", label: "编程语言", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "pageCount", label: "页数", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        // v0.9.1 Video & Watch Footprint (10)
        .init(name: "fps", label: "帧率 (FPS)", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "videoCodec", label: "视频编码", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "aspectRatio", label: "画面比例", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["16:9", "9:16", "2.39:1", "1:1", "4:3", "3:4", "4:5", "21:9", "other"], units: [], defaultUnit: nil),
        .init(name: "resolutionTier", label: "分辨率档位", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["8k", "6k", "4k", "2k", "1080p", "720p", "sd"], units: [], defaultUnit: nil),
        .init(name: "videoBitrate", label: "视频码率", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: ["mbps", "kbps"], defaultUnit: "mbps"),
        .init(name: "hasAudio", label: "包含音轨", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["true", "false"], units: [], defaultUnit: nil),
        .init(name: "logProfile", label: "Log 色彩曲线", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "videoBookmarks", label: "视频标记数", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "playCount", label: "观看次数", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "lastViewedDays", label: "距上次观看天数", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        // v0.9.5 AI Quality, VLM Enrichment, Lineage, Revisions & C2PA (12 new -> total 82!)
        .init(name: "aestheticScore", label: "美学评分", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "sharpScore", label: "清晰度评分", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "blurScore", label: "模糊度评分", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "eyesClosed", label: "闭眼检测", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["true", "false"], units: [], defaultUnit: nil),
        .init(name: "isUtility", label: "实用图 / 截图", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["true", "false"], units: [], defaultUnit: nil),
        .init(name: "vlmCaption", label: "VLM 画面描述", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "vlmStyle", label: "VLM 风格", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "vlmLighting", label: "VLM 光影", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "vlmMood", label: "VLM 氛围", kind: .string, allowedMethods: stringMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "linkKind", label: "血缘链接类型", kind: .set, allowedMethods: setMethods, enumOptions: [
            "prompt_output", "workflow_output", "model_sample", "book_excerpt", "lut_reference", "derived_from", "related",
        ], units: [], defaultUnit: nil),
        .init(name: "revisionCount", label: "历史版本数", kind: .number, allowedMethods: numericMethods, enumOptions: [], units: [], defaultUnit: nil),
        .init(name: "c2paSource", label: "C2PA 内容来源", kind: .enumValue, allowedMethods: enumEqMethods, enumOptions: ["none", "camera", "ai_generated", "edited", "unknown"], units: [], defaultUnit: nil),
    ]

    private static let catalogByName: [String: VLMConditionPropCatalogEntry] = {
        Dictionary(uniqueKeysWithValues: all82PropertyCatalog.map { ($0.name, $0) })
    }()

    private static let catalogByLowerName: [String: VLMConditionPropCatalogEntry] = {
        Dictionary(uniqueKeysWithValues: all82PropertyCatalog.map { ($0.name.lowercased(), $0) })
    }()

    static func canonicalPropertyName(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.lowercased() == "ext" { return "type" }
        if let exact = catalogByName[trimmed] { return exact.name }
        if let ci = catalogByLowerName[trimmed.lowercased()] { return ci.name }
        return trimmed
    }

    static func propertySpec(for name: String) -> VLMConditionPropCatalogEntry? {
        catalogByName[canonicalPropertyName(name)]
    }

    static func isNoValueMethod(_ method: String) -> Bool {
        ["empty", "not-empty", "grayscale", "activate", "deactivate"].contains(method)
    }

    static func methodDisplayLabel(_ method: String) -> String {
        switch method {
        case "equal": return "等于"
        case "unequal": return "不等于"
        case "startWith": return "开头是"
        case "endWith": return "结尾是"
        case "contain": return "包含"
        case "uncontain": return "不包含"
        case "empty": return "为空"
        case "not-empty": return "不为空"
        case "regex": return "正则匹配"
        case "=": return "="
        case ">=": return "≥"
        case "<=": return "≤"
        case ">": return ">"
        case "<": return "<"
        case "between": return "介于"
        case "on": return "当天"
        case "before": return "早于"
        case "after": return "晚于"
        case "within": return "最近"
        case "union": return "含任一"
        case "intersection": return "全包含"
        case "identity": return "不含"
        case "similar": return "色相接近"
        case "accuracy": return "精确接近"
        case "grayscale": return "是灰度"
        case "activate": return "已激活"
        case "deactivate": return "未激活"
        default: return method
        }
    }

    // MARK: - Pipeline 1 Execution: Natural Language -> 82-Attribute Smart Folder / Query DSL

    static func generateSmartQueryPlan(
        prompt naturalLanguage: String,
        vlm: LocalVLMHub
    ) async throws -> VLMSmartQueryPlan {
        let cleanPrompt = naturalLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanPrompt.isEmpty else {
            throw NSError(domain: "VLMCopilotEngine", code: 101, userInfo: [NSLocalizedDescriptionKey: "请输入要筛选的自然语言描述"])
        }
        let backend = await MainActor.run { vlm.backend }
        let baseURL = await MainActor.run { vlm.effectiveEndpoint }
        let modelName = await MainActor.run { vlm.resolvedActiveModelName }

        let propListSummary = all82PropertyCatalog.map { entry -> String in
            var s = "\(entry.name)(\(entry.kind.rawValue))"
            if !entry.enumOptions.isEmpty {
                s += "[\(entry.enumOptions.prefix(10).joined(separator: "|"))]"
            }
            if let u = entry.defaultUnit {
                s += "{\(entry.units.joined(separator: "/")),def:\(u)}"
            }
            return s
        }.joined(separator: ", ")

        let systemPrompt = """
        You translate a user's Chinese or English creative asset filter request into a deterministic Trove Smart Folder & Query DSL JSON object.
        STRICTLY return ONLY a valid JSON object (no markdown fences, no commentary) with exact schema:
        {
          "suggestedName": "Concise folder name (4-16 chars)",
          "queryDSL": "Optional compact Trove DSL string using supported prefixes (tag:, ext:, star>=, aesthetic>=, sharp>=, blur<=, is:blur, is:eyesclosed, is:utility, vlm:, style:, lighting:, mood:, link:, has:links, has:revisions, revs>=, c2pa:, last7d, last30d, thismonth)",
          "match": "AND",
          "explanation": "1 concise Chinese sentence explaining the filter",
          "rules": [
            {"property": "<one of 82 allowed properties>", "method": "<allowed method>", "value": "<string | [string] | [min,max] | [days]>", "unit": "<optional unit>"}
          ]
        }
        Allowed 82 properties: \(propListSummary).
        Allowed methods by kind:
        - string: equal, startWith, endWith, contain, uncontain, empty, not-empty, regex
        - number: =, >=, <=, >, <, between (value: [min, max]; aestheticScore/sharpScore/blurScore are in 0.0..1.0)
        - date: within (value: [days], e.g. [7] or [30]), on, before, after, between
        - set: union, intersection, equal, identity, empty, not-empty (value: ["a","b"])
        - enumValue: equal, unequal (rating also allows contain)
        - color: similar, accuracy, grayscale (value: "#RRGGBB")
        - fontActivation: activate, deactivate
        Never invent unknown property names. Keep rules <= 8.
        """

        let (_, jsonObj) = try await LocalVLMHub.callLoopbackStructuredJSON(
            systemPrompt: systemPrompt,
            userPrompt: "用户筛选需求：\(cleanPrompt)",
            imageDataURLs: [],
            backend: backend,
            baseURL: baseURL,
            modelName: modelName,
            temperature: 0.05,
            maxTokens: 1200,
            timeoutSeconds: 60
        )
        return validateAndSanitizeSmartQueryPlan(jsonObject: jsonObj, fallbackPrompt: cleanPrompt)
    }

    static func validateAndSanitizeSmartQueryPlan(
        jsonObject: [String: Any],
        fallbackPrompt: String
    ) -> VLMSmartQueryPlan {
        var warnings: [String] = []
        let suggestedName = FFIJSON.trimmedStr(jsonObject, "suggestedName", "name", "title")
            ?? String(fallbackPrompt.prefix(20))
        let queryDSL = (FFIJSON.trimmedStr(jsonObject, "queryDSL", "query_dsl", "dsl") ?? "")
        let rawMatch = (FFIJSON.trimmedStr(jsonObject, "match", "logic") ?? "AND").uppercased()
        let matchMode = (rawMatch == "OR") ? "OR" : "AND"
        let explanation = FFIJSON.trimmedStr(jsonObject, "explanation", "summary") ?? ""

        let rawRules: [[String: Any]] = {
            if let direct = FFIJSON.dictArray(jsonObject, "rules") { return direct }
            if let conds = FFIJSON.dictArray(jsonObject, "conditions"),
               let firstRules = conds.first?["rules"] as? [[String: Any]]
            {
                return firstRules
            }
            return []
        }()

        var validated: [VLMValidatedConditionRule] = []
        for raw in rawRules.prefix(12) {
            guard let rawProp = FFIJSON.trimmedStr(raw, "property", "field") else {
                warnings.append("跳过缺少 property 字段的条件")
                continue
            }
            let canon = canonicalPropertyName(rawProp)
            guard let spec = propertySpec(for: canon) else {
                warnings.append("已拦截未知属性「\(rawProp)」（不在 82 项白名单内）")
                continue
            }
            let rawMethod = FFIJSON.trimmedStr(raw, "method", "op", "operator") ?? spec.allowedMethods.first ?? "contain"
            let method: String
            if spec.allowedMethods.contains(rawMethod) {
                method = rawMethod
            } else {
                let fallbackMethod = spec.allowedMethods.first ?? "equal"
                warnings.append("属性「\(spec.label)」不支持操作符「\(rawMethod)」，已修正为「\(fallbackMethod)」")
                method = fallbackMethod
            }

            var rule = VLMValidatedConditionRule(property: spec.name, method: method)
            if isNoValueMethod(method) {
                validated.append(rule)
                continue
            }

            let val = raw["value"]
            switch spec.kind {
            case .string:
                let strVal = Self.stringifyLoose(val).trimmingCharacters(in: .whitespacesAndNewlines)
                guard !strVal.isEmpty else {
                    warnings.append("跳过空值文本条件「\(spec.label)」")
                    continue
                }
                rule.stringValue = strVal

            case .color:
                let hex = Self.stringifyLoose(val).trimmingCharacters(in: .whitespacesAndNewlines)
                if hex.hasPrefix("#") && (hex.count == 7 || hex.count == 4) {
                    rule.stringValue = hex
                } else {
                    warnings.append("颜色值「\(hex)」格式无效，已跳过")
                    continue
                }

            case .fontActivation:
                break

            case .enumValue:
                let strVal = Self.stringifyLoose(val).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !spec.enumOptions.isEmpty && !spec.enumOptions.contains(strVal) {
                    if let matched = spec.enumOptions.first(where: { $0.caseInsensitiveCompare(strVal) == .orderedSame }) {
                        rule.stringValue = matched
                    } else if spec.name == "type" && !strVal.isEmpty {
                        // Allow any clean file extension token for `type`
                        rule.stringValue = strVal.trimmingCharacters(in: CharacterSet(charactersIn: "."))
                    } else {
                        warnings.append("属性「\(spec.label)」枚举值「\(strVal)」不在允许列表内，已跳过")
                        continue
                    }
                } else if !strVal.isEmpty {
                    rule.stringValue = strVal
                } else {
                    warnings.append("跳过空枚举值条件「\(spec.label)」")
                    continue
                }

            case .set:
                var items: [String] = []
                if let arr = val as? [String] {
                    items = arr
                } else if let anyArr = val as? [Any] {
                    items = anyArr.compactMap { ($0 as? String) ?? ($0 as? NSNumber)?.stringValue }
                } else if let s = val as? String {
                    items = TroveFormat.parseTags(s)
                }
                items = items.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                if !spec.enumOptions.isEmpty {
                    items = items.map { $0.lowercased() }.filter { spec.enumOptions.contains($0) }
                }
                guard !items.isEmpty else {
                    warnings.append("跳过空集合条件「\(spec.label)」")
                    continue
                }
                rule.listValues = items

            case .number:
                let nums = Self.extractNumbers(from: val)
                guard let first = nums.first, first.isFinite, abs(first) <= 1e15 else {
                    warnings.append("属性「\(spec.label)」数值无效，已跳过")
                    continue
                }
                var a = first
                var b = nums.count >= 2 && nums[1].isFinite ? nums[1] : first
                if ["aestheticScore", "sharpScore", "blurScore"].contains(spec.name) {
                    if a > 1.0 && a <= 100.0 { a /= 100.0 }
                    if b > 1.0 && b <= 100.0 { b /= 100.0 }
                    a = max(0.0, min(1.0, a))
                    b = max(0.0, min(1.0, b))
                }
                if method == "between" && a > b { swap(&a, &b) }
                rule.numberMin = a
                rule.numberMax = b
                if let rawUnit = FFIJSON.trimmedStr(raw, "unit")?.lowercased(), spec.units.contains(rawUnit) {
                    rule.unit = rawUnit
                } else {
                    rule.unit = spec.defaultUnit
                }

            case .date:
                let nums = Self.extractNumbers(from: val)
                if method == "within" {
                    let days = max(1.0, min(3650.0, nums.first ?? 30.0))
                    rule.numberMin = days
                    rule.numberMax = days
                } else if let first = nums.first, first.isFinite {
                    rule.numberMin = first
                    rule.numberMax = nums.count >= 2 && nums[1].isFinite ? nums[1] : first
                } else {
                    warnings.append("日期条件「\(spec.label)」时间参数缺失，已自动改为最近 30 天")
                    rule.method = "within"
                    rule.numberMin = 30
                    rule.numberMax = 30
                }
            }
            validated.append(rule)
        }

        return VLMSmartQueryPlan(
            suggestedName: suggestedName,
            queryDSL: queryDSL,
            matchMode: matchMode,
            rules: validated,
            explanation: explanation,
            validationWarnings: warnings
        )
    }

    static func previewSmartQueryMatchCount(plan: VLMSmartQueryPlan, lib: TroveLibraryHandle) async -> Int? {
        let condJSON = plan.toConditionsJSONString()
        let q = plan.queryDSL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard condJSON != nil || !q.isEmpty else { return nil }
        return await Task.detached(priority: .userInitiated) {
            lib.queryMatchCount(q: q.isEmpty ? nil : q, conditionsJSON: condJSON)
        }.value
    }

    @MainActor
    @discardableResult
    static func executeSmartQueryOnWall(plan: VLMSmartQueryPlan, appState: AppState) async -> Int {
        guard let lib = appState.libHandle else { return 0 }
        let condJSON = plan.toConditionsJSONString()
        let q = plan.queryDSL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard condJSON != nil || !q.isEmpty else { return 0 }

        // Pure DSL without structured conditions -> populate search bar directly so user can edit inline.
        if condJSON == nil && !q.isEmpty {
            appState.searchMode = .keyword
            appState.activeWhitelistIds = nil
            appState.activeSimilarityBanner = nil
            appState.searchText = q
            appState.runQueryAndLayout()
            return appState.matchedTotal
        }

        let matchedIds: [String] = await Task.detached(priority: .userInitiated) {
            guard let qh = lib.runQueryV2(
                q: q.isEmpty ? nil : q,
                sort: "btime_desc",
                conditionsJSON: condJSON
            ) else { return [] }
            var ids: [String] = []
            ids.reserveCapacity(qh.total)
            if qh.total <= 4096 {
                for p in 0..<qh.total {
                    if let idx = qh.itemIdx(at: p), let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                        ids.append(iid)
                    }
                }
            } else {
                let allIds = lib.allItemIds()
                for p in 0..<qh.total {
                    if let idx = qh.itemIdx(at: p), Int(idx) < allIds.count {
                        let iid = allIds[Int(idx)]
                        if !iid.isEmpty { ids.append(iid) }
                    }
                }
            }
            return ids
        }.value

        guard appState.libHandle === lib else { return 0 }
        let safeIds = matchedIds.filter { !appState.isItemHiddenInLockedVault(itemId: $0) }
        appState.searchMode = .keyword
        appState.activeWhitelistIds = safeIds
        appState.activeSimilarityBanner = TroveL10n.f(
            "vlm.copilot.smart_query.banner",
            fallback: "VLM 筛选「%@」（共 %lld 项）",
            plan.suggestedName,
            safeIds.count
        )
        appState.runQueryAndLayout()
        return safeIds.count
    }

    @MainActor
    @discardableResult
    static func saveSmartQueryAsSmartFolder(
        plan: VLMSmartQueryPlan,
        name: String,
        appState: AppState
    ) async -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            appState.showToast(TroveL10n.t("batchops.s2.sf.enter_name", fallback: "请输入智能文件夹名称"))
            return false
        }
        let conds = plan.toConditionsPayload()
        guard !conds.isEmpty else {
            appState.showToast(TroveL10n.t("vlm.copilot.smart_query.need_rules", fallback: "请至少保留一条校验通过的属性条件"))
            return false
        }
        guard let outcome = await appState.runSerializedWriteAsync(
            refreshQuery: false,
            operation: { handle, jdir in
                handle.createSmartFolder(
                    name: cleanName,
                    conditions: conds,
                    icon: "sparkles",
                    iconColor: "",
                    journalDir: jdir
                )
            }
        ) else { return false }

        if outcome.ok {
            if let data = outcome.response?["data"] as? [String: Any],
               let sfid = FFIJSON.nonEmptyStr(data, "id", "sfid")
            {
                appState.setScope(.smartFolder(sfid))
            }
            appState.showToast(
                TroveL10n.f("batchops.s2.sf.created", fallback: "已新建智能文件夹「%@」", cleanName),
                severity: .success
            )
            return true
        } else {
            appState.showToast(
                outcome.errorMessage ?? TroveL10n.t("batchops.s2.sf.create_failed", fallback: "新建智能文件夹失败"),
                severity: .error
            )
            return false
        }
    }

    // MARK: - Pipeline 2 Execution: Semantic Standardized Batch Rename (`rename_disk = false`)

    static let defaultRenameTemplate = "{subject}_{lighting}_{composition}"

    static let renameTemplatePresets: [(label: String, template: String)] = [
        ("主体_光影_构图", "{subject}_{lighting}_{composition}"),
        ("主体_风格_氛围", "{subject}_{style}_{mood}"),
        ("原名_主体_光影", "{orig}_{subject}_{lighting}"),
        ("主体_构图_序号", "{subject}_{composition}_{seq}"),
    ]

    static func sanitizeFilenameStem(_ raw: String) -> String {
        let forbidden = CharacterSet(charactersIn: "/:\\*?\"<>|\r\n\t")
        let cleaned = raw.components(separatedBy: forbidden).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var out = cleaned
        while out.contains("  ") { out = out.replacingOccurrences(of: "  ", with: " ") }
        return String(out.prefix(96))
    }

    static func renderRenameTemplate(
        _ template: String,
        separator: String,
        row: VLMSemanticRenameRow,
        sequenceIndex: Int
    ) -> String {
        let sep = separator.isEmpty ? "_" : separator
        let seqStr = String(format: "%02d", sequenceIndex)
        var rendered = template
            .replacingOccurrences(of: "{subject}", with: row.subject)
            .replacingOccurrences(of: "{lighting}", with: row.lighting)
            .replacingOccurrences(of: "{composition}", with: row.composition)
            .replacingOccurrences(of: "{style}", with: row.style)
            .replacingOccurrences(of: "{mood}", with: row.mood)
            .replacingOccurrences(of: "{orig}", with: row.originalName)
            .replacingOccurrences(of: "{seq}", with: seqStr)

        if sep != "_" {
            rendered = rendered.replacingOccurrences(of: "_", with: sep)
        }
        // Collapse repeated separators and trim edges
        let parts = rendered
            .components(separatedBy: sep)
            .map { sanitizeFilenameStem($0) }
            .filter { !$0.isEmpty }
        let joined = parts.joined(separator: sep)
        return joined.isEmpty ? row.originalName : String(joined.prefix(96))
    }

    static func rebuildProposedRenameNames(
        rows: [VLMSemanticRenameRow],
        template: String,
        separator: String
    ) -> [VLMSemanticRenameRow] {
        var out = rows
        var seenNames: [String: Int] = [:]
        for i in out.indices {
            let base = renderRenameTemplate(template, separator: separator, row: out[i], sequenceIndex: i + 1)
            let key = base.lowercased()
            let count = (seenNames[key] ?? 0) + 1
            seenNames[key] = count
            let finalName = count > 1 ? "\(base)\(separator)\(String(format: "%02d", count))" : base
            out[i].proposedName = finalName
            out[i].warning = (finalName == out[i].originalName) ? "名称未变化" : nil
        }
        return out
    }

    /// Generates semantic naming facets (`subject`, `lighting`, `composition`, `style`, `mood`)
    /// for up to 32 selected assets using local loopback VLM (`127.0.0.1`) while reusing cached records where possible.
    @MainActor
    static func buildSemanticRenamePreview(
        itemIndices: [UInt32],
        template: String,
        separator: String,
        forceCallVLM: Bool,
        appState: AppState,
        onProgress: @MainActor @escaping (Int, Int) -> Void
    ) async throws -> [VLMSemanticRenameRow] {
        guard let lib = appState.libHandle else { return [] }
        let vlm = LocalVLMHub.shared
        vlm.ensureLoaded(for: appState.libraryPath)
        let backend = vlm.backend
        let baseURL = vlm.effectiveEndpoint
        let modelName = vlm.resolvedActiveModelName

        let limitedIndices = Array(itemIndices.prefix(32))
        var rows: [VLMSemanticRenameRow] = []
        rows.reserveCapacity(limitedIndices.count)

        let systemPrompt = """
        You generate concise Chinese creative asset naming tokens for standardized DAM file naming.
        Return ONLY valid JSON (no markdown fences) with exact keys:
        {"subject":"2-6 char main subject","lighting":"2-5 char lighting e.g. 暖阳/霓虹/柔光/逆光","composition":"2-5 char shot/framing e.g. 特写/中景/俯拍/对称","style":"2-5 char style","mood":"2-5 char mood"}
        Do not include punctuation or file extensions in values.
        """

        for (offset, idx) in limitedIndices.enumerated() {
            try Task.checkCancellation()
            onProgress(offset, limitedIndices.count)
            guard !appState.isItemHiddenInLockedVault(itemIdx: idx),
                  appState.isAIIndexingAllowed(itemIdx: idx),
                  let brief = lib.itemBrief(itemIdx: idx),
                  brief.isDeleted != true,
                  !brief.id.isEmpty
            else { continue }

            let cached = vlm.record(for: brief.id)
            if !forceCallVLM, let cached, !cached.caption.isEmpty {
                let derivedSubject = sanitizeFilenameStem(
                    cached.shadowTags.first ?? String(cached.caption.prefix(8))
                )
                let derivedComp = cached.shadowTags.dropFirst().first ?? "中景"
                rows.append(VLMSemanticRenameRow(
                    itemId: brief.id,
                    itemIdx: idx,
                    originalName: brief.name,
                    ext: brief.ext,
                    subject: derivedSubject.isEmpty ? brief.name : derivedSubject,
                    lighting: cached.lighting.isEmpty ? "自然光" : cached.lighting,
                    composition: sanitizeFilenameStem(derivedComp),
                    style: cached.style,
                    mood: cached.mood,
                    proposedName: brief.name,
                    isIncluded: true,
                    sourceBadge: TroveL10n.t("vlm.rename.src.cache", fallback: "VLM 缓存"),
                    warning: nil
                ))
                continue
            }

            guard let path = AICoreMLSupport.preferredLocalAssetPath(
                primary: lib.thumbPath(itemIdx: idx),
                fallback: lib.originalPath(itemIdx: idx),
                skipDataless: true
            ), let dataURL = LocalVLMHub.encodeImageFileJPEGDataURL(path: path, maxSide: 512) else {
                rows.append(VLMSemanticRenameRow(
                    itemId: brief.id,
                    itemIdx: idx,
                    originalName: brief.name,
                    ext: brief.ext,
                    subject: brief.name,
                    lighting: "",
                    composition: "",
                    style: "",
                    mood: "",
                    proposedName: brief.name,
                    isIncluded: false,
                    sourceBadge: TroveL10n.t("vlm.rename.src.skipped", fallback: "不可解码"),
                    warning: "本地缩略图缺失或仅存于云端"
                ))
                continue
            }

            let (_, obj) = try await LocalVLMHub.callLoopbackStructuredJSON(
                systemPrompt: systemPrompt,
                userPrompt: "原文件名：\(brief.name)。请提取用于规范命名的主体、光影、构图、风格与氛围短词。",
                imageDataURLs: [dataURL],
                backend: backend,
                baseURL: baseURL,
                modelName: modelName,
                temperature: 0.1,
                maxTokens: 320,
                timeoutSeconds: 45
            )
            let subject = sanitizeFilenameStem(FFIJSON.trimmedStr(obj, "subject") ?? brief.name)
            let lighting = sanitizeFilenameStem(FFIJSON.trimmedStr(obj, "lighting") ?? "")
            let composition = sanitizeFilenameStem(FFIJSON.trimmedStr(obj, "composition") ?? "")
            let style = sanitizeFilenameStem(FFIJSON.trimmedStr(obj, "style") ?? "")
            let mood = sanitizeFilenameStem(FFIJSON.trimmedStr(obj, "mood") ?? "")

            rows.append(VLMSemanticRenameRow(
                itemId: brief.id,
                itemIdx: idx,
                originalName: brief.name,
                ext: brief.ext,
                subject: subject.isEmpty ? brief.name : subject,
                lighting: lighting,
                composition: composition,
                style: style,
                mood: mood,
                proposedName: brief.name,
                isIncluded: true,
                sourceBadge: "VLM",
                warning: nil
            ))
        }
        onProgress(limitedIndices.count, limitedIndices.count)
        return rebuildProposedRenameNames(rows: rows, template: template, separator: separator)
    }

    /// Applies approved semantic renames strictly with `rename_disk = false` (alias-only on In-Place, ⌘Z undoable).
    @MainActor
    @discardableResult
    static func applySemanticRename(rows: [VLMSemanticRenameRow], appState: AppState) async -> Bool {
        guard appState.libHandle != nil else { return false }
        guard appState.guardWritableForLibraryMutation() else { return false }

        let pairs: [(String, String)] = rows.compactMap { row in
            guard row.isIncluded else { return nil }
            let clean = sanitizeFilenameStem(row.proposedName)
            guard !clean.isEmpty, clean != row.originalName else { return nil }
            return (row.itemId, clean)
        }
        guard !pairs.isEmpty else {
            appState.showToast(TroveL10n.t("batchops.s2.rename.nothing_to_rename", fallback: "没有需要重命名的条目"))
            return false
        }

        // In-Place safety invariant: ALWAYS `renameDisk: false` (modify display alias only, ⌘Z undoable).
        guard let outcome = await appState.runSerializedWriteAsync(
            rebindMediaIndices: true,
            operation: { handle, jdir in
                handle.executeRenameBatch(pairs: pairs, renameDisk: false, journalDir: jdir)
            }
        ) else { return false }

        if outcome.ok {
            for (iid, _) in pairs {
                appState.mediaPipeline?.invalidateItem(itemId: iid)
            }
            let isInPlace = appState.isInPlaceLibrary
            appState.showToast(
                isInPlace
                    ? TroveL10n.f(
                        "vlm.rename.toast.done_inplace",
                        fallback: "已按语义模板更新 %lld 项显示标题（原位磁盘文件零改动，可按 ⌘Z 撤销）",
                        pairs.count
                    )
                    : TroveL10n.f(
                        "vlm.rename.toast.done",
                        fallback: "已按语义模板批量重命名 %lld 项（可按 ⌘Z 撤销）",
                        pairs.count
                    ),
                severity: .success
            )
            return true
        } else {
            appState.showToast(
                outcome.errorMessage ?? TroveL10n.t("batchops.s2.rename.failed", fallback: "批量重命名失败"),
                severity: .error
            )
            return false
        }
    }

    // MARK: - Pipeline 3 Execution: Moodboard -> Art Direction Brief

    @MainActor
    static func generateArtDirectionBrief(
        moodboard: MoodboardDoc?,
        fallbackItemIndices: [UInt32],
        customGoal: String,
        appState: AppState
    ) async throws -> VLMArtDirectionBrief {
        guard let lib = appState.libHandle else {
            throw NSError(domain: "VLMCopilotEngine", code: 301, userInfo: [NSLocalizedDescriptionKey: "当前未打开资源库"])
        }
        let vlm = LocalVLMHub.shared
        vlm.ensureLoaded(for: appState.libraryPath)
        let backend = vlm.backend
        let baseURL = vlm.effectiveEndpoint
        let modelName = vlm.resolvedActiveModelName

        // Gather visual metadata, swatches, typography, PBR materials, VLM records & notes
        var assetIds: [String] = []
        var boardNotes: [String] = []
        var boardFrames: [String] = []
        var swatchHexes: [String] = []
        var seenHex = Set<String>()

        func appendHex(_ raw: String) {
            let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard clean.hasPrefix("#"), clean.count == 7, seenHex.insert(clean).inserted else { return }
            swatchHexes.append(clean)
        }

        if let board = moodboard {
            for node in board.items {
                switch node.kind {
                case .image, .pageExcerpt:
                    if !node.itemId.isEmpty && !assetIds.contains(node.itemId) {
                        assetIds.append(node.itemId)
                    }
                    if !node.note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        boardNotes.append(node.note.trimmingCharacters(in: .whitespacesAndNewlines))
                    }
                case .note:
                    let text = [node.title, node.note]
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: "：")
                    if !text.isEmpty { boardNotes.append(text) }
                case .frame:
                    let t = node.title.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { boardFrames.append(t) }
                case .swatch:
                    appendHex(node.colorHex)
                }
            }
        } else {
            for idx in fallbackItemIndices.prefix(24) {
                if let iid = lib.itemId(itemIdx: idx), !iid.isEmpty, !assetIds.contains(iid) {
                    assetIds.append(iid)
                }
            }
        }

        var itemSummaries: [String] = []
        var fontSummaries: [String] = []
        var materialSummaries: [String] = []
        var sampleImagePaths: [String] = []
        var includedCount = 0

        for iid in assetIds.prefix(24) {
            guard !appState.isItemHiddenInLockedVault(itemId: iid),
                  let idx = appState.itemIndex(forItemId: iid),
                  appState.isAIIndexingAllowed(itemIdx: idx),
                  let brief = lib.itemBrief(itemIdx: idx)
            else { continue }
            includedCount += 1

            let detail = lib.itemDetailDict(itemIdx: idx)
            let domainMeta = TroveLibraryHandle.parseDomainMeta(from: detail)
            if let palettes = detail?["palettes"] as? [[String: Any]] {
                for p in palettes.prefix(3) {
                    if let rgb = p["color"] as? [NSNumber], rgb.count >= 3 {
                        let r = max(0, min(255, rgb[0].intValue))
                        let g = max(0, min(255, rgb[1].intValue))
                        let b = max(0, min(255, rgb[2].intValue))
                        appendHex(String(format: "#%02X%02X%02X", r, g, b))
                    }
                }
            }
            if let fam = domainMeta?.fontFamily, !fam.isEmpty {
                let style = domainMeta?.fontStyleCls ?? domainMeta?.fontSubfamily ?? ""
                fontSummaries.append(style.isEmpty ? fam : "\(fam) (\(style))")
            }
            if let dm = domainMeta, dm.pbrSlotsMask != 0 {
                let slotNames = ["albedo", "normal", "roughness", "metallic", "ao", "height", "emissive", "opacity"]
                let slots = slotNames.enumerated().compactMap { bit, label in
                    (dm.pbrSlotsMask & (1 << bit)) != 0 ? label : nil
                }
                if !slots.isEmpty {
                    materialSummaries.append("\(brief.name): PBR[\(slots.joined(separator: ","))]")
                }
            } else if let matCount = domainMeta?.meshMaterials, matCount > 0 {
                if let tris = domainMeta?.meshTriangles, tris > 0 {
                    materialSummaries.append("\(brief.name): 3D(\(matCount) 材质 / \(tris) 三角面)")
                } else {
                    materialSummaries.append("\(brief.name): 3D(\(matCount) 材质)")
                }
            }

            var line = "- \(brief.name) [.\(brief.ext)]"
            if !brief.tags.isEmpty {
                line += " tags:\(brief.tags.prefix(6).joined(separator: ","))"
            }
            if let vlmRec = vlm.record(for: iid) {
                let attrs = [vlmRec.style, vlmRec.lighting, vlmRec.mood].filter { !$0.isEmpty }.joined(separator: "/")
                line += " | VLM: \(String(vlmRec.caption.prefix(80))) (\(attrs))"
            }
            itemSummaries.append(line)

            if sampleImagePaths.count < 4,
               let p = AICoreMLSupport.preferredLocalAssetPath(
                   primary: lib.thumbPath(itemIdx: idx),
                   fallback: lib.originalPath(itemIdx: idx),
                   skipDataless: true
               )
            {
                sampleImagePaths.append(p)
            }
        }

        guard includedCount > 0 || !boardNotes.isEmpty || !swatchHexes.isEmpty else {
            throw NSError(domain: "VLMCopilotEngine", code: 302, userInfo: [NSLocalizedDescriptionKey: "情绪板或所选素材为空（或均受隐私边界保护），无法生成视觉指导卡"])
        }

        // Compose a compact 2×2 reference sheet image off-main so multimodal VLMs inspect the visual cohesion directly.
        let imageDataURLs: [String] = await Task.detached(priority: .userInitiated) {
            let imgs = sampleImagePaths.compactMap { AICoreMLSupport.loadCGImage(path: $0, maxSide: 384) }
            if let montage = Self.composeContactSheet(
                frames: imgs.enumerated().map { ($0.element, "#\($0.offset + 1)") },
                columns: min(2, max(1, imgs.count)),
                tileSize: CGSize(width: 360, height: 270)
            ), let url = LocalVLMHub.encodeCGImageJPEGDataURL(montage, quality: 0.78) {
                return [url]
            }
            return []
        }.value

        let boardLabel = moodboard?.name ?? TroveL10n.t("vlm.brief.selection_board", fallback: "当前选中素材集")
        let contextText = """
        情绪板名称：\(boardLabel)
        设计目标补充：\(customGoal.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "提炼统一视觉艺术指导" : customGoal)
        分组框架：\(boardFrames.isEmpty ? "无" : boardFrames.joined(separator: "、"))
        关联色板 HEX：\(swatchHexes.isEmpty ? "无" : swatchHexes.prefix(10).joined(separator: ", "))
        关联字体：\(fontSummaries.isEmpty ? "无" : Array(Set(fontSummaries)).prefix(8).joined(separator: ", "))
        关联材质 / 3D：\(materialSummaries.isEmpty ? "无" : materialSummaries.prefix(6).joined(separator: "; "))
        画板便签：\(boardNotes.isEmpty ? "无" : boardNotes.prefix(8).joined(separator: " | "))
        参考素材元数据（\(includedCount) 项）：
        \(itemSummaries.joined(separator: "\n"))
        """

        let systemPrompt = """
        You are a senior Creative Director compiling a structured Art Direction Brief from a local moodboard.
        Return ONLY valid JSON (no markdown fences) with exact keys:
        {
          "title": "Concise Art Direction Brief title in Chinese",
          "conceptSummary": "2-3 concise sentences defining the visual direction",
          "visualKeywords": ["keyword1", "keyword2", "keyword3", "keyword4", "keyword5"],
          "colorRationale": "Palette usage ratio and accent guidance",
          "colorHexes": ["#RRGGBB", ...],
          "lightingAndAtmosphere": "Lighting direction, contrast, and mood guidance",
          "typographyNotes": "Typography hierarchy and font pairing guidance",
          "materialAndTextureNotes": "Surface materials, texture grain, and rendering finish guidance",
          "dos": ["Do 1", "Do 2", "Do 3"],
          "donts": ["Don't 1", "Don't 2"],
          "deliverableNotes": "Practical next-step execution guidance"
        }
        Respond in crisp Simplified Chinese.
        """

        let (_, obj) = try await LocalVLMHub.callLoopbackStructuredJSON(
            systemPrompt: systemPrompt,
            userPrompt: contextText,
            imageDataURLs: imageDataURLs,
            backend: backend,
            baseURL: baseURL,
            modelName: modelName,
            temperature: 0.2,
            maxTokens: 1600,
            timeoutSeconds: 90
        )

        var mergedHexes: [String] = []
        var hexDedup = Set<String>()
        for raw in ((FFIJSON.strArray(obj, "colorHexes", "color_hexes") ?? []) + swatchHexes) {
            let c = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if c.hasPrefix("#"), c.count == 7, hexDedup.insert(c).inserted {
                mergedHexes.append(c)
            }
        }

        return VLMArtDirectionBrief(
            title: FFIJSON.trimmedStr(obj, "title") ?? "\(boardLabel) · Art Direction Brief",
            conceptSummary: FFIJSON.trimmedStr(obj, "conceptSummary", "concept_summary") ?? "",
            visualKeywords: Array((FFIJSON.strArray(obj, "visualKeywords", "visual_keywords") ?? []).prefix(10)),
            colorRationale: FFIJSON.trimmedStr(obj, "colorRationale", "color_rationale") ?? "",
            colorHexes: Array(mergedHexes.prefix(8)),
            lightingAndAtmosphere: FFIJSON.trimmedStr(obj, "lightingAndAtmosphere", "lighting_and_atmosphere") ?? "",
            typographyNotes: FFIJSON.trimmedStr(obj, "typographyNotes", "typography_notes") ?? "",
            materialAndTextureNotes: FFIJSON.trimmedStr(obj, "materialAndTextureNotes", "material_and_texture_notes") ?? "",
            dos: Array((FFIJSON.strArray(obj, "dos") ?? []).prefix(6)),
            donts: Array((FFIJSON.strArray(obj, "donts") ?? []).prefix(6)),
            deliverableNotes: FFIJSON.trimmedStr(obj, "deliverableNotes", "deliverable_notes") ?? "",
            sourceSummary: "基于「\(boardLabel)」（\(includedCount) 项素材 · \(swatchHexes.count) 组色卡 · 本机 \(backend.shortLabel)/\(modelName)）生成"
        )
    }

    // MARK: - Pipeline 4 Execution: Long Video Contact Sheet / PDF Outline / Transcript Summary

    @MainActor
    static func generateMediaSummary(
        itemIdx: UInt32,
        mode: VLMMediaSummarySourceMode,
        appState: AppState
    ) async throws -> (result: VLMMediaSummaryResult, contactSheetPreview: NSImage?) {
        guard let lib = appState.libHandle,
              let brief = lib.itemBrief(itemIdx: itemIdx),
              !brief.id.isEmpty
        else {
            throw NSError(domain: "VLMCopilotEngine", code: 401, userInfo: [NSLocalizedDescriptionKey: "未找到目标素材"])
        }
        guard !appState.isItemHiddenInLockedVault(itemIdx: itemIdx),
              appState.isAIIndexingAllowed(itemIdx: itemIdx)
        else {
            throw NSError(domain: "VLMCopilotEngine", code: 402, userInfo: [NSLocalizedDescriptionKey: "该素材受隐私边界保护，无法生成摘要"])
        }

        let vlm = LocalVLMHub.shared
        let backend = vlm.backend
        let baseURL = vlm.effectiveEndpoint
        let modelName = vlm.resolvedActiveModelName
        let extLower = AICoreMLSupport.normalizedExtension(brief.ext)
        let origPath = lib.originalPath(itemIdx: itemIdx)
        let thumbPath = lib.thumbPath(itemIdx: itemIdx)
        let libPath = appState.libraryPath
        let libKey = libPath.isEmpty ? nil : TrovePaths.libraryKey(for: URL(fileURLWithPath: libPath))

        let resolvedMode: VLMMediaSummarySourceMode = {
            if mode != .auto { return mode }
            if AICoreMLSupport.isPDFExtension(extLower) { return .pdfOutline }
            if AICoreMLSupport.isVideoExtension(extLower) { return .videoContactSheet }
            if TroveFormat.audioExts.contains(extLower) { return .transcript }
            return .transcript
        }()

        // Load cached/SQLite transcript text if available for video/audio
        let transcriptText: String = await Task.detached(priority: .userInitiated) {
            if let sqlDict = lib.workflowGet(section: "asset_text:\(brief.id)"),
               FFIJSON.isSuccess(sqlDict)
            {
                let d = FFIJSON.unwrapData(sqlDict)
                if let chunks = FFIJSON.dictArray(d, "chunks", "items"), !chunks.isEmpty {
                    let lines: [String] = chunks.prefix(120).compactMap { row in
                        guard let txt = FFIJSON.trimmedStr(row, "text") else { return nil }
                        if let ts = FFIJSON.double(row, "tsStartSec", "ts_start_sec") {
                            return "[\(Self.formatTimestamp(ts))] \(txt)"
                        }
                        return txt
                    }
                    if !lines.isEmpty { return lines.joined(separator: "\n") }
                }
            }
            if let origPath,
               let cached = AudioIntelligence.loadCachedAnalysis(assetId: brief.id, filePath: origPath, libraryKey: libKey),
               !cached.segments.isEmpty
            {
                return cached.segments.prefix(120).map { "[\(Self.formatTimestamp($0.startSec))] \($0.text)" }.joined(separator: "\n")
            }
            return ""
        }.value

        var userPayloadParts: [String] = ["素材标题：\(brief.name) (.\(brief.ext))"]
        var imageDataURLs: [String] = []
        var previewCG: CGImage? = nil
        var sourceMetaSummary = ""

        switch resolvedMode {
        case .videoContactSheet, .auto:
            guard let origPath, !origPath.isEmpty, !ICloudPlatformService.isDataless(path: origPath) else {
                throw NSError(domain: "VLMCopilotEngine", code: 403, userInfo: [NSLocalizedDescriptionKey: "原视频文件缺失或仅存于云端，无法抽取关键帧拼图"])
            }
            let kfFrames = try await SemanticSearchEngine.extractShotCutKeyframeImages(
                videoPath: origPath,
                targetCount: 9,
                maxDimension: 384
            )
            guard !kfFrames.isEmpty else {
                throw NSError(domain: "VLMCopilotEngine", code: 404, userInfo: [NSLocalizedDescriptionKey: "无法从该视频解码关键帧"])
            }
            let labeled = kfFrames.map { (image: $0.image, label: Self.formatTimestamp($0.timestampSeconds)) }
            let sheet = await Task.detached(priority: .userInitiated) {
                Self.composeContactSheet(frames: labeled, columns: 3, tileSize: CGSize(width: 320, height: 180))
            }.value
            if let sheet {
                previewCG = sheet
                if let url = LocalVLMHub.encodeCGImageJPEGDataURL(sheet, quality: 0.78) {
                    imageDataURLs.append(url)
                }
            }
            let tsList = kfFrames.map { Self.formatTimestamp($0.timestampSeconds) }.joined(separator: ", ")
            userPayloadParts.append("3×3 关键帧时间点：\(tsList)")
            if !transcriptText.isEmpty {
                userPayloadParts.append("时间码语音转写摘录：\n\(String(transcriptText.prefix(2400)))")
            }
            sourceMetaSummary = "视频 \(kfFrames.count) 帧切点拼图" + (transcriptText.isEmpty ? "" : " + 语音转写")

        case .pdfOutline:
            guard let origPath, !origPath.isEmpty, !ICloudPlatformService.isDataless(path: origPath) else {
                throw NSError(domain: "VLMCopilotEngine", code: 405, userInfo: [NSLocalizedDescriptionKey: "PDF 原文件缺失或仅存于云端"])
            }
            let pdfInfo = await Task.detached(priority: .userInitiated) { () -> (pages: Int, outline: [String], text: String, cover: CGImage?) in
                let url = URL(fileURLWithPath: origPath)
                guard let doc = PDFDocument(url: url) else { return (0, [], "", nil) }
                let outlineLines = Self.extractPDFOutlineLines(doc: doc, limit: 40)
                let text = AICoreMLSupport.extractPDFText(url: url, maxPages: 20) ?? ""
                let cover = AICoreMLSupport.renderPDFPage(url: url, pageIndex: 0, maxDimension: 768)
                return (doc.pageCount, outlineLines, text, cover)
            }.value
            guard pdfInfo.pages > 0 else {
                throw NSError(domain: "VLMCopilotEngine", code: 406, userInfo: [NSLocalizedDescriptionKey: "无法读取该 PDF 文档"])
            }
            if let cover = pdfInfo.cover {
                previewCG = cover
                if let url = LocalVLMHub.encodeCGImageJPEGDataURL(cover, quality: 0.78) {
                    imageDataURLs.append(url)
                }
            }
            userPayloadParts.append("PDF 总页数：\(pdfInfo.pages)")
            if !pdfInfo.outline.isEmpty {
                userPayloadParts.append("PDF 目录大纲：\n\(pdfInfo.outline.joined(separator: "\n"))")
            }
            if !pdfInfo.text.isEmpty {
                userPayloadParts.append("正文摘录：\n\(String(pdfInfo.text.prefix(3200)))")
            }
            sourceMetaSummary = "PDF 共 \(pdfInfo.pages) 页 · \(pdfInfo.outline.count) 条目录"

        case .transcript:
            let effectiveText: String
            if !transcriptText.isEmpty {
                effectiveText = transcriptText
            } else if let ocr = appState.extendedMeta.ocrCache[brief.id], !ocr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                effectiveText = ocr
            } else {
                throw NSError(
                    domain: "VLMCopilotEngine",
                    code: 407,
                    userInfo: [NSLocalizedDescriptionKey: "当前素材尚无语音转写稿或 OCR 文本，请先执行语音转写后再生成摘要"]
                )
            }
            if let thumbPath, let dataURL = LocalVLMHub.encodeImageFileJPEGDataURL(path: thumbPath, maxSide: 512) {
                imageDataURLs.append(dataURL)
            }
            userPayloadParts.append("时间码转写 / 文本内容：\n\(String(effectiveText.prefix(3600)))")
            sourceMetaSummary = "时间码转写稿（\(effectiveText.count) 字符）"
        }

        let systemPrompt = """
        You summarize a long creative media asset (video contact sheet, PDF document outline/text, or time-coded speech transcript) for an offline DAM catalog.
        Return ONLY valid JSON (no markdown fences) with exact keys:
        {
          "caption": "2-3 concise Chinese sentences summarizing the asset",
          "style": "visual/document style (short phrase)",
          "lighting": "lighting or tonal character (short phrase, optional)",
          "mood": "atmosphere or editorial tone (short phrase)",
          "shadow_tags": ["tag1", "tag2", "tag3", "tag4", "tag5"],
          "key_chapters": [{"marker": "00:15 or P.3", "headline": "chapter headline", "detail": "1 sentence detail"}],
          "takeaways": ["Key takeaway 1", "Key takeaway 2", "Key takeaway 3"]
        }
        """

        let (_, obj) = try await LocalVLMHub.callLoopbackStructuredJSON(
            systemPrompt: systemPrompt,
            userPrompt: userPayloadParts.joined(separator: "\n\n"),
            imageDataURLs: imageDataURLs,
            backend: backend,
            baseURL: baseURL,
            modelName: modelName,
            temperature: 0.15,
            maxTokens: 1400,
            timeoutSeconds: 90
        )

        let rawChapters = FFIJSON.dictArray(obj, "key_chapters", "keyChapters", "chapters") ?? []
        let chapters: [VLMMediaChapter] = rawChapters.prefix(12).compactMap { row in
            let headline = FFIJSON.trimmedStr(row, "headline", "title") ?? ""
            guard !headline.isEmpty else { return nil }
            let marker = FFIJSON.trimmedStr(row, "marker", "timestamp", "timestamp_or_page", "page") ?? "•"
            let detail = FFIJSON.trimmedStr(row, "detail", "summary") ?? ""
            return VLMMediaChapter(marker: marker, headline: headline, detail: detail)
        }

        let result = VLMMediaSummaryResult(
            itemId: brief.id,
            itemName: brief.name,
            modeUsed: resolvedMode,
            caption: FFIJSON.trimmedStr(obj, "caption", "summary") ?? "",
            style: FFIJSON.trimmedStr(obj, "style") ?? "",
            lighting: FFIJSON.trimmedStr(obj, "lighting") ?? "",
            mood: FFIJSON.trimmedStr(obj, "mood") ?? "",
            shadowTags: Array((FFIJSON.strArray(obj, "shadow_tags", "shadowTags", "tags") ?? []).prefix(10)),
            chapters: chapters,
            takeaways: Array((FFIJSON.strArray(obj, "takeaways", "highlights") ?? []).prefix(6)),
            modelId: "\(backend.rawValue):\(modelName)",
            sourceMetaSummary: sourceMetaSummary
        )
        let previewNSImage = previewCG.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
        return (result, previewNSImage)
    }

    @MainActor
    static func persistMediaSummaryToEnrichment(_ summary: VLMMediaSummaryResult, appState: AppState) {
        let richCaption: String = {
            if summary.chapters.isEmpty { return summary.caption }
            let chapterBullets = summary.chapters.prefix(4).map { "[\($0.marker)] \($0.headline)" }.joined(separator: "；")
            return summary.caption.isEmpty ? chapterBullets : "\(summary.caption)（要点：\(chapterBullets)）"
        }()
        _ = LocalVLMHub.shared.saveCopilotSummaryEnrichment(
            itemId: summary.itemId,
            caption: richCaption,
            style: summary.style,
            lighting: summary.lighting,
            mood: summary.mood,
            shadowTags: summary.shadowTags,
            modelId: summary.modelId,
            appState: appState
        )
        appState.showToast(
            TroveL10n.f("vlm.summary.toast.saved", fallback: "已将「%@」摘要写入 asset_ai_enrichment 与全文索引", summary.itemName),
            severity: .success
        )
    }

    // MARK: - CoreGraphics Contact Sheet & PDF Outline Helpers

    nonisolated static func composeContactSheet(
        frames: [(image: CGImage, label: String)],
        columns: Int,
        tileSize: CGSize
    ) -> CGImage? {
        guard !frames.isEmpty else { return nil }
        let cols = max(1, min(columns, frames.count))
        let rows = (frames.count + cols - 1) / cols
        let pad: CGFloat = 8
        let tileW = max(120, tileSize.width)
        let tileH = max(90, tileSize.height)
        let canvasW = Int(CGFloat(cols) * tileW + CGFloat(cols + 1) * pad)
        let canvasH = Int(CGFloat(rows) * tileH + CGFloat(rows + 1) * pad)

        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: canvasW,
            height: canvasH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }

        ctx.setFillColor(CGColor(red: 0.11, green: 0.11, blue: 0.12, alpha: 1.0))
        ctx.fill(CGRect(x: 0, y: 0, width: canvasW, height: canvasH))
        ctx.interpolationQuality = .high

        for (i, frame) in frames.enumerated() {
            let col = i % cols
            let row = i / cols
            let x = pad + CGFloat(col) * (tileW + pad)
            // CoreGraphics origin is bottom-left; flip row so tile 0 sits top-left.
            let y = CGFloat(canvasH) - pad - CGFloat(row + 1) * tileH - CGFloat(row) * pad
            let tileRect = CGRect(x: x, y: y, width: tileW, height: tileH)

            ctx.setFillColor(CGColor(red: 0.16, green: 0.16, blue: 0.18, alpha: 1.0))
            ctx.fill(tileRect)

            let iw = max(1.0, CGFloat(frame.image.width))
            let ih = max(1.0, CGFloat(frame.image.height))
            let scale = min(tileW / iw, tileH / ih)
            let dw = iw * scale
            let dh = ih * scale
            let drawRect = CGRect(
                x: tileRect.minX + (tileW - dw) * 0.5,
                y: tileRect.minY + (tileH - dh) * 0.5,
                width: dw,
                height: dh
            )
            ctx.draw(frame.image, in: drawRect)

            // Draw subtle dark pill with timestamp/index badge at bottom-left of tile
            if !frame.label.isEmpty {
                let badgeRect = CGRect(x: tileRect.minX + 6, y: tileRect.minY + 6, width: 64, height: 18)
                let pillPath = CGPath(roundedRect: badgeRect, cornerWidth: 4, cornerHeight: 4, transform: nil)
                ctx.addPath(pillPath)
                ctx.setFillColor(CGColor(red: 0.0, green: 0.0, blue: 0.0, alpha: 0.72))
                ctx.fillPath()

                let attrs: [NSAttributedString.Key: Any] = [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .semibold),
                    .foregroundColor: NSColor(calibratedWhite: 0.96, alpha: 1.0),
                ]
                let attrStr = NSAttributedString(string: frame.label, attributes: attrs)
                let line = CTLineCreateWithAttributedString(attrStr)
                ctx.saveGState()
                ctx.textMatrix = .identity
                ctx.textPosition = CGPoint(x: badgeRect.minX + 6, y: badgeRect.minY + 4)
                CTLineDraw(line, ctx)
                ctx.restoreGState()
            }
        }
        return ctx.makeImage()
    }

    nonisolated private static func extractPDFOutlineLines(doc: PDFDocument, limit: Int) -> [String] {
        guard let root = doc.outlineRoot else { return [] }
        var out: [String] = []
        func walk(_ node: PDFOutline, depth: Int) {
            guard out.count < limit else { return }
            for i in 0..<node.numberOfChildren {
                guard out.count < limit, let child = node.child(at: i) else { break }
                let label = (child.label ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty {
                    let indent = String(repeating: "  ", count: min(depth, 3))
                    let pageStr: String = {
                        if let page = child.destination?.page {
                            let idx = doc.index(for: page)
                            if idx >= 0 { return " (P.\(idx + 1))" }
                        }
                        return ""
                    }()
                    out.append("\(indent)- \(label)\(pageStr)")
                }
                walk(child, depth: depth + 1)
            }
        }
        walk(root, depth: 0)
        return out
    }

    nonisolated static func formatTimestamp(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded()))
        let hrs = clamped / 3600
        let mins = (clamped % 3600) / 60
        let secs = clamped % 60
        if hrs > 0 {
            return String(format: "%d:%02d:%02d", hrs, mins, secs)
        }
        return String(format: "%02d:%02d", mins, secs)
    }

    nonisolated private static func stringifyLoose(_ val: Any?) -> String {
        if let s = val as? String { return s }
        if let b = val as? Bool { return b ? "true" : "false" }
        if let n = val as? NSNumber { return n.stringValue }
        return ""
    }

    nonisolated private static func extractNumbers(from val: Any?) -> [Double] {
        if let n = val as? NSNumber, !(val is Bool) { return [n.doubleValue] }
        if let s = val as? String, let d = Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) { return [d] }
        if let arr = val as? [Any] {
            return arr.compactMap { elem -> Double? in
                if elem is Bool { return nil }
                if let n = elem as? NSNumber { return n.doubleValue }
                if let s = elem as? String { return Double(s.trimmingCharacters(in: .whitespacesAndNewlines)) }
                return nil
            }
        }
        return []
    }
}
