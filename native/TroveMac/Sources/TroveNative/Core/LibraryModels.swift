import Foundation
import SwiftUI

enum SearchMode: String, CaseIterable {
    case keyword
    case semantic
}

enum WallLayoutMode: UInt8, CaseIterable, Identifiable, Hashable {
    case masonry = 0
    case grid = 1
    case justified = 2
    case list = 3

    var id: UInt8 { rawValue }

    var label: String {
        switch self {
        case .masonry: return TroveL10n.t("model.layout.masonry", fallback: "瀑布流")
        case .grid: return TroveL10n.t("model.layout.grid", fallback: "网格")
        case .justified: return TroveL10n.t("model.layout.justified", fallback: "等高")
        case .list: return TroveL10n.t("model.layout.list", fallback: "列表")
        }
    }

    var sfSymbol: String {
        switch self {
        case .masonry: return "rectangle.3.group"
        case .grid: return "square.grid.2x2"
        case .justified: return "rectangle.split.2x2"
        case .list: return "list.bullet"
        }
    }
}

enum SortField: String, CaseIterable, Identifiable {
    case btime
    case mtime
    case name
    case star
    case size
    case px
    case ext
    case duration
    case color
    case random
    case relevance

    var id: String { rawValue }

    var label: String {
        switch self {
        case .btime: return TroveL10n.t("model.sort.btime", fallback: "导入时间")
        case .mtime: return TroveL10n.t("model.sort.mtime", fallback: "修改时间")
        case .name: return TroveL10n.t("model.sort.name", fallback: "名称")
        case .star: return TroveL10n.t("model.sort.star", fallback: "评分")
        case .size: return TroveL10n.t("model.sort.size", fallback: "文件大小")
        case .px: return TroveL10n.t("model.sort.px", fallback: "分辨率")
        case .ext: return TroveL10n.t("model.sort.ext", fallback: "格式类型")
        case .duration: return TroveL10n.t("model.sort.duration", fallback: "时长")
        case .color: return TroveL10n.t("model.sort.color", fallback: "色彩 (OKLCH)")
        case .random: return TroveL10n.t("model.sort.random", fallback: "随机漫游")
        case .relevance: return TroveL10n.t("model.sort.relevance", fallback: "语义相关度")
        }
    }

    static var standardCases: [SortField] {
        allCases.filter { $0 != .relevance }
    }
}

enum SortDirection: String, CaseIterable {
    case desc
    case asc

    var label: String {
        self == .desc
            ? TroveL10n.t("model.sort.desc", fallback: "降序")
            : TroveL10n.t("model.sort.asc", fallback: "升序")
    }

    var sfSymbol: String {
        self == .desc ? "arrow.down" : "arrow.up"
    }
}

enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return TroveL10n.t("model.appearance.system", fallback: "跟随系统")
        case .light: return TroveL10n.t("model.appearance.light", fallback: "浅色")
        case .dark: return TroveL10n.t("model.appearance.dark", fallback: "深色")
        }
    }
}

enum GridFitMode: String, CaseIterable, Identifiable {
    case fit
    case fill

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fit: return TroveL10n.t("model.grid_fit.fit", fallback: "完整显示")
        case .fill: return TroveL10n.t("model.grid_fit.fill", fallback: "铺满裁切")
        }
    }
}

enum MediaKind: UInt8 {
    case image = 0
    case video = 1
    case audio = 2
    case doc = 3
    case font = 4
    case design = 5
    case raw = 6
    case other = 7
    case model3d = 8

    var label: String {
        switch self {
        case .image: return TroveL10n.t("model.media.image", fallback: "图片")
        case .video: return TroveL10n.t("model.media.video", fallback: "视频")
        case .audio: return TroveL10n.t("model.media.audio", fallback: "音频")
        case .doc: return TroveL10n.t("model.media.doc", fallback: "文档")
        case .font: return TroveL10n.t("model.media.font", fallback: "字体")
        case .design: return TroveL10n.t("model.media.design", fallback: "设计")
        case .raw: return "RAW"
        case .other: return TroveL10n.t("model.media.other", fallback: "其他")
        case .model3d: return "3D"
        }
    }

    var sfSymbol: String {
        switch self {
        case .image: return "photo"
        case .video: return "film"
        case .audio: return "waveform"
        case .doc: return "doc.text"
        case .font: return "textformat"
        case .design: return "paintbrush"
        case .raw: return "camera.aperture"
        case .other: return "doc"
        case .model3d: return "cube.transparent"
        }
    }
}

enum SidebarScope: Hashable {
    case all
    case inbox
    case unfiled
    case untagged
    case missing
    case cloudOnly
    case trash
    case triagePick
    case triageReject
    case stacks
    case people
    case moodboards
    case folder(String)
    case smartFolder(String)
    case tag(String)
    case person(String)
    case format(String)
    case ext(String)
    case domain(AssetDomain)

    /// Scopes that render a dedicated full-stage view (`PeopleView` / `MoodboardCanvasView`)
    /// rather than the Metal / List / Audio asset wall.
    var isNonWallScope: Bool {
        switch self {
        case .people, .moodboards:
            return true
        default:
            return false
        }
    }
}

/// Persistent People overview browse state retained across `.people` ↔ `.person(...)` drill-downs
/// and reset whenever the active library changes or closes.
struct PeopleBrowseState: Equatable {
    var activeTab: PeopleFilterTab = .all
    var filterText: String = ""
    var sortMode: PeopleSortMode = .count
    var expandSingletons: Bool = false

    mutating func reset() {
        activeTab = .all
        filterText = ""
        sortMode = .count
        expandSingletons = false
    }
}

enum ShapeFilter: String, CaseIterable, Identifiable {
    case landscape = "landscape"
    case portrait = "portrait"
    case square = "square"
    case panoLandscape = "panoramic-landscape"
    case panoPortrait = "panoramic-portrait"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .landscape: return TroveL10n.t("model.shape.landscape", fallback: "横图")
        case .portrait: return TroveL10n.t("model.shape.portrait", fallback: "竖图")
        case .square: return TroveL10n.t("model.shape.square", fallback: "方图")
        case .panoLandscape: return TroveL10n.t("model.shape.pano_land", fallback: "全景横")
        case .panoPortrait: return TroveL10n.t("model.shape.pano_port", fallback: "全景竖")
        }
    }
}

struct PaletteFilterPreset: Identifiable, Hashable {
    let id: String
    let labelKey: String
    let fallbackLabel: String
    let hex: String
    let color: Color
    let isGrayscale: Bool

    var label: String {
        TroveL10n.t(labelKey, fallback: fallbackLabel)
    }

    static let presets: [PaletteFilterPreset] = [
        .init(id: "red", labelKey: "model.color.red", fallbackLabel: "红", hex: "#FF3B30", color: Color(red: 1.0, green: 0.23, blue: 0.19), isGrayscale: false),
        .init(id: "orange", labelKey: "model.color.orange", fallbackLabel: "橙", hex: "#FF9500", color: Color(red: 1.0, green: 0.58, blue: 0.0), isGrayscale: false),
        .init(id: "yellow", labelKey: "model.color.yellow", fallbackLabel: "黄", hex: "#FFCC00", color: Color(red: 1.0, green: 0.80, blue: 0.0), isGrayscale: false),
        .init(id: "green", labelKey: "model.color.green", fallbackLabel: "绿", hex: "#34C759", color: Color(red: 0.20, green: 0.78, blue: 0.35), isGrayscale: false),
        .init(id: "cyan", labelKey: "model.color.cyan", fallbackLabel: "青", hex: "#32ADE6", color: Color(red: 0.20, green: 0.68, blue: 0.90), isGrayscale: false),
        .init(id: "blue", labelKey: "model.color.blue", fallbackLabel: "蓝", hex: "#007AFF", color: Color(red: 0.0, green: 0.48, blue: 1.0), isGrayscale: false),
        .init(id: "purple", labelKey: "model.color.purple", fallbackLabel: "紫", hex: "#AF52DE", color: Color(red: 0.69, green: 0.32, blue: 0.87), isGrayscale: false),
        .init(id: "pink", labelKey: "model.color.pink", fallbackLabel: "粉", hex: "#FF2D55", color: Color(red: 1.0, green: 0.18, blue: 0.33), isGrayscale: false),
        .init(id: "gray", labelKey: "model.color.gray", fallbackLabel: "黑白灰", hex: "grayscale", color: Color(white: 0.55), isGrayscale: true),
    ]
}

enum ResolutionFilter: String, CaseIterable, Identifiable {
    case uhd = "uhd"
    case hd = "hd"
    case small = "small"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .uhd: return "4K+"
        case .hd: return "HD+"
        case .small: return TroveL10n.t("model.res.small", fallback: "小图 (<1280)")
        }
    }
}

enum DateRangeFilter: String, CaseIterable, Identifiable {
    case today = "today"
    case week7 = "week7"
    case month30 = "month30"
    case year = "year"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .today: return TroveL10n.t("model.date.today", fallback: "今天")
        case .week7: return TroveL10n.t("model.date.week7", fallback: "近 7 天")
        case .month30: return TroveL10n.t("model.date.month30", fallback: "近 30 天")
        case .year: return TroveL10n.t("model.date.year", fallback: "今年")
        }
    }

    var withinDays: Int {
        switch self {
        case .today: return 1
        case .week7: return 7
        case .month30: return 30
        case .year:
            let cal = Calendar.current
            let dayOfYear = cal.ordinality(of: .day, in: .year, for: Date()) ?? 365
            return max(1, dayOfYear)
        }
    }
}

enum TagFilterMatchMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case and = "AND"
    case or = "OR"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .and: return TroveL10n.t("model.tag_match.and", fallback: "同时满足 (AND)")
        case .or: return TroveL10n.t("model.tag_match.or", fallback: "任一满足 (OR)")
        }
    }
}

struct ActiveFilters: Equatable {
    /// nil = off, 0 = exact unrated, 1...5 = >= N stars
    var minRating: Int? = nil
    var exactRating: Int? = nil
    var formatKey: String? = nil
    var colorHex: String? = nil
    var shape: ShapeFilter? = nil
    var resolution: ResolutionFilter? = nil
    var dateRange: DateRangeFilter? = nil

    var excludedTags: [String] = []
    var excludedExts: [String] = []
    var excludedShapes: [ShapeFilter] = []
    var person: String? = nil
    var triageFilter: TriageFlag? = nil

    // v0.8.0 Advanced Filter Drawer dimensions
    var cameraFilter: String = ""
    var lensFilter: String = ""
    var minISO: Int? = nil
    var maxISO: Int? = nil
    var maxAperture: Double? = nil
    var aiGenerator: String = ""
    var aiModel: String = ""
    var aiLora: String = ""
    var hasAIPromptOnly: Bool = false
    var minDurationSec: Double? = nil
    var maxDurationSec: Double? = nil
    var customDateFrom: Date? = nil
    var customDateTo: Date? = nil
    var requiredTags: [String] = []
    var tagMatchMode: TagFilterMatchMode = .and

    // v0.9.0 Multi-modal Taxonomy Filters
    var domain: AssetDomain? = nil
    var representation: AssetRepresentation? = nil
    var requiredTraits: [String] = []

    var hasAdvancedFilters: Bool {
        !cameraFilter.trimmingCharacters(in: .whitespaces).isEmpty
            || !lensFilter.trimmingCharacters(in: .whitespaces).isEmpty
            || minISO != nil || maxISO != nil || maxAperture != nil
            || !aiGenerator.trimmingCharacters(in: .whitespaces).isEmpty
            || !aiModel.trimmingCharacters(in: .whitespaces).isEmpty
            || !aiLora.trimmingCharacters(in: .whitespaces).isEmpty
            || hasAIPromptOnly
            || minDurationSec != nil || maxDurationSec != nil
            || customDateFrom != nil || customDateTo != nil
            || !requiredTags.isEmpty
            || !requiredTraits.isEmpty
            || representation != nil
    }

    var advancedFilterCount: Int {
        var c = 0
        if !cameraFilter.trimmingCharacters(in: .whitespaces).isEmpty { c += 1 }
        if !lensFilter.trimmingCharacters(in: .whitespaces).isEmpty { c += 1 }
        if minISO != nil || maxISO != nil { c += 1 }
        if maxAperture != nil { c += 1 }
        if !aiGenerator.trimmingCharacters(in: .whitespaces).isEmpty { c += 1 }
        if !aiModel.trimmingCharacters(in: .whitespaces).isEmpty { c += 1 }
        if !aiLora.trimmingCharacters(in: .whitespaces).isEmpty { c += 1 }
        if hasAIPromptOnly { c += 1 }
        if minDurationSec != nil || maxDurationSec != nil { c += 1 }
        if customDateFrom != nil || customDateTo != nil { c += 1 }
        if !requiredTags.isEmpty { c += 1 }
        if !requiredTraits.isEmpty { c += requiredTraits.count }
        if representation != nil { c += 1 }
        return c
    }

    var isActive: Bool {
        minRating != nil || exactRating != nil || formatKey != nil || domain != nil || colorHex != nil
            || shape != nil || resolution != nil || dateRange != nil
            || !excludedTags.isEmpty || !excludedExts.isEmpty
            || !excludedShapes.isEmpty
            || person != nil || triageFilter != nil
            || hasAdvancedFilters
    }

    var activeCount: Int {
        var c = 0
        if minRating != nil || exactRating != nil { c += 1 }
        if formatKey != nil { c += 1 }
        if domain != nil { c += 1 }
        if colorHex != nil { c += 1 }
        if shape != nil { c += 1 }
        if resolution != nil { c += 1 }
        if dateRange != nil { c += 1 }
        c += excludedTags.count + excludedExts.count + excludedShapes.count
        if person != nil { c += 1 }
        if triageFilter != nil { c += 1 }
        c += advancedFilterCount
        return c
    }

    mutating func clear() {
        minRating = nil
        exactRating = nil
        formatKey = nil
        domain = nil
        representation = nil
        requiredTraits.removeAll()
        colorHex = nil
        shape = nil
        resolution = nil
        dateRange = nil
        excludedTags.removeAll()
        excludedExts.removeAll()
        excludedShapes.removeAll()
        person = nil
        triageFilter = nil
        cameraFilter = ""
        lensFilter = ""
        minISO = nil
        maxISO = nil
        maxAperture = nil
        aiGenerator = ""
        aiModel = ""
        aiLora = ""
        hasAIPromptOnly = false
        minDurationSec = nil
        maxDurationSec = nil
        customDateFrom = nil
        customDateTo = nil
        requiredTags.removeAll()
        tagMatchMode = .and
    }

    private static func quoteToken(_ raw: String) -> String {
        let sanitized = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "\"", with: "")
        let needsQuote = sanitized.contains { $0.isWhitespace || $0 == "(" || $0 == ")" }
        return needsQuote ? "\"\(sanitized)\"" : sanitized
    }

    func buildExtraQueryTokens() -> String {
        var parts: [String] = []
        if let dom = domain, dom != .unknown {
            parts.append("domain:\(dom.wireKey)")
        }
        if let rep = representation {
            parts.append("rep:\(rep.wireKey)")
        }
        for tr in requiredTraits where !tr.isEmpty {
            parts.append("trait:\(Self.quoteToken(tr))")
        }
        for t in excludedTags where !t.isEmpty {
            parts.append("tag!=\(Self.quoteToken(t))")
        }
        for e in excludedExts where !e.isEmpty {
            parts.append("ext!=\(e)")
        }
        if let p = person, !p.isEmpty {
            parts.append("person:\(Self.quoteToken(p))")
        }
        let cam = cameraFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cam.isEmpty {
            parts.append("camera:\(Self.quoteToken(cam))")
        }
        let gen = aiGenerator.trimmingCharacters(in: .whitespacesAndNewlines)
        if !gen.isEmpty {
            parts.append("generator:\(Self.quoteToken(gen))")
        }
        let mdl = aiModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mdl.isEmpty {
            parts.append("model:\(Self.quoteToken(mdl))")
        }
        let lora = aiLora.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lora.isEmpty {
            parts.append("prompt:\(Self.quoteToken(lora))")
        }
        return parts.joined(separator: " ")
    }

    func buildConditionsJSON(extraSmartFolderConditions: [[String: Any]]? = nil) -> String? {
        var groups: [[String: Any]] = extraSmartFolderConditions ?? []
        var rules: [[String: Any]] = []

        if let exact = exactRating {
            rules.append([
                "property": "rating",
                "method": "equal",
                "value": exact == 0 ? "none" : "\(exact)",
            ])
        } else if let minR = minRating {
            if minR == 0 {
                rules.append([
                    "property": "rating",
                    "method": "equal",
                    "value": "none",
                ])
            } else {
                rules.append([
                    "property": "rating",
                    "method": "contain",
                    "value": "\(minR)",
                ])
            }
        }

        if let fmt = formatKey {
            let val = fmt == "doc" ? "office" : fmt
            rules.append([
                "property": "type",
                "method": "equal",
                "value": val,
            ])
        }

        if let hex = colorHex {
            if hex == "grayscale" {
                rules.append([
                    "property": "color",
                    "method": "grayscale",
                ])
            } else {
                rules.append([
                    "property": "color",
                    "method": "similar",
                    "value": hex,
                ])
            }
        }

        if let sh = shape {
            rules.append([
                "property": "shape",
                "method": "equal",
                "value": sh.rawValue,
            ])
        }

        if let res = resolution {
            switch res {
            case .uhd:
                groups.append([
                    "match": "OR",
                    "rules": [
                        ["property": "width", "method": ">=", "value": [3840, 0]],
                        ["property": "height", "method": ">=", "value": [2160, 0]],
                    ],
                ])
            case .hd:
                groups.append([
                    "match": "OR",
                    "rules": [
                        ["property": "width", "method": ">=", "value": [1920, 0]],
                        ["property": "height", "method": ">=", "value": [1080, 0]],
                    ],
                ])
            case .small:
                rules.append(["property": "width", "method": ">", "value": [0, 0]])
                rules.append(["property": "width", "method": "<", "value": [1280, 0]])
                rules.append(["property": "height", "method": "<", "value": [1280, 0]])
            }
        }

        if let dr = dateRange {
            rules.append([
                "property": "btime",
                "method": "within",
                "value": [dr.withinDays],
            ])
        }

        if let from = customDateFrom, let to = customDateTo {
            let lo = min(from.timeIntervalSince1970, to.timeIntervalSince1970) * 1000.0
            let hi = (max(from.timeIntervalSince1970, to.timeIntervalSince1970) + 86_399.0) * 1000.0
            rules.append([
                "property": "btime",
                "method": "between",
                "value": [Int64(lo), Int64(hi)],
            ])
        } else if let from = customDateFrom {
            rules.append([
                "property": "btime",
                "method": "after",
                "value": [Int64(from.timeIntervalSince1970 * 1000.0), 0],
            ])
        } else if let to = customDateTo {
            rules.append([
                "property": "btime",
                "method": "before",
                "value": [Int64((to.timeIntervalSince1970 + 86_399.0) * 1000.0), 0],
            ])
        }

        if let minI = minISO, let maxI = maxISO {
            rules.append(["property": "iso", "method": "between", "value": [min(minI, maxI), max(minI, maxI)]])
        } else if let minI = minISO {
            rules.append(["property": "iso", "method": ">=", "value": [minI, 0]])
        } else if let maxI = maxISO {
            rules.append(["property": "iso", "method": "<=", "value": [maxI, 0]])
        }

        if let maxAp = maxAperture, maxAp > 0 {
            rules.append(["property": "aperture", "method": "<=", "value": [maxAp, 0]])
        }

        if let minD = minDurationSec, let maxD = maxDurationSec {
            rules.append(["property": "duration", "method": "between", "value": [min(minD, maxD), max(minD, maxD)], "unit": "s"])
        } else if let minD = minDurationSec, minD > 0 {
            rules.append(["property": "duration", "method": ">=", "value": [minD, 0], "unit": "s"])
        } else if let maxD = maxDurationSec, maxD > 0 {
            rules.append(["property": "duration", "method": "<=", "value": [maxD, 0], "unit": "s"])
        }

        let cleanReqTags = requiredTags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !cleanReqTags.isEmpty {
            rules.append([
                "property": "tags",
                "method": tagMatchMode == .and ? "intersection" : "union",
                "value": cleanReqTags,
            ])
        }

        for exShape in excludedShapes {
            rules.append([
                "property": "shape",
                "method": "unequal",
                "value": exShape.rawValue,
            ])
        }

        if !rules.isEmpty {
            groups.append(["match": "AND", "rules": rules])
        }
        guard !groups.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: groups),
              let str = String(data: data, encoding: .utf8)
        else { return nil }
        return str
    }
}

struct FlatFolderItem: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let depth: Int
    let count: Int
    let own: Int
    let source: String
    let fsRelDir: String?

    init(
        id: String,
        name: String,
        depth: Int,
        count: Int,
        own: Int,
        source: String = "virtual",
        fsRelDir: String? = nil
    ) {
        self.id = id
        self.name = name
        self.depth = depth
        self.count = count
        self.own = own
        self.source = source.isEmpty ? "virtual" : source
        self.fsRelDir = fsRelDir.flatMap { $0.isEmpty ? nil : $0 }
    }

    var isPhysicalFS: Bool { source == "fs" }
    var isVirtual: Bool { source != "fs" }
}

struct FolderTreeNode: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let iconColor: String?
    let count: Int
    let own: Int
    let source: String
    let fsRelDir: String?
    let orderBy: String?
    let sortIncrease: Bool?
    let children: [FolderTreeNode]

    var isPhysicalFS: Bool { source == "fs" }
    var isVirtual: Bool { source != "fs" }

    init(
        id: String,
        name: String,
        iconColor: String? = nil,
        count: Int = 0,
        own: Int = 0,
        source: String = "virtual",
        fsRelDir: String? = nil,
        orderBy: String? = nil,
        sortIncrease: Bool? = nil,
        children: [FolderTreeNode] = []
    ) {
        self.id = id
        self.name = name
        self.iconColor = iconColor
        self.count = count
        self.own = own
        self.source = source
        self.fsRelDir = fsRelDir
        self.orderBy = orderBy
        self.sortIncrease = sortIncrease
        self.children = children
    }

    func withChildren(_ children: [FolderTreeNode]) -> FolderTreeNode {
        FolderTreeNode(
            id: id,
            name: name,
            iconColor: iconColor,
            count: count,
            own: own,
            source: source,
            fsRelDir: fsRelDir,
            orderBy: orderBy,
            sortIncrease: sortIncrease,
            children: children
        )
    }

    init?(dict: [String: Any]) {
        guard let id = FFIJSON.nonEmptyStr(dict, "id"),
              let name = FFIJSON.str(dict, "name") else { return nil }
        self.id = id
        self.name = name
        self.iconColor = FFIJSON.str(dict, "iconColor")
        self.count = FFIJSON.int(dict, "count") ?? 0
        self.own = FFIJSON.int(dict, "own") ?? 0
        let rawSource = FFIJSON.trimmedStr(dict, "source")?.lowercased()
        self.source = (rawSource == "fs") ? "fs" : "virtual"
        self.fsRelDir = FFIJSON.nonEmptyStr(dict, "fsRelDir", "fs_rel_dir")
        self.orderBy = FFIJSON.nonEmptyStr(dict, "orderBy", "order_by")
        self.sortIncrease = FFIJSON.bool(dict, "sortIncrease", "sort_increase")
        self.children = (FFIJSON.dictArray(dict, "children") ?? []).compactMap(FolderTreeNode.init(dict:))
    }
}

struct FolderPrivacyState: Equatable, Hashable, Sendable {
    var aiIndexingAllowed: Bool
    var mcpVisible: Bool
    var cloudAiAllowed: Bool

    init(
        aiIndexingAllowed: Bool = true,
        mcpVisible: Bool = true,
        cloudAiAllowed: Bool = false
    ) {
        self.aiIndexingAllowed = aiIndexingAllowed
        self.mcpVisible = mcpVisible
        self.cloudAiAllowed = cloudAiAllowed
    }

    static let defaultAllowed = FolderPrivacyState(
        aiIndexingAllowed: true,
        mcpVisible: true,
        cloudAiAllowed: false
    )

    var isRestricted: Bool {
        !aiIndexingAllowed || !mcpVisible
    }

    init(dict: [String: Any]) {
        self.aiIndexingAllowed = FFIJSON.looseBool(dict, "aiIndexingAllowed", "ai_indexing_allowed") ?? true
        self.mcpVisible = FFIJSON.looseBool(dict, "mcpVisible", "mcp_visible") ?? true
        self.cloudAiAllowed = FFIJSON.looseBool(dict, "cloudAiAllowed", "cloud_ai_allowed") ?? false
    }
}

struct ItemPrivacyFlags: OptionSet, Equatable, Hashable, Sendable {
    let rawValue: UInt8

    static let noAI = ItemPrivacyFlags(rawValue: 1 << 0)      // 1 = NO_AI_INDEX
    static let noMCP = ItemPrivacyFlags(rawValue: 1 << 1)     // 2 = NO_MCP
    static let noCloudAI = ItemPrivacyFlags(rawValue: 1 << 2) // 4 = NO_CLOUD_AI

    var noAI: Bool { contains(.noAI) }
    var noMCP: Bool { contains(.noMCP) }
    var noCloudAI: Bool { contains(.noCloudAI) }
    var aiIndexingAllowed: Bool { !contains(.noAI) }
    var mcpVisible: Bool { !contains(.noMCP) }
    var cloudAiAllowed: Bool { !contains(.noCloudAI) }
    var isProtected: Bool { contains(.noAI) || contains(.noMCP) }

    static func parse(from any: Any?) -> ItemPrivacyFlags {
        guard let any else { return [] }
        if let u = any as? UInt8 { return ItemPrivacyFlags(rawValue: u) }
        if let i = any as? Int { return ItemPrivacyFlags(rawValue: UInt8(truncatingIfNeeded: max(0, i))) }
        if let n = any as? NSNumber { return ItemPrivacyFlags(rawValue: UInt8(truncatingIfNeeded: max(0, n.intValue))) }
        if let dict = any as? [String: Any] {
            var flags: ItemPrivacyFlags = []
            if let mask = FFIJSON.int(dict, "bits", "mask", "raw") {
                flags.formUnion(ItemPrivacyFlags(rawValue: UInt8(truncatingIfNeeded: max(0, mask))))
            }
            if FFIJSON.looseBool(dict, "noAI", "no_ai", "noAiIndex", "no_ai_index") == true
                || FFIJSON.looseBool(dict, "aiIndexingAllowed", "ai_indexing_allowed") == false
            {
                flags.insert(.noAI)
            }
            if FFIJSON.looseBool(dict, "noMCP", "no_mcp") == true
                || FFIJSON.looseBool(dict, "mcpVisible", "mcp_visible") == false
            {
                flags.insert(.noMCP)
            }
            if FFIJSON.looseBool(dict, "noCloudAI", "no_cloud_ai") == true
                || FFIJSON.looseBool(dict, "cloudAiAllowed", "cloud_ai_allowed") == false
            {
                flags.insert(.noCloudAI)
            }
            return flags
        }
        return []
    }
}

struct ItemExifInfo: Equatable, Hashable, Sendable {
    let camera: String?
    let lens: String?
    let iso: Double?
    let aperture: Double?
    let focalLength: Double?
    let shutterSec: Double?
    let takenAtMs: Int64?
    let orientation: Int?
    let colorSpace: String?
    let gpsLat: Double?
    let gpsLon: Double?

    var isEmpty: Bool {
        camera == nil && lens == nil && iso == nil && aperture == nil
            && focalLength == nil && shutterSec == nil && colorSpace == nil
            && takenAtMs == nil && gpsLat == nil && gpsLon == nil
    }

    var formattedShutter: String? {
        guard let s = shutterSec, s > 0 else { return nil }
        if s >= 1.0 {
            if abs(s.rounded() - s) < 0.05 {
                return "\(Int(s.rounded()))s"
            }
            return String(format: "%.1fs", s)
        }
        let denom = Int((1.0 / s).rounded())
        guard denom > 0 else { return String(format: "%.4fs", s) }
        return "1/\(denom)s"
    }

    var formattedAperture: String? {
        guard let a = aperture, a > 0 else { return nil }
        if abs(a.rounded() - a) < 0.05 {
            return String(format: "f/%.0f", a)
        }
        return String(format: "f/%.1f", a)
    }

    var formattedFocalLength: String? {
        guard let f = focalLength, f > 0 else { return nil }
        if abs(f.rounded() - f) < 0.05 {
            return "\(Int(f.rounded()))mm"
        }
        return String(format: "%.1fmm", f)
    }

    var formattedISO: String? {
        guard let i = iso, i > 0 else { return nil }
        return "ISO \(Int(i.rounded()))"
    }

    init?(dict: [String: Any]) {
        self.camera = FFIJSON.trimmedStr(dict, "camera", "cameraModel", "camera_model")
        self.lens = FFIJSON.trimmedStr(dict, "lens", "lensModel", "lens_model")
        self.iso = FFIJSON.looseDouble(dict, "iso")
        self.aperture = FFIJSON.looseDouble(dict, "aperture", "fNumber", "f_number")
        self.focalLength = FFIJSON.looseDouble(dict, "focalLength", "focal_length")
        self.shutterSec = FFIJSON.looseDouble(dict, "shutterSec", "shutter_sec", "shutter", "exposureTime", "exposure_time")
        self.takenAtMs = FFIJSON.int64(dict, "takenAtMs", "taken_at_ms")
        self.orientation = FFIJSON.int(dict, "orientation")
        self.colorSpace = FFIJSON.trimmedStr(dict, "colorSpace", "color_space")
        self.gpsLat = FFIJSON.looseDouble(dict, "gpsLat", "gps_lat")
        self.gpsLon = FFIJSON.looseDouble(dict, "gpsLon", "gps_lon")
        if self.isEmpty { return nil }
    }
}

struct ItemAIMetaInfo: Equatable, Hashable, Sendable {
    let generator: String?
    let modelName: String?
    let modelHash: String?
    let prompt: String
    let negativePrompt: String
    let sampler: String?
    let scheduler: String?
    let seed: String?
    let steps: Int?
    let cfgScale: Double?
    let loras: [String]
    let workflowJson: String?
    let rawParamsText: String?

    var isEmpty: Bool {
        generator == nil && modelName == nil && modelHash == nil
            && prompt.isEmpty && negativePrompt.isEmpty
            && sampler == nil && scheduler == nil && seed == nil && steps == nil && cfgScale == nil
            && loras.isEmpty && workflowJson == nil && rawParamsText == nil
    }

    init?(dict: [String: Any]) {
        func strOrNum(_ keys: String...) -> String? {
            for k in keys {
                if let s = dict[k] as? String {
                    let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { return t }
                }
                if let n = dict[k] as? NSNumber { return n.stringValue }
            }
            return nil
        }
        func cleanStrArray(_ keys: [String]) -> [String] {
            for k in keys {
                if let arr = FFIJSON.strArray(dict, k) {
                    let clean = arr.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    if !clean.isEmpty { return clean }
                }
                if let rawStr = dict[k] as? String,
                   let data = rawStr.data(using: .utf8),
                   let parsed = try? JSONSerialization.jsonObject(with: data) as? [String]
                {
                    let clean = parsed.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
                    if !clean.isEmpty { return clean }
                }
            }
            return []
        }

        self.generator = strOrNum("generator", "tool", "source")
        self.modelName = strOrNum("modelName", "model_name", "model", "checkpoint")
        self.modelHash = strOrNum("modelHash", "model_hash")
        self.prompt = strOrNum("prompt", "positivePrompt", "positive_prompt") ?? ""
        self.negativePrompt = strOrNum("negativePrompt", "negative_prompt", "negative") ?? ""
        self.sampler = strOrNum("sampler")
        self.scheduler = strOrNum("scheduler")
        self.seed = strOrNum("seed")
        self.steps = FFIJSON.looseInt(dict, "steps")
        self.cfgScale = FFIJSON.looseDouble(dict, "cfgScale", "cfg_scale", "cfg")
        self.loras = cleanStrArray(["loras", "lora", "loraNames", "lora_names"])
        self.workflowJson = strOrNum("workflowJson", "workflow_json")
        self.rawParamsText = strOrNum("rawParamsText", "raw_params_text")
        if self.isEmpty { return nil }
    }
}

struct SmartFolderItem: Identifiable {
    let id: String
    let name: String
    let icon: String?
    let iconColor: String?
    let count: Int?
    let conditions: [[String: Any]]

    var conditionGroups: [SmartFolderConditionGroup] {
        conditions.compactMap(SmartFolderConditionGroup.init(dict:))
    }

    init?(dict: [String: Any]) {
        guard let id = FFIJSON.nonEmptyStr(dict, "id"),
              let name = FFIJSON.str(dict, "name") else { return nil }
        self.id = id
        self.name = name
        self.icon = FFIJSON.nonEmptyStr(dict, "icon")
        self.iconColor = FFIJSON.nonEmptyStr(dict, "iconColor", "icon_color")
        self.count = FFIJSON.int(dict, "count")
        if let arr = FFIJSON.dictArray(dict, "conditions") {
            self.conditions = arr
        } else if let obj = FFIJSON.dict(dict, "conditions") {
            self.conditions = [obj]
        } else if let str = FFIJSON.str(dict, "conditions", "conditions_json"),
                  let data = str.data(using: .utf8),
                  let parsed = try? JSONSerialization.jsonObject(with: data)
        {
            if let arr = parsed as? [[String: Any]] {
                self.conditions = arr
            } else if let obj = parsed as? [String: Any] {
                self.conditions = [obj]
            } else {
                self.conditions = []
            }
        } else {
            self.conditions = []
        }
    }
}

struct ShapeStat: Identifiable, Hashable {
    var id: String { key }
    let key: String
    let count: Int

    var label: String {
        ShapeFilter(rawValue: key)?.label ?? key
    }
}

struct FacetBucketStat: Identifiable, Hashable {
    var id: String { key }
    let key: String
    let label: String
    let count: Int
}

typealias FormatStat = FacetBucketStat

struct QueryFacets: Equatable {
    var total: Int = 0
    var totalBytes: UInt64 = 0
    var starCounts: [Int] = [0, 0, 0, 0, 0, 0]
    var formatCounts: [FormatStat] = []
    var domainCounts: [DomainStat] = []
    var shapeCounts: [ShapeStat] = []
    var colorCounts: [FacetBucketStat] = []
    var peopleCounts: [FacetBucketStat] = []
    var topTags: [SidebarTag] = []
    var uhdCount: Int = 0
    var hdCount: Int = 0
    var smallCount: Int = 0

    static let empty = QueryFacets()

    init() {}

    init(dict: [String: Any]) {
        self.total = FFIJSON.int(dict, "total") ?? 0
        self.totalBytes = FFIJSON.uint64(dict, "totalBytes") ?? 0
        if let sc = dict["starCounts"] as? [Int], sc.count == 6 {
            self.starCounts = sc
        } else if let scNum = FFIJSON.numArray(dict, "starCounts"), scNum.count == 6 {
            self.starCounts = scNum.map(\.intValue)
        }
        self.formatCounts = (FFIJSON.dictArray(dict, "formatCounts") ?? []).compactMap { fc in
            guard let key = FFIJSON.str(fc, "key"), let label = FFIJSON.str(fc, "label") else { return nil }
            return FormatStat(key: key, label: label, count: FFIJSON.int(fc, "count") ?? 0)
        }
        self.domainCounts = TroveLibraryHandle.parseDomainCounts(from: dict)
        self.shapeCounts = (FFIJSON.dictArray(dict, "shapeCounts") ?? []).compactMap { sc in
            guard let key = FFIJSON.str(sc, "key") else { return nil }
            return ShapeStat(key: key, count: FFIJSON.int(sc, "count") ?? 0)
        }
        self.colorCounts = (FFIJSON.dictArray(dict, "colorCounts") ?? []).compactMap { cc in
            guard let key = FFIJSON.str(cc, "key") else { return nil }
            return FacetBucketStat(key: key, label: FFIJSON.str(cc, "label") ?? key, count: FFIJSON.int(cc, "count") ?? 0)
        }
        self.peopleCounts = (FFIJSON.dictArray(dict, "peopleCounts") ?? []).compactMap { pc in
            guard let name = FFIJSON.str(pc, "name") else { return nil }
            return FacetBucketStat(key: name, label: name, count: FFIJSON.int(pc, "count") ?? 0)
        }
        self.topTags = (FFIJSON.dictArray(dict, "topTags") ?? []).compactMap { t in
            guard let name = FFIJSON.str(t, "name") else { return nil }
            return SidebarTag(name: name, count: FFIJSON.int(t, "count") ?? 0)
        }
        if let res = FFIJSON.dict(dict, "resolutionCounts") {
            self.uhdCount = FFIJSON.int(res, "uhd") ?? 0
            self.hdCount = FFIJSON.int(res, "hd") ?? 0
            self.smallCount = FFIJSON.int(res, "small") ?? 0
        }
    }
}

struct SidebarTag: Identifiable, Hashable, Sendable {
    var id: String { name }
    let name: String
    let count: Int
}

typealias TagCount = SidebarTag

struct SidebarExt: Identifiable, Hashable {
    var id: String { ext }
    let ext: String
    let count: Int
}

struct ItemBrief: Decodable {
    let id: String
    let name: String
    let ext: String
    let width: Double?
    let height: Double?
    let size: Int64?
    let tags: [String]
    let folders: [String]
    let btime: Int64?
    let mtime: Int64?
    let star: Int?
    let isDeleted: Bool?
    let url: String?
    let annotation: String?
    let hasThumb: Bool?
    let duration: Double?
    let missing: Bool?
    let path: String?
    let dir: String?
    let privacyFlags: UInt8?
    let domain: String?
    let representation: String?
    let compoundKind: String?
    let memberCount: Int?
    let traitsBits: UInt64?

    private struct PrivacyFlagsObject: Decodable {
        let noAI: Bool?
        let noMCP: Bool?
        let noCloudAI: Bool?
        let bits: UInt8?
    }

    enum CodingKeys: String, CodingKey {
        case id, name, ext, width, height, size, tags, folders, btime, mtime
        case star, isDeleted, url, annotation, hasThumb, duration, missing, path, dir
        case privacyFlags, domain, representation, compoundKind, memberCount, traitsBits
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = try c.decode(String.self, forKey: .name)
        self.ext = try c.decode(String.self, forKey: .ext)
        self.width = try c.decodeIfPresent(Double.self, forKey: .width)
        self.height = try c.decodeIfPresent(Double.self, forKey: .height)
        self.size = try c.decodeIfPresent(Int64.self, forKey: .size)
        self.tags = (try? c.decodeIfPresent([String].self, forKey: .tags)) ?? []
        self.folders = (try? c.decodeIfPresent([String].self, forKey: .folders)) ?? []
        self.btime = try c.decodeIfPresent(Int64.self, forKey: .btime)
        self.mtime = try c.decodeIfPresent(Int64.self, forKey: .mtime)
        self.star = try c.decodeIfPresent(Int.self, forKey: .star)
        self.isDeleted = try c.decodeIfPresent(Bool.self, forKey: .isDeleted)
        self.url = try c.decodeIfPresent(String.self, forKey: .url)
        self.annotation = try c.decodeIfPresent(String.self, forKey: .annotation)
        self.hasThumb = try c.decodeIfPresent(Bool.self, forKey: .hasThumb)
        self.duration = try c.decodeIfPresent(Double.self, forKey: .duration)
        self.missing = try c.decodeIfPresent(Bool.self, forKey: .missing)
        self.path = try c.decodeIfPresent(String.self, forKey: .path)
        self.dir = try c.decodeIfPresent(String.self, forKey: .dir)
        self.domain = try? c.decodeIfPresent(String.self, forKey: .domain)
        self.representation = try? c.decodeIfPresent(String.self, forKey: .representation)
        self.compoundKind = try? c.decodeIfPresent(String.self, forKey: .compoundKind)
        self.memberCount = try? c.decodeIfPresent(Int.self, forKey: .memberCount)
        self.traitsBits = try? c.decodeIfPresent(UInt64.self, forKey: .traitsBits)
        if let rawNum = try? c.decodeIfPresent(UInt8.self, forKey: .privacyFlags) {
            self.privacyFlags = rawNum
        } else if let obj = try? c.decodeIfPresent(PrivacyFlagsObject.self, forKey: .privacyFlags) {
            var bits: UInt8 = obj.bits ?? 0
            if obj.noAI == true { bits |= ItemPrivacyFlags.noAI.rawValue }
            if obj.noMCP == true { bits |= ItemPrivacyFlags.noMCP.rawValue }
            if obj.noCloudAI == true { bits |= ItemPrivacyFlags.noCloudAI.rawValue }
            self.privacyFlags = bits
        } else {
            self.privacyFlags = nil
        }
    }

    var parsedPrivacyFlags: ItemPrivacyFlags {
        ItemPrivacyFlags(rawValue: privacyFlags ?? 0)
    }

    var resolvedDomain: AssetDomain {
        if let domain, let parsed = AssetDomain(wireKey: domain), parsed != .unknown {
            return parsed
        }
        return AssetTaxonomy.domain(forExt: ext)
    }

    var resolvedRepresentation: AssetRepresentation {
        representation.flatMap(AssetRepresentation.init(wireKey:)) ?? .atomic
    }

    var resolvedCompoundKind: CompoundKind {
        compoundKind.flatMap(CompoundKind.init(wireKey:)) ?? .none
    }

    var resolvedTraits: AssetTraits {
        AssetTraits(rawValue: traitsBits ?? 0)
    }
}

struct RecentLibraryEntry: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: String { path }
    let path: String
    var name: String
    var itemCount: Int
    var lastOpened: Double
    var kind: LibraryKind?
    var isPinned: Bool?
    var sourceProvider: String?
    var libraryId: String?
    var cloudProvider: String?

    init(
        path: String,
        name: String,
        itemCount: Int,
        lastOpened: Double,
        kind: LibraryKind? = nil,
        isPinned: Bool? = nil,
        sourceProvider: String? = nil,
        libraryId: String? = nil,
        cloudProvider: String? = nil
    ) {
        self.path = path
        self.name = name
        self.itemCount = itemCount
        self.lastOpened = lastOpened
        self.kind = kind
        self.isPinned = isPinned
        self.sourceProvider = sourceProvider
        self.libraryId = libraryId
        self.cloudProvider = cloudProvider
    }

    var pinned: Bool { isPinned ?? false }

    var isApplePhotos: Bool {
        sourceProvider == ApplePhotosURI.sourceProviderKey
            || Self.isApplePhotosMountPath(path)
    }

    var resolvedKind: LibraryKind {
        if let kind { return kind }
        if isApplePhotos { return .inPlaceFolder }
        let ext = URL(fileURLWithPath: path).pathExtension.lowercased()
        if ext == "trovelib" { return .troveManaged }
        if ext == "library" { return .eagleLegacy }
        return .inPlaceFolder
    }

    /// Side-effect-free check against `STATE_DIR/apple-photos/system-photos-library`
    /// without invoking `TrovePaths.applePhotosMountRoot()` (which creates directories on disk).
    static func isApplePhotosMountPath(_ rawPath: String) -> Bool {
        let trimmed = rawPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let sentinelURL = TrovePaths.stateRoot()
            .appendingPathComponent("apple-photos/system-photos-library", isDirectory: true)
            .standardizedFileURL
        let candidateURL = URL(fileURLWithPath: trimmed).standardizedFileURL
        let sentinelStd = stripTrailingSlash(sentinelURL.path).precomposedStringWithCanonicalMapping
        let candidateStd = stripTrailingSlash(candidateURL.path).precomposedStringWithCanonicalMapping
        if candidateStd == sentinelStd {
            return true
        }
        let sentinelRes = stripTrailingSlash(sentinelURL.resolvingSymlinksInPath().path).precomposedStringWithCanonicalMapping
        let candidateRes = stripTrailingSlash(candidateURL.resolvingSymlinksInPath().path).precomposedStringWithCanonicalMapping
        return candidateRes == sentinelRes
    }

    private static func stripTrailingSlash(_ p: String) -> String {
        (p.count > 1 && p.hasSuffix("/")) ? String(p.dropLast()) : p
    }
}

// MARK: - Settings, Streaming Import, Clipboard & Embedded Ingest Models

enum SettingsGroup: String, CaseIterable, Identifiable, Sendable {
    case workspace
    case connections

    var id: String { rawValue }

    var title: String {
        switch self {
        case .workspace:
            return TroveL10n.t("settings.group.workspace", fallback: "工作区")
        case .connections:
            return TroveL10n.t("settings.group.connections", fallback: "连接与同步")
        }
    }
}

enum SettingsTab: String, Hashable, CaseIterable, Identifiable, Sendable {
    case general
    case browsing
    case intelligence
    case ingest
    case mcp
    case sync

    var id: String { rawValue }

    var group: SettingsGroup {
        switch self {
        case .general, .browsing, .intelligence:
            return .workspace
        case .ingest, .mcp, .sync:
            return .connections
        }
    }

    var title: String {
        switch self {
        case .general:
            return TroveL10n.t("settings.tab.general", fallback: "通用")
        case .browsing:
            return TroveL10n.t("settings.tab.browsing", fallback: "浏览与画布")
        case .intelligence:
            return TroveL10n.t("settings.tab.intelligence", fallback: "本地智能")
        case .ingest:
            return TroveL10n.t("settings.tab.ingest", fallback: "采集与监控")
        case .mcp:
            return TroveL10n.t("settings.tab.mcp", fallback: "MCP 服务")
        case .sync:
            return TroveL10n.t("settings.tab.sync", fallback: "iCloud 同步")
        }
    }

    var sfSymbol: String {
        switch self {
        case .general: return "gearshape"
        case .browsing: return "square.grid.2x2"
        case .intelligence: return "sparkles"
        case .ingest: return "tray.and.arrow.down"
        case .mcp: return "terminal"
        case .sync: return "icloud"
        }
    }

    var subtitle: String {
        switch self {
        case .general:
            return TroveL10n.t("settings.subtitle.general", fallback: "外观、语言、资源库与诊断工具")
        case .browsing:
            return TroveL10n.t("settings.subtitle.browsing", fallback: "画布布局、预览打开方式、HDR 色彩与显存缓存")
        case .intelligence:
            return TroveL10n.t("settings.subtitle.intelligence", fallback: "端侧语义搜索、热控调度与本机 VLM 引擎")
        case .ingest:
            return TroveL10n.t("settings.subtitle.ingest", fallback: "127.0.0.1 浏览器扩展采集服务与自动监控目录")
        case .mcp:
            return TroveL10n.t("settings.subtitle.mcp", fallback: "AI 客户端一键接入、读写权限与隐私防火墙")
        case .sync:
            return TroveL10n.t("settings.subtitle.sync", fallback: "iCloud Drive 安全同步、按需下载与跨机偏好")
        }
    }

    var searchKeywords: String {
        switch self {
        case .general:
            return "通用 general 外观 appearance 图标 icon logo 徽标 碧玺 翠绿 祖母绿 翡翠 琉璃 靛蓝 曜石 emerald tourmaline 深色 浅色 dark light 语言 language 中文 english 菜单栏 menubar 常驻 隐私 privacy 老板键 boss 私密 vault 资源库 library 路径 path 迁移 migrate 挂载 原位 inplace 落盘 inbox 目录 xmp sidecar 诊断 diagnostics"
        case .browsing:
            return "浏览 browsing 画布 canvas 网格 grid 瀑布流 masonry 列表 list 标题 caption 尺寸 大小 预览 preview 打开 open 空格 space 回车 enter return 双击 double click quicklook 快速查看 默认应用 视频悬停 skimming 实播 live playback 音频 audio 动效 animation hdr edr 灯箱 lightbox 背景 缓存 cache gpu 显存 纹理 快捷键 shortcuts 键盘 keyboard"
        case .intelligence:
            return "智能 intelligence ai 本地模型 model 语义 semantic 匹配 灵敏度 下载源 镜像 mirror 热控 thermal 低电量 并发 增量入队 ocr 人脸 face 审片 culling vlm ollama lmstudio coreml fastvlm shadow tags"
        case .ingest:
            return "采集 ingest 监控 watch 浏览器扩展 extension chrome arc edge 端口 port 8770 127.0.0.1 配对码 token 归档 文件夹 folder 自动标签 复制 移动"
        case .mcp:
            return "mcp agent ai 接入 claude desktop cursor claude code antigravity raycast stdio json rpc 只读 写入 allow-write 隐私防火墙 privacy 隐身 隔离 配置文件 备份 backup 移除 remove 卸载 测试 test 权限 tcc eperm 离线 offline"
        case .sync:
            return "云同步 icloud sync drive 账户 sync-safe delete 日志 移至移回 多机 租约 lease 冲突 conflict 优化储存空间 按需下载 hydrate evict 排除备份 kvs 偏好 导出 导入 诊断"
        }
    }

    func matches(query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return true }
        let haystack = "\(title.lowercased()) \(searchKeywords.lowercased())"
        return q.split(separator: " ").allSatisfy { haystack.contains($0) }
    }
}

/// Structured dynamic reason explaining why the active library is currently read-only.
enum ReadOnlyReason: Equatable, Hashable, Sendable {
    case syncConflict
    case icloudIndexHydrating
    case icloudSoftLease(hostName: String)
    case inPlaceOffline
    case eagleLocked
    case permissionDenied

    var localizedMessage: String {
        switch self {
        case .syncConflict:
            return TroveL10n.t(
                "readonly.sync_conflict",
                fallback: "检测到云同步冲突副本（已进入只读保护态）：请先在冲突恢复窗口合并或归档冲突文件后再写入，以防覆盖数据"
            )
        case .icloudIndexHydrating:
            return TroveL10n.t(
                "readonly.icloud_hydrating",
                fallback: "正在从 iCloud Drive 下载资源库索引，下载完成前暂为只读预览态"
            )
        case .icloudSoftLease(let hostName):
            let host = hostName.isEmpty ? TroveL10n.t("readonly.another_mac", fallback: "另一台 Mac") : hostName
            return TroveL10n.f(
                "readonly.icloud_soft_lease",
                fallback: "「%@」当前正在编辑此 iCloud 资源库（已自动进入只读保护）：待对方关闭或点击「接管写入」后再修改",
                host
            )
        case .inPlaceOffline:
            return TroveL10n.t(
                "readonly.inplace_offline",
                fallback: "原位根目录当前离线（只读预览态）：外置磁盘或目录不可达，重新挂载并点击重检即可恢复写入"
            )
        case .eagleLocked:
            return TroveL10n.t(
                "readonly.eagle",
                fallback: "资源库当前为只读模式（Eagle 正在占用）：仅图库写入暂停，审片、叠放、人物与情绪板仍可用"
            )
        case .permissionDenied:
            return TroveL10n.t(
                "readonly.permission",
                fallback: "资源库当前为只读模式（磁盘或目录权限不足）：请检查 macOS 文件夹读写权限后重试"
            )
        }
    }

    var shortBannerTitle: String {
        switch self {
        case .syncConflict:
            return TroveL10n.t("banner.sync_conflict.title", fallback: "检测到云同步冲突 — 已只读保护")
        case .icloudIndexHydrating:
            return TroveL10n.t("banner.icloud_hydrating.title", fallback: "正在从 iCloud 获取资源库索引…")
        case .icloudSoftLease(let hostName):
            let host = hostName.isEmpty ? TroveL10n.t("readonly.another_mac", fallback: "另一台 Mac") : hostName
            return TroveL10n.f("banner.icloud_lease.title", fallback: "%@ 正在编辑 — 只读保护", host)
        case .inPlaceOffline:
            return TroveL10n.t("banner.offline.title", fallback: "原位目录离线 — 只读预览")
        case .eagleLocked:
            return TroveL10n.t("banner.eagle.title", fallback: "Eagle 正在占用 — 只读模式")
        case .permissionDenied:
            return TroveL10n.t("readonly.generic", fallback: "资源库当前为只读模式")
        }
    }
}

enum LibraryKind: String, Codable, Hashable, Equatable, Sendable {
    case troveManaged = "trove_managed"
    case inPlaceFolder = "in_place"
    case eagleLegacy = "eagle_legacy"

    var badgeLabel: String {
        switch self {
        case .troveManaged: return TroveL10n.t("model.lib_kind.managed_badge", fallback: "原生库")
        case .inPlaceFolder: return TroveL10n.t("model.lib_kind.inplace_badge", fallback: "原位")
        case .eagleLegacy: return "Eagle"
        }
    }

    var displayName: String {
        switch self {
        case .troveManaged: return TroveL10n.t("model.lib_kind.managed_name", fallback: "Trove 原生库 (.trovelib)")
        case .inPlaceFolder: return TroveL10n.t("model.lib_kind.inplace_name", fallback: "本地文件夹 (原位)")
        case .eagleLegacy: return TroveL10n.t("model.lib_kind.eagle_name", fallback: "Eagle 兼容库 (.library)")
        }
    }

    var sfSymbol: String {
        switch self {
        case .troveManaged: return "archivebox.fill"
        case .inPlaceFolder: return "folder.badge.gearshape"
        case .eagleLegacy: return "tray.full"
        }
    }

    static func fromWireString(_ raw: String?) -> LibraryKind? {
        guard let low = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !low.isEmpty
        else { return nil }
        switch low {
        case "trove_managed", "managed", "managed_v1", "trovelib":
            return .troveManaged
        case "in_place", "inplace", "in_place_folder":
            return .inPlaceFolder
        case "eagle_legacy", "eagle", "eagle_library":
            return .eagleLegacy
        default:
            return LibraryKind(rawValue: low)
        }
    }
}

enum XmpSidecarMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case off = "off"
    case read = "read"
    case readwrite = "readwrite"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .off: return TroveL10n.t("model.xmp.off", fallback: "关闭")
        case .read: return TroveL10n.t("model.xmp.read", fallback: "仅读取")
        case .readwrite: return TroveL10n.t("model.xmp.readwrite", fallback: "读写同步")
        }
    }

    var shortDescription: String {
        switch self {
        case .off:
            return TroveL10n.t("model.xmp.off_desc", fallback: "不读写 .xmp 旁车文件，保持原位文件夹绝对零新增文件。")
        case .read:
            return TroveL10n.t("model.xmp.read_desc", fallback: "扫描对账时自动读取 Lightroom Classic / Adobe Bridge 生成的 .xmp 评分、标签与注释。")
        case .readwrite:
            return TroveL10n.t("model.xmp.readwrite_desc", fallback: "读取外部 .xmp 并在修改评分、标签或注释时原子同步写出 .xmp，与 Lightroom Classic / Adobe Bridge 双向互通。")
        }
    }

    static func fromWireString(_ raw: String?) -> XmpSidecarMode {
        guard let low = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !low.isEmpty
        else { return .off }
        switch low {
        case "read", "ro", "read_only":
            return .read
        case "readwrite", "rw", "read_write":
            return .readwrite
        default:
            return XmpSidecarMode(rawValue: low) ?? .off
        }
    }
}

enum LibrarySetupWizardMode: Identifiable, Hashable, Equatable, Sendable {
    case create
    case migrate(preselectedSource: String? = nil)
    case mountInPlace
    case mountApplePhotos

    var id: String {
        switch self {
        case .create:
            return "create"
        case .migrate(let src):
            return "migrate:\(src ?? "")"
        case .mountInPlace:
            return "mountInPlace"
        case .mountApplePhotos:
            return "mountApplePhotos"
        }
    }
}

enum LibraryOperationError: LocalizedError, Equatable, Sendable {
    case invalidName(String)
    case destinationAlreadyExists(String)
    case creationFailed(String)
    case forbiddenSystemDirectory(String)
    case mountFailed(String)
    case systemTrashUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .invalidName(let msg):
            return msg
        case .destinationAlreadyExists(let path):
            return TroveL10n.f("model.err.dest_exists", fallback: "目标位置已存在同名资源库：%@", URL(fileURLWithPath: path).lastPathComponent)
        case .creationFailed(let msg):
            return msg
        case .forbiddenSystemDirectory(let msg):
            return msg
        case .mountFailed(let msg):
            return msg
        case .systemTrashUnavailable(let msg):
            return msg
        }
    }
}

struct InPlaceMountOptions: Equatable, Sendable {
    var name: String?
    var ignoreGlobs: [String]
    var fullScan: Bool

    static let defaultIgnoreGlobs: [String] = [
        ".git",
        "node_modules",
        "target",
        ".DS_Store",
        ".*",
    ]

    init(
        name: String? = nil,
        ignoreGlobs: [String] = Self.defaultIgnoreGlobs,
        fullScan: Bool = true
    ) {
        self.name = name
        self.ignoreGlobs = ignoreGlobs
        self.fullScan = fullScan
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "ignoreGlobs": ignoreGlobs,
            "initialScan": fullScan,
        ]
        if let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            obj["name"] = name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return obj
    }
}

enum InPlaceMountPathValidation: Equatable, Sendable {
    case valid(normalizedPath: String)
    case forbiddenSystemDirectory(String)
    case existingLibrary(kind: LibraryKind, path: String)
    case invalid(String)
}

struct InPlaceMountResult: Equatable, Sendable {
    let path: String
    let libraryKey: String
    let name: String
    let itemCount: Int
    let folderCount: Int
    let elapsedMs: Double
    let offlineReadOnly: Bool
}

struct InPlaceReconcileReport: Equatable, Sendable {
    let scanned: Int
    let added: Int
    let updated: Int
    let moved: Int
    let missing: Int
    let restored: Int
    let removed: Int
    let skippedIgnored: Int
    let elapsedMs: Double
    let offlineReadOnly: Bool

    init(
        scanned: Int = 0,
        added: Int = 0,
        updated: Int = 0,
        moved: Int = 0,
        missing: Int = 0,
        restored: Int = 0,
        removed: Int = 0,
        skippedIgnored: Int = 0,
        elapsedMs: Double = 0,
        offlineReadOnly: Bool = false
    ) {
        self.scanned = scanned
        self.added = added
        self.updated = updated
        self.moved = moved
        self.missing = missing
        self.restored = restored
        self.removed = removed
        self.skippedIgnored = skippedIgnored
        self.elapsedMs = elapsedMs
        self.offlineReadOnly = offlineReadOnly
    }

    init(dict: [String: Any]) {
        let d = FFIJSON.unwrapData(dict)
        let rep = FFIJSON.dict(d, "report") ?? d
        let addedVal = FFIJSON.int(rep, "added", "inserted", "newAssets", "new_assets")
            ?? FFIJSON.int(d, "added", "inserted", "newAssets", "new_assets") ?? 0
        let updatedVal = FFIJSON.int(rep, "updated", "modified", "reindexed")
            ?? FFIJSON.int(d, "updated", "modified", "reindexed") ?? 0
        let movedVal = FFIJSON.int(rep, "moved", "relocated", "renamed")
            ?? FFIJSON.int(d, "moved", "relocated", "renamed") ?? 0
        let relinkedVal = FFIJSON.int(rep, "relinked", "restored", "reconnected")
            ?? FFIJSON.int(d, "relinked", "restored", "reconnected") ?? 0
        let unchangedVal = FFIJSON.int(rep, "unchanged") ?? FFIJSON.int(d, "unchanged") ?? 0
        let explicitScanned = FFIJSON.int(rep, "scanned", "scannedFiles", "scanned_files", "totalScanned", "total_scanned")
            ?? FFIJSON.int(d, "scanned", "scannedFiles", "scanned_files", "totalScanned", "total_scanned") ?? 0
        self.scanned = explicitScanned > 0 ? explicitScanned : (addedVal + updatedVal + movedVal + relinkedVal + unchangedVal)
        self.added = addedVal
        self.updated = updatedVal
        self.moved = movedVal
        self.missing = FFIJSON.int(rep, "missing", "markedMissing", "marked_missing")
            ?? FFIJSON.int(d, "missing", "markedMissing", "marked_missing") ?? 0
        self.restored = relinkedVal
        self.removed = FFIJSON.int(rep, "removed", "deleted", "pruned")
            ?? FFIJSON.int(d, "removed", "deleted", "pruned") ?? 0
        self.skippedIgnored = FFIJSON.int(rep, "skippedIgnored", "skipped_ignored", "ignored", "skipped")
            ?? FFIJSON.int(d, "skippedIgnored", "skipped_ignored", "ignored", "skipped") ?? 0
        self.elapsedMs = FFIJSON.double(rep, "elapsedMs", "elapsed_ms", "durationMs", "duration_ms")
            ?? FFIJSON.double(d, "elapsedMs", "elapsed_ms", "durationMs", "duration_ms") ?? 0
        self.offlineReadOnly = FFIJSON.bool(rep, "offline", "offlineReadOnly", "offline_read_only")
            ?? FFIJSON.bool(d, "offline", "offlineReadOnly", "offline_read_only") ?? false
    }
}

struct InPlaceDeleteItem: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let itemIdx: UInt32
    let name: String
    let diskPath: String?
}

struct PendingInPlaceIngestDestination: Identifiable, Equatable, Sendable {
    let id: UUID
    let reason: String
    let rootPath: String
    let suggestedSubdirName: String
    let availablePhysicalFolders: [FlatFolderItem]

    init(
        id: UUID = UUID(),
        reason: String,
        rootPath: String,
        suggestedSubdirName: String = "Trove Inbox",
        availablePhysicalFolders: [FlatFolderItem]
    ) {
        self.id = id
        self.reason = reason
        self.rootPath = rootPath
        self.suggestedSubdirName = suggestedSubdirName
        self.availablePhysicalFolders = availablePhysicalFolders
    }
}

struct LibraryProbeResult: Equatable, Sendable {
    let path: String
    let exists: Bool
    let kind: LibraryKind?
    let rawLibraryKind: String
    let libraryId: String?
    let name: String?
    let formatVersion: Int?
    let syncSafeMode: Bool?
    let hasSyncConflict: Bool
    let conflictFiles: [String]
    let catalogPath: String?
    let itemCount: Int?
    let folderCount: Int?
    let tagCount: Int?
    var cloudProvider: String?
    var isCatalogDataless: Bool
    var storeSuspended: Bool
    var dataVersion: UInt64
    var lastWriterDevice: String?
    var lastWriterHost: String?
    var lastWriterTsMs: Int64?
    let writable: Bool
    let isCloudSyncedPath: Bool
    let xmpMode: String?
    let sourceProvider: String?

    init(
        path: String,
        exists: Bool,
        kind: LibraryKind?,
        rawLibraryKind: String,
        libraryId: String?,
        name: String?,
        formatVersion: Int?,
        syncSafeMode: Bool?,
        hasSyncConflict: Bool,
        conflictFiles: [String],
        catalogPath: String?,
        itemCount: Int?,
        folderCount: Int?,
        tagCount: Int?,
        cloudProvider: String? = nil,
        isCatalogDataless: Bool = false,
        storeSuspended: Bool = false,
        dataVersion: UInt64 = 0,
        lastWriterDevice: String? = nil,
        lastWriterHost: String? = nil,
        lastWriterTsMs: Int64? = nil,
        writable: Bool = true,
        isCloudSyncedPath: Bool = false,
        xmpMode: String? = nil,
        sourceProvider: String? = nil
    ) {
        self.path = path
        self.exists = exists
        self.kind = kind
        self.rawLibraryKind = rawLibraryKind
        self.libraryId = libraryId
        self.name = name
        self.formatVersion = formatVersion
        self.syncSafeMode = syncSafeMode
        self.hasSyncConflict = hasSyncConflict
        self.conflictFiles = conflictFiles
        self.catalogPath = catalogPath
        self.itemCount = itemCount
        self.folderCount = folderCount
        self.tagCount = tagCount
        self.cloudProvider = cloudProvider
        self.isCatalogDataless = isCatalogDataless
        self.storeSuspended = storeSuspended
        self.dataVersion = dataVersion
        self.lastWriterDevice = lastWriterDevice
        self.lastWriterHost = lastWriterHost
        self.lastWriterTsMs = lastWriterTsMs
        self.writable = writable
        self.isCloudSyncedPath = isCloudSyncedPath
        self.xmpMode = xmpMode
        self.sourceProvider = sourceProvider
    }

    var isApplePhotos: Bool {
        sourceProvider == ApplePhotosURI.sourceProviderKey
            || RecentLibraryEntry.isApplePhotosMountPath(path)
    }
}

struct SyncStoreSuspendResult: Equatable, Sendable {
    let ok: Bool
    let suspended: Bool
    let dataVersion: UInt64
    let ino: UInt64
}

struct SyncStoreResumeResult: Equatable, Sendable {
    let ok: Bool
    let resumed: Bool
    let reloaded: Bool
    let inodeChanged: Bool
    let dataVersionChanged: Bool
    let hasSyncConflict: Bool
    let conflictFiles: [String]
    let itemCount: Int
    let dataVersion: UInt64
}

struct SyncStatusSnapshot: Equatable, Sendable {
    let isCloudPath: Bool
    let cloudProvider: String?
    let syncSafeMode: Bool
    let storeSuspended: Bool
    let hasSyncConflict: Bool
    let conflictFiles: [String]
    let dataVersion: UInt64
    let lastWriterDevice: String?
    let lastWriterHost: String?
    let lastWriterTsMs: Int64?
    let isCatalogDataless: Bool
}

struct SyncDatalessStats: Equatable, Sendable {
    let evictedCount: Int
    let evictedBytes: Int64
    let localCount: Int
    let localBytes: Int64
    let evictedItemIds: [String]
    let truncated: Bool

    static let empty = SyncDatalessStats(
        evictedCount: 0,
        evictedBytes: 0,
        localCount: 0,
        localBytes: 0,
        evictedItemIds: [],
        truncated: false
    )
}

struct LibraryHistoryState: Equatable, Sendable {
    let cursor: Int64
    let canUndo: Bool
    let canRedo: Bool
    let undoLabel: String
    let redoLabel: String
}

enum MigrationFileCopyMode: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case clonefile = "clonefile"
    case hardlink = "hardlink"
    case copy = "copy"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .clonefile: return TroveL10n.t("model.migrate.clonefile", fallback: "APFS 写时复制克隆")
        case .hardlink: return TroveL10n.t("model.migrate.hardlink", fallback: "硬链接")
        case .copy: return TroveL10n.t("model.migrate.copy", fallback: "安全完整复制")
        }
    }
}

struct MigrationStartOptions: Equatable, Sendable {
    var fileMode: MigrationFileCopyMode
    var migrateAICache: Bool
    var verifySHA256: Bool
    var dryRun: Bool

    init(
        fileMode: MigrationFileCopyMode = .clonefile,
        migrateAICache: Bool = true,
        verifySHA256: Bool = false,
        dryRun: Bool = false
    ) {
        self.fileMode = fileMode
        self.migrateAICache = migrateAICache
        self.verifySHA256 = verifySHA256
        self.dryRun = dryRun
    }

    func toJSONObject() -> [String: Any] {
        [
            "fileMode": fileMode.rawValue,
            "migrateAICache": migrateAICache,
            "verifySHA256": verifySHA256,
            "dryRun": dryRun,
        ]
    }
}

struct MigrationPollSnapshot: Equatable, Sendable {
    let status: String
    let phase: String
    let message: String
    let isDone: Bool
    let succeeded: Bool
    let cancelled: Bool
    let errorMessage: String?
    let totalItems: Int
    let processedItems: Int
    let clonedFiles: Int
    let copiedFiles: Int
    let hardlinkedFiles: Int
    let skippedFiles: Int
    let folderCount: Int
    let tagCount: Int
    let smartFolderCount: Int
    let v7MetaMigrated: Bool
    let ocrMigratedCount: Int
    let aiCacheMigrated: Bool
    let dstPath: String?
    let libraryId: String?

    var fraction: Double {
        if succeeded { return 1.0 }
        guard totalItems > 0 else { return 0.0 }
        return min(1.0, max(0.0, Double(processedItems) / Double(totalItems)))
    }
}

enum ImportJobPhase: String, Codable, Equatable, Sendable {
    case scanning
    case importing
    case finalizing
    case completed
    case cancelled
    case failed
}

struct ImportJobSummary: Codable, Equatable, Sendable {
    var imported: Int = 0
    var createdFolders: Int = 0
    var skippedDuplicates: Int = 0
    var skippedUnsupported: Int = 0
    var failed: Int = 0
    var cancelled: Bool = false
    var errors: [String] = []
    var importedIds: [String] = []
    var targetFolderName: String? = nil

    var totalProcessed: Int {
        imported + skippedDuplicates + skippedUnsupported + failed
    }
}

struct ImportJobProgress: Equatable, Sendable {
    var jobId: String
    var phase: ImportJobPhase
    var totalFiles: Int
    var processedFiles: Int
    var importedCount: Int
    var createdFoldersCount: Int
    var skippedDuplicates: Int
    var skippedUnsupported: Int
    var failedCount: Int
    var currentFileName: String
    var preserveFolderStructure: Bool
    var targetFolderId: String?
    var isCancelling: Bool

    var fraction: Double {
        guard totalFiles > 0 else { return 0 }
        return min(1.0, max(0.0, Double(processedFiles) / Double(totalFiles)))
    }

    var isActive: Bool {
        phase == .scanning || phase == .importing || phase == .finalizing
    }
}

enum IngestServerState: Equatable, Sendable {
    case stopped
    case running(port: UInt16, isFallback: Bool)
    case failed(String)

    var isRunning: Bool {
        if case .running = self { return true }
        return false
    }

    var activePort: UInt16? {
        if case .running(let p, _) = self { return p }
        return nil
    }
}

struct IngestHealthResult: Equatable, Sendable {
    let ok: Bool
    let port: UInt16
    let latencyMs: Double
    let engine: String
    let libraryName: String?
    let errorMessage: String?
}

struct RecentIngestRecord: Identifiable, Equatable, Sendable {
    let id: String
    let itemId: String?
    let name: String
    let source: String
    let folderId: String?
    let folderName: String?
    let timestamp: Date
}

enum WatchImportMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case copy
    case move

    var id: String { rawValue }

    var label: String {
        switch self {
        case .copy: return TroveL10n.t("model.watch.copy", fallback: "复制入库")
        case .move: return TroveL10n.t("model.watch.move", fallback: "移动入库")
        }
    }
}

struct WatchFolderRule: Codable, Identifiable, Equatable, Sendable {
    var id: String
    var dir: String
    var enabled: Bool
    var mode: WatchImportMode
    var folderId: String?
    var preserveSubdirs: Bool
    var autoTags: [String]
    var importExisting: Bool

    var displayName: String {
        let trimmed = dir.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return TroveL10n.t("model.watch.no_dir", fallback: "未选择目录") }
        return URL(fileURLWithPath: trimmed).lastPathComponent
    }

    init(
        id: String = UUID().uuidString,
        dir: String,
        enabled: Bool = true,
        mode: WatchImportMode = .copy,
        folderId: String? = nil,
        preserveSubdirs: Bool = true,
        autoTags: [String] = [],
        importExisting: Bool = false
    ) {
        self.id = id
        self.dir = dir
        self.enabled = enabled
        self.mode = mode
        self.folderId = folderId
        self.preserveSubdirs = preserveSubdirs
        self.autoTags = autoTags
        self.importExisting = importExisting
    }

    enum CodingKeys: String, CodingKey {
        case id, dir, enabled, mode, folderId, preserveSubdirs, autoTags, importExisting
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = (try? c.decode(String.self, forKey: .id)) ?? UUID().uuidString
        self.dir = (try? c.decode(String.self, forKey: .dir)) ?? ""
        self.enabled = (try? c.decode(Bool.self, forKey: .enabled)) ?? true
        self.mode = (try? c.decode(WatchImportMode.self, forKey: .mode)) ?? .copy
        self.folderId = try? c.decodeIfPresent(String.self, forKey: .folderId)
        self.preserveSubdirs = (try? c.decode(Bool.self, forKey: .preserveSubdirs)) ?? true
        self.autoTags = (try? c.decode([String].self, forKey: .autoTags)) ?? []
        self.importExisting = (try? c.decode(Bool.self, forKey: .importExisting)) ?? false
    }
}

enum ClipboardPasteSource: String, Equatable, Sendable {
    case localFiles
    case bitmapImage
    case svg
    case pdf
    case remoteURL
}

struct ClipboardPasteResult: Equatable, Sendable {
    let handled: Bool
    let source: ClipboardPasteSource?
    let importedCount: Int
    let skippedCount: Int
    let message: String?
}

struct ClipboardCopyResult: Equatable, Sendable {
    let copiedCount: Int
    let wroteImageRepresentation: Bool
    let wroteSVG: Bool
    let wrotePDF: Bool
    let message: String?
}

// MARK: - Batch A (P0-3) Strong-Typed Models (Tag Groups, Duplicates, Export, Smart Folders, Batch Rename, Maintenance)

struct TagGroupItem: Identifiable, Hashable, Codable, Sendable {
    let id: String
    var name: String
    var color: String?
    var tags: [String]
    var description: String?

    init(
        id: String,
        name: String,
        color: String? = nil,
        tags: [String] = [],
        description: String? = nil
    ) {
        self.id = id
        self.name = name
        self.color = color?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        self.tags = tags
        self.description = description?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    init?(dict: [String: Any]) {
        guard let id = FFIJSON.nonEmptyStr(dict, "id"),
              let name = FFIJSON.str(dict, "name") else { return nil }
        self.id = id
        self.name = name
        self.color = FFIJSON.trimmedStr(dict, "color")
        self.tags = FFIJSON.strArray(dict, "tags") ?? []
        self.description = FFIJSON.trimmedStr(dict, "description")
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}

struct DuplicateItemEntry: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let ext: String
    let path: String
    let width: Int
    let height: Int
    let size: Int64
    let star: Int
    let tags: [String]
    let folders: [String]
    let btime: Int64
    let isDeleted: Bool

    var pixelArea: Int64 {
        Int64(max(0, width)) * Int64(max(0, height))
    }

    init(
        id: String,
        name: String,
        ext: String,
        path: String,
        width: Int,
        height: Int,
        size: Int64,
        star: Int,
        tags: [String],
        folders: [String],
        btime: Int64,
        isDeleted: Bool
    ) {
        self.id = id
        self.name = name
        self.ext = ext
        self.path = path
        self.width = width
        self.height = height
        self.size = size
        self.star = star
        self.tags = tags
        self.folders = folders
        self.btime = btime
        self.isDeleted = isDeleted
    }

    init?(dict: [String: Any], fallbackSize: Int64 = 0) {
        guard let id = FFIJSON.nonEmptyStr(dict, "id") else { return nil }
        self.id = id
        self.name = FFIJSON.str(dict, "name") ?? id
        self.ext = FFIJSON.str(dict, "ext") ?? ""
        self.path = FFIJSON.str(dict, "path") ?? ""
        self.width = FFIJSON.int(dict, "width") ?? 0
        self.height = FFIJSON.int(dict, "height") ?? 0
        self.size = FFIJSON.int64(dict, "size") ?? fallbackSize
        self.star = FFIJSON.int(dict, "star") ?? 0
        self.tags = FFIJSON.strArray(dict, "tags") ?? []
        self.folders = FFIJSON.strArray(dict, "folders") ?? []
        self.btime = FFIJSON.int64(dict, "btime") ?? 0
        self.isDeleted = FFIJSON.bool(dict, "isDeleted", "is_deleted") ?? false
    }
}

struct DuplicateGroupInfo: Identifiable, Hashable, Sendable {
    let id: String
    let key: String
    let mode: String
    let distance: Int
    let size: UInt64
    let wastedBytes: UInt64
    let recommendedKeepId: String
    let items: [DuplicateItemEntry]

    var count: Int { items.count }

    static func chooseRecommendedKeepId(from items: [DuplicateItemEntry], fallback: String = "") -> String {
        guard !items.isEmpty else { return fallback }
        let sorted = items.sorted { a, b in
            if a.isDeleted != b.isDeleted { return !a.isDeleted }
            if a.pixelArea != b.pixelArea { return a.pixelArea > b.pixelArea }
            if a.size != b.size { return a.size > b.size }
            if a.star != b.star { return a.star > b.star }
            if a.tags.count != b.tags.count { return a.tags.count > b.tags.count }
            if a.btime != b.btime { return a.btime < b.btime }
            return a.id < b.id
        }
        return sorted.first?.id ?? fallback
    }
}

struct DuplicateScanResult: Equatable, Sendable {
    let mode: String
    let threshold: Int
    let groups: [DuplicateGroupInfo]
    let duplicateItemCount: Int
    let totalGroupedItems: Int
    let wastedBytes: UInt64
    let scannedCount: Int
    let hashedCount: Int
    let cachedCount: Int
    let capped: Bool
}

enum ExportFormatOption: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case original = "original"
    case jpeg = "jpeg"
    case png = "png"
    case webp = "webp"
    case heic = "heic"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .original: return TroveL10n.t("model.export.original", fallback: "原图（无损复制）")
        case .jpeg: return "JPEG (.jpg)"
        case .png: return "PNG (.png)"
        case .webp: return "WebP (.webp)"
        case .heic: return "HEIC (.heic)"
        }
    }

    var shortLabel: String {
        switch self {
        case .original: return TroveL10n.t("model.export.original_short", fallback: "原图")
        case .jpeg: return "JPEG"
        case .png: return "PNG"
        case .webp: return "WebP"
        case .heic: return "HEIC"
        }
    }

    var supportsQuality: Bool {
        switch self {
        case .jpeg, .webp, .heic: return true
        case .original, .png: return false
        }
    }
}

struct ExportTransformRequest: Equatable, Hashable, Sendable {
    var outDir: URL
    var format: ExportFormatOption
    var maxSize: Int?
    var quality: Int
    var preserveFolders: Bool
    var stripMetadata: Bool
    var colorProfile: String
    var keepOriginalFormatOnResize: Bool
    var filenameTemplate: String?
    var applePhotosVersion: ApplePhotosVersionMode

    init(
        outDir: URL,
        format: ExportFormatOption = .original,
        maxSize: Int? = nil,
        quality: Int = 88,
        preserveFolders: Bool = false,
        stripMetadata: Bool = false,
        colorProfile: String = "preserve",
        keepOriginalFormatOnResize: Bool = true,
        filenameTemplate: String? = nil,
        applePhotosVersion: ApplePhotosVersionMode = .edited
    ) {
        self.outDir = outDir
        self.format = format
        self.maxSize = maxSize
        self.quality = quality
        self.preserveFolders = preserveFolders
        self.stripMetadata = stripMetadata
        self.colorProfile = colorProfile
        self.keepOriginalFormatOnResize = keepOriginalFormatOnResize
        self.filenameTemplate = filenameTemplate
        self.applePhotosVersion = applePhotosVersion
    }
}

struct SyncConflictSqliteDiff: Identifiable, Sendable {
    var id: String { conflictFile }
    let conflictFile: String
    let primaryCount: Int
    let conflictCount: Int
    let onlyInPrimary: Int
    let onlyInConflict: Int
    let modifiedBoth: Int
    let conflictNewerCount: Int
    let error: String?
}

struct SyncConflictInspectReport: Sendable {
    let hasConflict: Bool
    let conflictFiles: [String]
    let sqliteDiffs: [SyncConflictSqliteDiff]
}

struct SyncConflictResolveReport: Sendable {
    let strategy: String
    let archivedFiles: [String]
    let archiveDir: String
    let mergedInserted: Int
    let mergedUpdated: Int
    let remainingConflicts: [String]
}

struct ExportedItemEntry: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let name: String
    let targetPath: String
    let bytes: UInt64
    let mode: String
    let srcWidth: Int
    let srcHeight: Int
    let dstWidth: Int
    let dstHeight: Int
}

struct ExportTransformResult: Equatable, Sendable {
    let exportedCount: Int
    let failedCount: Int
    let skippedCount: Int
    let totalBytes: UInt64
    let outDir: String
    let files: [String]
    let items: [ExportedItemEntry]
    let errors: [String]
    let notes: [String]
}

struct SmartFolderConditionRule: Identifiable, Hashable, Sendable {
    var id: UUID
    var property: String
    var method: String
    var stringValue: String
    var listValues: [String]
    var numberValue: Double
    var numberValueMax: Double
    var unit: String?

    init(
        id: UUID = UUID(),
        property: String,
        method: String,
        stringValue: String = "",
        listValues: [String] = [],
        numberValue: Double = 0,
        numberValueMax: Double = 0,
        unit: String? = nil
    ) {
        self.id = id
        self.property = property == "ext" ? "type" : property
        self.method = method
        self.stringValue = stringValue
        self.listValues = listValues
        self.numberValue = numberValue
        self.numberValueMax = numberValueMax
        self.unit = unit
    }

    static var propertyGroups: [(title: String, properties: [String])] {
        [
            (TroveL10n.t("models.s2.cond.group.basic", fallback: "基础与分类"), [
                "tags", "folders", "folderName", "type", "rating", "name", "annotation", "comments", "url",
                "domain", "representation", "subtype", "traits", "compoundKind", "memberCount",
                "triage", "isMissing", "aiPrivacy", "person",
            ]),
            (TroveL10n.t("models.s2.cond.group.dimensions", fallback: "尺寸、色彩与日期"), [
                "width", "height", "fileSize", "shape", "color", "btime", "mtime", "takenAt",
            ]),
            (TroveL10n.t("models.v095.cond.group.ai_quality_vlm", fallback: "AI 画质与 VLM 语义"), [
                "aestheticScore", "sharpScore", "blurScore", "eyesClosed", "isUtility",
                "vlmCaption", "vlmStyle", "vlmLighting", "vlmMood",
            ]),
            (TroveL10n.t("models.v095.cond.group.provenance", fallback: "版本链、血缘与凭证 (C2PA)"), [
                "linkKind", "revisionCount", "c2paSource",
            ]),
            (TroveL10n.t("models.s2.cond.group.exif", fallback: "摄影与 EXIF"), [
                "camera", "lens", "colorSpace", "iso", "aperture", "focalLength", "shutter", "hasGps",
            ]),
            (TroveL10n.t("models.s2.cond.group.video", fallback: "视频与观看足迹"), [
                "duration", "fps", "videoCodec", "aspectRatio", "resolutionTier", "videoBitrate",
                "hasAudio", "logProfile", "videoBookmarks", "playCount", "lastViewedDays",
            ]),
            (TroveL10n.t("models.s2.cond.group.aigc", fallback: "AIGC 生成参数"), [
                "prompt", "model", "generator", "sampler", "seed", "lora", "steps", "cfgScale", "aigcArch",
            ]),
            (TroveL10n.t("models.s2.cond.group.typography", fallback: "字体排版"), [
                "fontFamily", "fontStyle", "fontLicense", "fontCjk", "fontActivated",
            ]),
            (TroveL10n.t("models.s2.cond.group.audio", fallback: "音频与音效"), [
                "bpm", "audioKey", "audioLufs", "audioUcs",
            ]),
            (TroveL10n.t("models.s2.cond.group.3d_code_docs", fallback: "3D、代码与文档"), [
                "meshTriangles", "pbrSlots", "codeLang", "pageCount",
            ]),
        ]
    }

    static let supportedProperties: [String] = propertyGroups.flatMap(\.properties)

    static var traitOptions: [(value: String, label: String)] {
        [
            ("animated", TroveL10n.t("models.s2.trait.animated", fallback: "动图 / 动画")),
            ("hdr", TroveL10n.t("models.s2.trait.hdr", fallback: "HDR 高动态")),
            ("wide_gamut", TroveL10n.t("models.s2.trait.wide_gamut", fallback: "广色域")),
            ("camera_raw", TroveL10n.t("models.s2.trait.camera_raw", fallback: "相机 RAW")),
            ("has_alpha", TroveL10n.t("models.s2.trait.has_alpha", fallback: "含透明通道")),
            ("has_gps", TroveL10n.t("models.s2.trait.has_gps", fallback: "含 GPS 定位")),
            ("has_ai_meta", TroveL10n.t("models.s2.trait.has_ai_meta", fallback: "含 AIGC 元数据")),
            ("vector", TroveL10n.t("models.s2.trait.vector", fallback: "矢量图形")),
            ("pixel_art", TroveL10n.t("models.s2.trait.pixel_art", fallback: "像素画")),
            ("tileable", TroveL10n.t("models.s2.trait.tileable", fallback: "无缝贴图")),
            ("multi_artboard", TroveL10n.t("models.s2.trait.multi_artboard", fallback: "多画板")),
            ("raw_jpg_pair", TroveL10n.t("models.s2.trait.raw_jpg_pair", fallback: "RAW+JPG 成对")),
            ("log_color_space", TroveL10n.t("models.s2.trait.log_color_space", fallback: "Log 色彩曲线")),
            ("vfx_overlay", TroveL10n.t("models.s2.trait.vfx_overlay", fallback: "VFX 叠加层")),
            ("interactive_motion", TroveL10n.t("models.s2.trait.interactive_motion", fallback: "交互动效 (Lottie/Rive)")),
            ("image_sequence", TroveL10n.t("models.s2.trait.image_sequence", fallback: "序列帧")),
            ("audio_waveform", TroveL10n.t("models.s2.trait.audio_waveform", fallback: "音频波形")),
            ("audio_stems", TroveL10n.t("models.s2.trait.audio_stems", fallback: "音频分轨")),
            ("has_transcript", TroveL10n.t("models.s2.trait.has_transcript", fallback: "含字幕/转写")),
            ("scene_3d", TroveL10n.t("models.s2.trait.scene_3d", fallback: "3D 场景/模型")),
            ("pbr_material", TroveL10n.t("models.s2.trait.pbr_material", fallback: "PBR 材质套组")),
            ("hdri_360", "360° HDRI"),
            ("lut_3d", "3D LUT"),
            ("variable_font", TroveL10n.t("models.s2.trait.variable_font", fallback: "可变字体")),
            ("font_cjk", TroveL10n.t("models.s2.trait.font_cjk", fallback: "支持 CJK 字符")),
            ("prompt_template", TroveL10n.t("models.s2.trait.prompt_template", fallback: "提示词模板")),
            ("code_snippet", TroveL10n.t("models.s2.trait.code_snippet", fallback: "代码片段")),
            ("ebook_spread", TroveL10n.t("models.s2.trait.ebook_spread", fallback: "电子书 / 漫画")),
            ("archive_inspectable", TroveL10n.t("models.s2.trait.archive_inspectable", fallback: "可透视归档")),
            ("web_bookmark", TroveL10n.t("models.s2.trait.web_bookmark", fallback: "网页书签")),
            ("live_photo", TroveL10n.t("models.s2.trait.live_photo", fallback: "实况照片")),
            ("is_compound", TroveL10n.t("models.s2.trait.is_compound", fallback: "复合资产")),
            ("is_virtual", TroveL10n.t("models.s2.trait.is_virtual", fallback: "虚拟资产")),
        ]
    }

    static let pbrSlotOptions: [(value: String, label: String)] = [
        ("albedo", "Albedo / BaseColor"),
        ("normal", "Normal"),
        ("roughness", "Roughness"),
        ("metallic", "Metallic"),
        ("ao", "Ambient Occlusion (AO)"),
        ("height", "Height / Displacement"),
        ("emissive", "Emissive"),
        ("opacity", "Opacity"),
    ]

    static var linkKindOptions: [(value: String, label: String)] {
        [
            ("prompt_output", TroveL10n.t("models.v095.link.prompt_output", fallback: "提示词产出 (prompt_output)")),
            ("workflow_output", TroveL10n.t("models.v095.link.workflow_output", fallback: "工作流产出 (workflow_output)")),
            ("model_sample", TroveL10n.t("models.v095.link.model_sample", fallback: "模型示例图 (model_sample)")),
            ("book_excerpt", TroveL10n.t("models.v095.link.book_excerpt", fallback: "画册摘页 (book_excerpt)")),
            ("lut_reference", TroveL10n.t("models.v095.link.lut_reference", fallback: "LUT 调色参考 (lut_reference)")),
            ("derived_from", TroveL10n.t("models.v095.link.derived_from", fallback: "衍生来源 (derived_from)")),
            ("related", TroveL10n.t("models.v095.link.related", fallback: "关联参考 (related)")),
        ]
    }

    static func enumOptions(for prop: String) -> [(value: String, label: String)]? {
        switch canonicalProperty(prop) {
        case "eyesClosed":
            return [
                ("true", TroveL10n.t("models.v095.enum.eyes_closed.true", fallback: "闭眼")),
                ("false", TroveL10n.t("models.v095.enum.eyes_closed.false", fallback: "睁眼 / 正常")),
            ]
        case "isUtility":
            return [
                ("true", TroveL10n.t("models.v095.enum.is_utility.true", fallback: "功能性杂图 / 截屏")),
                ("false", TroveL10n.t("models.v095.enum.is_utility.false", fallback: "非杂图 / 创作素材")),
            ]
        case "c2paSource":
            return [
                ("none", TroveL10n.t("models.v095.enum.c2pa.none", fallback: "无 C2PA 凭证")),
                ("camera", TroveL10n.t("models.v095.enum.c2pa.camera", fallback: "相机实拍 (Camera)")),
                ("ai_generated", TroveL10n.t("models.v095.enum.c2pa.ai_generated", fallback: "AI 生成 (AI Generated)")),
                ("edited", TroveL10n.t("models.v095.enum.c2pa.edited", fallback: "后期编辑 (Edited)")),
                ("unknown", TroveL10n.t("models.v095.enum.c2pa.unknown", fallback: "其他签名来源 (Unknown)")),
            ]
        case "triage":
            return [
                ("none", TroveL10n.t("models.s2.enum.triage.none", fallback: "未标记")),
                ("pick", TroveL10n.t("models.s2.enum.triage.pick", fallback: "精选 (Pick)")),
                ("reject", TroveL10n.t("models.s2.enum.triage.reject", fallback: "淘汰 (Reject)")),
            ]
        case "hasGps":
            return [
                ("true", TroveL10n.t("models.s2.enum.gps.true", fallback: "包含 GPS")),
                ("false", TroveL10n.t("models.s2.enum.gps.false", fallback: "不含 GPS")),
            ]
        case "isMissing":
            return [
                ("true", TroveL10n.t("models.s2.enum.missing.true", fallback: "原文件缺失")),
                ("false", TroveL10n.t("models.s2.enum.missing.false", fallback: "原文件正常")),
            ]
        case "aiPrivacy":
            return [
                ("allowed", TroveL10n.t("models.s2.enum.ai_privacy.allowed", fallback: "允许 AI 索引")),
                ("blocked", TroveL10n.t("models.s2.enum.ai_privacy.blocked", fallback: "禁止 AI 索引")),
            ]
        case "hasAudio":
            return [
                ("true", TroveL10n.t("models.s2.enum.audio.true", fallback: "包含音轨")),
                ("false", TroveL10n.t("models.s2.enum.audio.false", fallback: "无音轨")),
            ]
        case "fontStyle":
            return [
                ("sans", TroveL10n.t("models.s2.enum.font_style.sans", fallback: "无衬线 (Sans)")),
                ("serif", TroveL10n.t("models.s2.enum.font_style.serif", fallback: "衬线 (Serif)")),
                ("mono", TroveL10n.t("models.s2.enum.font_style.mono", fallback: "等宽 (Mono)")),
                ("display", TroveL10n.t("models.s2.enum.font_style.display", fallback: "展示 / 标题 (Display)")),
                ("handwriting", TroveL10n.t("models.s2.enum.font_style.handwriting", fallback: "手写 / 书法")),
            ]
        case "fontCjk":
            return [
                ("any", TroveL10n.t("models.s2.enum.font_cjk.any", fallback: "任意 CJK")),
                ("sc", TroveL10n.t("models.s2.enum.font_cjk.sc", fallback: "简体中文 (SC)")),
                ("tc", TroveL10n.t("models.s2.enum.font_cjk.tc", fallback: "繁体中文 (TC)")),
                ("jp", TroveL10n.t("models.s2.enum.font_cjk.jp", fallback: "日文 (JP)")),
                ("kr", TroveL10n.t("models.s2.enum.font_cjk.kr", fallback: "韩文 (KR)")),
                ("none", TroveL10n.t("models.s2.enum.font_cjk.none", fallback: "不含 CJK")),
            ]
        case "aspectRatio":
            return [
                ("16:9", TroveL10n.t("models.s2.enum.aspect.16_9", fallback: "16:9 横屏")),
                ("9:16", TroveL10n.t("models.s2.enum.aspect.9_16", fallback: "9:16 竖屏")),
                ("2.39:1", TroveL10n.t("models.s2.enum.aspect.239_1", fallback: "2.39:1 宽银幕")),
                ("21:9", TroveL10n.t("models.s2.enum.aspect.21_9", fallback: "21:9 超宽")),
                ("1:1", TroveL10n.t("models.s2.enum.aspect.1_1", fallback: "1:1 方形")),
                ("4:3", TroveL10n.t("models.s2.enum.aspect.4_3", fallback: "4:3 传统")),
                ("3:4", TroveL10n.t("models.s2.enum.aspect.3_4", fallback: "3:4 竖版")),
                ("4:5", TroveL10n.t("models.s2.enum.aspect.4_5", fallback: "4:5 社媒竖版")),
                ("other", TroveL10n.t("models.s2.enum.aspect.other", fallback: "其他比例")),
            ]
        case "resolutionTier":
            return [
                ("8k", "8K"),
                ("6k", "6K"),
                ("4k", "4K"),
                ("2k", "2K"),
                ("1080p", "1080p"),
                ("720p", "720p"),
                ("sd", TroveL10n.t("models.s2.enum.res.sd", fallback: "标清 (SD)")),
            ]
        default:
            return nil
        }
    }

    static func canonicalProperty(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed == "ext" ? "type" : trimmed
    }

    static func isNoValueMethod(_ method: String) -> Bool {
        method == "empty" || method == "not-empty" || method == "grayscale"
            || method == "activate" || method == "deactivate"
    }

    static func isSetProperty(_ prop: String) -> Bool {
        switch canonicalProperty(prop) {
        case "tags", "folders", "person", "traits", "lora", "pbrSlots", "linkKind":
            return true
        default:
            return false
        }
    }

    static func isNumericProperty(_ prop: String) -> Bool {
        switch canonicalProperty(prop) {
        case "width", "height", "fileSize", "duration", "iso", "aperture", "focalLength", "shutter",
             "memberCount", "bpm", "steps", "cfgScale", "audioLufs", "meshTriangles", "pageCount",
             "fps", "videoBitrate", "videoBookmarks", "playCount", "lastViewedDays",
             "aestheticScore", "sharpScore", "blurScore", "revisionCount":
            return true
        default:
            return false
        }
    }

    static func isDateProperty(_ prop: String) -> Bool {
        switch canonicalProperty(prop) {
        case "btime", "mtime", "createTime", "timestamp", "takenAt":
            return true
        default:
            return false
        }
    }

    static func methods(for prop: String) -> [String] {
        let p = canonicalProperty(prop)
        if isSetProperty(p) {
            return ["intersection", "union", "equal", "identity", "empty", "not-empty"]
        }
        if isNumericProperty(p) {
            return [">=", "<=", "=", ">", "<", "between"]
        }
        if isDateProperty(p) {
            return ["within", "on", "before", "after", "between"]
        }
        switch p {
        case "rating":
            return ["contain", "equal", "unequal"]
        case "fontActivated":
            return ["activate", "deactivate"]
        case "type", "shape", "domain", "representation", "compoundKind", "subtype",
             "triage", "hasGps", "isMissing", "aiPrivacy", "fontStyle", "fontCjk",
             "aspectRatio", "resolutionTier", "hasAudio",
             "eyesClosed", "isUtility", "c2paSource":
            return ["equal", "unequal"]
        case "color":
            return ["similar", "accuracy", "grayscale"]
        default:
            return ["contain", "uncontain", "equal", "startWith", "endWith", "empty", "not-empty", "regex"]
        }
    }

    static func propertyLabel(_ prop: String) -> String {
        switch canonicalProperty(prop) {
        case "tags": return TroveL10n.t("model.cond.prop.tags", fallback: "标签")
        case "domain": return TroveL10n.t("groupby.domain", fallback: "资产域")
        case "representation": return TroveL10n.t("groupby.representation", fallback: "载体形态")
        case "subtype": return TroveL10n.t("models.s2.prop.subtype", fallback: "资产子类")
        case "traits": return TroveL10n.t("filter.traits", fallback: "特征标志")
        case "compoundKind": return TroveL10n.t("compound.label", fallback: "复合资产类型")
        case "memberCount": return TroveL10n.t("compound.member_count", fallback: "成员数量")
        case "type": return TroveL10n.t("model.cond.prop.type", fallback: "类型 / 扩展名")
        case "rating": return TroveL10n.t("model.sort.star", fallback: "评分")
        case "folders": return TroveL10n.t("model.cond.prop.folders", fallback: "文件夹")
        case "folderName": return TroveL10n.t("model.cond.prop.folder_name", fallback: "文件夹名")
        case "name": return TroveL10n.t("model.sort.name", fallback: "名称")
        case "annotation": return TroveL10n.t("model.cond.prop.annotation", fallback: "注释")
        case "comments": return TroveL10n.t("models.v095.prop.comments", fallback: "评论与时间标记")
        case "url": return TroveL10n.t("model.cond.prop.url", fallback: "来源链接")
        // v0.9.5 AI Quality, VLM & Provenance
        case "aestheticScore": return TroveL10n.t("models.v095.prop.aesthetic_score", fallback: "美学评分")
        case "sharpScore": return TroveL10n.t("models.v095.prop.sharp_score", fallback: "锐度评分")
        case "blurScore": return TroveL10n.t("models.v095.prop.blur_score", fallback: "模糊度")
        case "eyesClosed": return TroveL10n.t("models.v095.prop.eyes_closed", fallback: "闭眼检测")
        case "isUtility": return TroveL10n.t("models.v095.prop.is_utility", fallback: "功能性杂图")
        case "vlmCaption": return TroveL10n.t("models.v095.prop.vlm_caption", fallback: "VLM 画面描述")
        case "vlmStyle": return TroveL10n.t("models.v095.prop.vlm_style", fallback: "VLM 视觉风格")
        case "vlmLighting": return TroveL10n.t("models.v095.prop.vlm_lighting", fallback: "VLM 布光方式")
        case "vlmMood": return TroveL10n.t("models.v095.prop.vlm_mood", fallback: "VLM 氛围情绪")
        case "linkKind": return TroveL10n.t("models.v095.prop.link_kind", fallback: "关联血缘类型")
        case "revisionCount": return TroveL10n.t("models.v095.prop.revision_count", fallback: "历史版本数")
        case "c2paSource": return TroveL10n.t("models.v095.prop.c2pa_source", fallback: "C2PA 内容来源")
        case "camera": return TroveL10n.t("model.cond.prop.camera", fallback: "相机")
        case "lens": return TroveL10n.t("models.s2.prop.lens", fallback: "镜头")
        case "colorSpace": return TroveL10n.t("models.s2.prop.color_space", fallback: "色彩空间")
        case "iso": return "ISO"
        case "aperture": return TroveL10n.t("model.cond.prop.aperture", fallback: "光圈")
        case "focalLength": return TroveL10n.t("model.cond.prop.focal", fallback: "焦距")
        case "shutter": return TroveL10n.t("model.cond.prop.shutter", fallback: "快门")
        case "hasGps": return TroveL10n.t("models.s2.prop.has_gps", fallback: "含 GPS 定位")
        case "width": return TroveL10n.t("model.cond.prop.width", fallback: "宽度")
        case "height": return TroveL10n.t("model.cond.prop.height", fallback: "高度")
        case "fileSize": return TroveL10n.t("model.sort.size", fallback: "文件大小")
        case "duration": return TroveL10n.t("model.sort.duration", fallback: "时长")
        case "btime", "createTime": return TroveL10n.t("model.cond.prop.btime", fallback: "导入日期")
        case "mtime", "timestamp": return TroveL10n.t("model.cond.prop.mtime", fallback: "修改日期")
        case "takenAt": return TroveL10n.t("models.s2.prop.taken_at", fallback: "拍摄日期")
        case "shape": return TroveL10n.t("model.cond.prop.shape", fallback: "比例版式")
        case "color": return TroveL10n.t("model.cond.prop.color", fallback: "色彩")
        case "person": return TroveL10n.t("scope.people", fallback: "人物")
        case "triage": return TroveL10n.t("models.s2.prop.triage", fallback: "审片状态")
        case "isMissing": return TroveL10n.t("models.s2.prop.is_missing", fallback: "原文件缺失")
        case "aiPrivacy": return TroveL10n.t("models.s2.prop.ai_privacy", fallback: "AI 索引权限")
        // Video & Watch
        case "fps": return TroveL10n.t("models.s2.prop.fps", fallback: "帧率 (FPS)")
        case "videoCodec": return TroveL10n.t("models.s2.prop.video_codec", fallback: "视频编码")
        case "aspectRatio": return TroveL10n.t("models.s2.prop.aspect_ratio", fallback: "画面比例")
        case "resolutionTier": return TroveL10n.t("models.s2.prop.resolution_tier", fallback: "分辨率档位")
        case "videoBitrate": return TroveL10n.t("models.s2.prop.video_bitrate", fallback: "视频码率")
        case "hasAudio": return TroveL10n.t("models.s2.prop.has_audio", fallback: "包含音轨")
        case "logProfile": return TroveL10n.t("models.s2.prop.log_profile", fallback: "Log 色彩曲线")
        case "videoBookmarks": return TroveL10n.t("models.s2.prop.video_bookmarks", fallback: "视频标记数")
        case "playCount": return TroveL10n.t("models.s2.prop.play_count", fallback: "观看次数")
        case "lastViewedDays": return TroveL10n.t("models.s2.prop.last_viewed_days", fallback: "距上次观看天数")
        // AIGC
        case "prompt": return TroveL10n.t("models.s2.prop.prompt", fallback: "AI 提示词")
        case "model": return TroveL10n.t("models.s2.prop.model", fallback: "AI 模型")
        case "generator": return TroveL10n.t("models.s2.prop.generator", fallback: "AI 生成器")
        case "sampler": return TroveL10n.t("models.s2.prop.sampler", fallback: "采样器")
        case "seed": return TroveL10n.t("models.s2.prop.seed", fallback: "随机种子")
        case "lora": return "LoRA"
        case "steps": return TroveL10n.t("models.s2.prop.steps", fallback: "AI 步数")
        case "cfgScale": return TroveL10n.t("models.s2.prop.cfg_scale", fallback: "CFG 强度")
        case "aigcArch": return TroveL10n.t("models.s2.prop.aigc_arch", fallback: "AI 模型架构")
        // Typography
        case "fontFamily": return TroveL10n.t("models.s2.prop.font_family", fallback: "字体家族")
        case "fontStyle": return TroveL10n.t("models.s2.prop.font_style", fallback: "字体风格")
        case "fontLicense": return TroveL10n.t("models.s2.prop.font_license", fallback: "字体授权")
        case "fontCjk": return TroveL10n.t("models.s2.prop.font_cjk", fallback: "CJK 覆盖")
        case "fontActivated": return TroveL10n.t("models.s2.prop.font_activated", fallback: "字体激活状态")
        // Audio
        case "bpm": return TroveL10n.t("models.s2.prop.bpm", fallback: "BPM 速度")
        case "audioKey": return TroveL10n.t("models.s2.prop.audio_key", fallback: "音乐调性")
        case "audioLufs": return TroveL10n.t("models.s2.prop.audio_lufs", fallback: "响度 (LUFS)")
        case "audioUcs": return TroveL10n.t("models.s2.prop.audio_ucs", fallback: "UCS 音效分类")
        // 3D / Code / Docs
        case "meshTriangles": return TroveL10n.t("models.s2.prop.mesh_triangles", fallback: "三角面数")
        case "pbrSlots": return TroveL10n.t("models.s2.prop.pbr_slots", fallback: "PBR 通道")
        case "codeLang": return TroveL10n.t("models.s2.prop.code_lang", fallback: "编程语言")
        case "pageCount": return TroveL10n.t("models.s2.prop.page_count", fallback: "文档页数")
        default: return prop
        }
    }

    static func methodLabel(_ method: String) -> String {
        switch method {
        case "equal": return TroveL10n.t("model.cond.op.equal", fallback: "等于")
        case "unequal": return TroveL10n.t("model.cond.op.unequal", fallback: "不等于")
        case "startWith": return TroveL10n.t("model.cond.op.start_with", fallback: "开头是")
        case "endWith": return TroveL10n.t("model.cond.op.end_with", fallback: "结尾是")
        case "contain": return TroveL10n.t("model.cond.op.contain", fallback: "包含 / ≥")
        case "uncontain": return TroveL10n.t("model.cond.op.uncontain", fallback: "不包含")
        case "empty": return TroveL10n.t("model.cond.op.empty", fallback: "为空")
        case "not-empty": return TroveL10n.t("model.cond.op.not_empty", fallback: "不为空")
        case "regex": return TroveL10n.t("model.cond.op.regex", fallback: "正则匹配")
        case "=": return "="
        case ">=": return "≥"
        case "<=": return "≤"
        case ">": return ">"
        case "<": return "<"
        case "between": return TroveL10n.t("model.cond.op.between", fallback: "介于")
        case "on": return TroveL10n.t("model.cond.op.on", fallback: "当天")
        case "before": return TroveL10n.t("model.cond.op.before", fallback: "早于")
        case "after": return TroveL10n.t("model.cond.op.after", fallback: "晚于")
        case "within": return TroveL10n.t("model.cond.op.within", fallback: "最近(天)")
        case "union": return TroveL10n.t("model.cond.op.union", fallback: "包含任一")
        case "intersection": return TroveL10n.t("model.cond.op.intersection", fallback: "全部包含")
        case "identity": return TroveL10n.t("model.cond.op.identity", fallback: "完全不含")
        case "similar": return TroveL10n.t("model.cond.op.similar", fallback: "相近色")
        case "accuracy": return TroveL10n.t("model.cond.op.accuracy", fallback: "精确相近色")
        case "grayscale": return TroveL10n.t("model.color.gray", fallback: "黑白灰")
        case "activate": return TroveL10n.t("models.s2.op.activate", fallback: "已激活")
        case "deactivate": return TroveL10n.t("models.s2.op.deactivate", fallback: "未激活")
        default: return method
        }
    }

    static func defaultRule(for prop: String) -> SmartFolderConditionRule {
        let p = canonicalProperty(prop)
        switch p {
        case "tags":
            return SmartFolderConditionRule(property: "tags", method: "intersection", listValues: [])
        case "folders":
            return SmartFolderConditionRule(property: "folders", method: "union", listValues: [])
        case "person":
            return SmartFolderConditionRule(property: "person", method: "union", listValues: [])
        case "traits":
            return SmartFolderConditionRule(property: "traits", method: "intersection", listValues: ["hdr"])
        case "pbrSlots":
            return SmartFolderConditionRule(property: "pbrSlots", method: "intersection", listValues: ["albedo", "normal"])
        case "linkKind":
            return SmartFolderConditionRule(property: "linkKind", method: "union", listValues: ["model_sample"])
        case "lora":
            return SmartFolderConditionRule(property: "lora", method: "union", listValues: [])
        case "type":
            return SmartFolderConditionRule(property: "type", method: "equal", stringValue: "png")
        case "domain":
            return SmartFolderConditionRule(property: "domain", method: "equal", stringValue: "visual_2d")
        case "representation":
            return SmartFolderConditionRule(property: "representation", method: "equal", stringValue: "atomic")
        case "compoundKind":
            return SmartFolderConditionRule(property: "compoundKind", method: "equal", stringValue: "raw_jpg_pair")
        case "subtype":
            return SmartFolderConditionRule(property: "subtype", method: "equal", stringValue: "")
        case "rating":
            return SmartFolderConditionRule(property: "rating", method: "contain", stringValue: "4")
        case "shape":
            return SmartFolderConditionRule(property: "shape", method: "equal", stringValue: "landscape")
        case "color":
            return SmartFolderConditionRule(property: "color", method: "similar", stringValue: "#007AFF")
        case "fontActivated":
            return SmartFolderConditionRule(property: "fontActivated", method: "activate")
        case "triage":
            return SmartFolderConditionRule(property: "triage", method: "equal", stringValue: "pick")
        case "hasGps", "isMissing", "hasAudio", "eyesClosed", "isUtility":
            return SmartFolderConditionRule(property: p, method: "equal", stringValue: "true")
        case "c2paSource":
            return SmartFolderConditionRule(property: "c2paSource", method: "equal", stringValue: "camera")
        case "aestheticScore":
            return SmartFolderConditionRule(property: "aestheticScore", method: ">=", numberValue: 0.7)
        case "sharpScore":
            return SmartFolderConditionRule(property: "sharpScore", method: ">=", numberValue: 0.7)
        case "blurScore":
            return SmartFolderConditionRule(property: "blurScore", method: "<=", numberValue: 0.3)
        case "revisionCount":
            return SmartFolderConditionRule(property: "revisionCount", method: ">=", numberValue: 1)
        case "aiPrivacy":
            return SmartFolderConditionRule(property: "aiPrivacy", method: "equal", stringValue: "blocked")
        case "fontStyle":
            return SmartFolderConditionRule(property: "fontStyle", method: "equal", stringValue: "sans")
        case "fontCjk":
            return SmartFolderConditionRule(property: "fontCjk", method: "equal", stringValue: "sc")
        case "aspectRatio":
            return SmartFolderConditionRule(property: "aspectRatio", method: "equal", stringValue: "16:9")
        case "resolutionTier":
            return SmartFolderConditionRule(property: "resolutionTier", method: "equal", stringValue: "4k")
        case "width":
            return SmartFolderConditionRule(property: "width", method: ">=", numberValue: 1920)
        case "height":
            return SmartFolderConditionRule(property: "height", method: ">=", numberValue: 1080)
        case "fileSize":
            return SmartFolderConditionRule(property: "fileSize", method: ">=", numberValue: 1, unit: "mb")
        case "duration":
            return SmartFolderConditionRule(property: "duration", method: "<=", numberValue: 30, unit: "s")
        case "videoBitrate":
            return SmartFolderConditionRule(property: "videoBitrate", method: ">=", numberValue: 10, unit: "mbps")
        case "fps":
            return SmartFolderConditionRule(property: "fps", method: ">=", numberValue: 60)
        case "bpm":
            return SmartFolderConditionRule(property: "bpm", method: ">=", numberValue: 120)
        case "audioLufs":
            return SmartFolderConditionRule(property: "audioLufs", method: ">=", numberValue: -14)
        case "meshTriangles":
            return SmartFolderConditionRule(property: "meshTriangles", method: "<=", numberValue: 50000)
        case "pageCount":
            return SmartFolderConditionRule(property: "pageCount", method: ">=", numberValue: 10)
        case "memberCount":
            return SmartFolderConditionRule(property: "memberCount", method: ">=", numberValue: 2)
        case "steps":
            return SmartFolderConditionRule(property: "steps", method: ">=", numberValue: 20)
        case "cfgScale":
            return SmartFolderConditionRule(property: "cfgScale", method: ">=", numberValue: 7)
        case "videoBookmarks", "playCount":
            return SmartFolderConditionRule(property: p, method: ">=", numberValue: 1)
        case "lastViewedDays":
            return SmartFolderConditionRule(property: "lastViewedDays", method: "<=", numberValue: 30)
        case "iso":
            return SmartFolderConditionRule(property: "iso", method: ">=", numberValue: 400)
        case "aperture":
            return SmartFolderConditionRule(property: "aperture", method: "<=", numberValue: 2.8)
        case "focalLength":
            return SmartFolderConditionRule(property: "focalLength", method: ">=", numberValue: 35)
        case "shutter":
            return SmartFolderConditionRule(property: "shutter", method: "<=", numberValue: 0.01)
        case "btime", "mtime", "createTime", "timestamp", "takenAt":
            return SmartFolderConditionRule(property: p, method: "within", numberValue: 30)
        default:
            return SmartFolderConditionRule(property: p, method: "contain", stringValue: "")
        }
    }

    init?(dict: [String: Any]) {
        guard let rawProp = dict["property"] as? String, !rawProp.isEmpty else { return nil }
        let prop = Self.canonicalProperty(rawProp)
        let method = (dict["method"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            ?? Self.methods(for: prop).first
            ?? "contain"
        self.id = UUID()
        self.property = prop
        self.method = method
        self.stringValue = ""
        self.listValues = []
        self.numberValue = 0
        self.numberValueMax = 0
        self.unit = (dict["unit"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        if let val = dict["value"] {
            if let s = val as? String {
                self.stringValue = s
                if Self.isSetProperty(prop), !s.isEmpty {
                    self.listValues = [s]
                }
            } else if let arr = val as? [String] {
                self.listValues = arr
                self.stringValue = arr.joined(separator: ", ")
            } else if let num = val as? NSNumber, !(val is Bool) {
                self.numberValue = num.doubleValue
                self.stringValue = num.stringValue
            } else if let anyArr = val as? [Any] {
                let strs = anyArr.compactMap { $0 as? String }
                if !strs.isEmpty && Self.isSetProperty(prop) {
                    self.listValues = strs
                    self.stringValue = strs.joined(separator: ", ")
                } else {
                    let nums = anyArr.compactMap { elem -> Double? in
                        if elem is Bool { return nil }
                        return (elem as? NSNumber)?.doubleValue
                    }
                    if let first = nums.first {
                        self.numberValue = first
                    }
                    if nums.count >= 2 {
                        self.numberValueMax = nums[1]
                    }
                }
            }
        }
    }

    func toJSONObject() -> [String: Any] {
        let prop = Self.canonicalProperty(property)
        var obj: [String: Any] = [
            "property": prop,
            "method": method,
        ]
        if Self.isNoValueMethod(method) {
            return obj
        }
        if Self.isSetProperty(prop) {
            let vals: [String]
            if !listValues.isEmpty {
                vals = listValues.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            } else {
                vals = TroveFormat.parseTags(stringValue)
            }
            obj["value"] = vals
        } else if Self.isNumericProperty(prop) {
            obj["value"] = [numberValue, numberValueMax]
            if prop == "fileSize" {
                let u = (unit == "kb" || unit == "mb") ? unit! : "mb"
                obj["unit"] = u
            } else if prop == "duration" {
                let u = (unit == "s" || unit == "m" || unit == "h") ? unit! : "s"
                obj["unit"] = u
            } else if prop == "videoBitrate" {
                let u = (unit == "mbps" || unit == "kbps") ? unit! : "mbps"
                obj["unit"] = u
            }
        } else if Self.isDateProperty(prop) {
            if method == "within" {
                obj["value"] = [max(1, Int(numberValue.rounded()))]
            } else {
                obj["value"] = [numberValue, numberValueMax]
            }
        } else if prop == "type" {
            let clean = stringValue
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .lowercased()
            obj["value"] = clean
        } else if prop == "rating" {
            let clean = stringValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            obj["value"] = (clean.isEmpty || clean == "0") ? "none" : clean
        } else {
            obj["value"] = stringValue
        }
        return obj
    }
}

struct SmartFolderConditionGroup: Identifiable, Hashable, Sendable {
    var id: UUID
    var match: String
    var rules: [SmartFolderConditionRule]
    var negated: Bool

    init(
        id: UUID = UUID(),
        match: String = "AND",
        rules: [SmartFolderConditionRule] = [],
        negated: Bool = false
    ) {
        self.id = id
        self.match = (match.uppercased() == "OR") ? "OR" : "AND"
        self.rules = rules
        self.negated = negated
    }

    init?(dict: [String: Any]) {
        guard let rawRules = dict["rules"] as? [[String: Any]] else { return nil }
        let parsedRules = rawRules.compactMap(SmartFolderConditionRule.init(dict:))
        guard !parsedRules.isEmpty else { return nil }
        let rawMatch = (dict["match"] as? String)?.uppercased() ?? "AND"
        let rawBool = (dict["boolean"] as? String)?.uppercased()
        self.id = UUID()
        self.match = (rawMatch == "OR") ? "OR" : "AND"
        self.rules = parsedRules
        self.negated = (rawBool == "FALSE")
    }

    func toJSONObject() -> [String: Any] {
        var obj: [String: Any] = [
            "match": (match.uppercased() == "OR") ? "OR" : "AND",
            "rules": rules.map { $0.toJSONObject() },
        ]
        if negated {
            obj["boolean"] = "FALSE"
        }
        return obj
    }
}

enum BatchRenameMode: String, CaseIterable, Identifiable, Hashable, Sendable {
    case affixAndReplace
    case sequenceTemplate

    var id: String { rawValue }

    var label: String {
        switch self {
        case .affixAndReplace: return TroveL10n.t("model.rename.affix", fallback: "前后缀与查找替换")
        case .sequenceTemplate: return TroveL10n.t("model.rename.seq", fallback: "序号模板编号")
        }
    }
}

enum BatchRenameCaseTransform: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case none
    case lowercase
    case uppercase
    case titleCase

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return TroveL10n.t("model.case.none", fallback: "保持原样")
        case .lowercase: return TroveL10n.t("model.case.lower", fallback: "全部小写")
        case .uppercase: return TroveL10n.t("model.case.upper", fallback: "全部大写")
        case .titleCase: return TroveL10n.t("model.case.title", fallback: "首字母大写")
        }
    }

    func apply(to text: String) -> String {
        switch self {
        case .none: return text
        case .lowercase: return text.lowercased()
        case .uppercase: return text.uppercased()
        case .titleCase: return text.localizedCapitalized
        }
    }
}

struct BatchRenameRequest: Equatable, Hashable, Sendable {
    var mode: BatchRenameMode
    var prefix: String
    var suffix: String
    var findText: String
    var replaceText: String
    var useRegex: Bool
    var caseSensitive: Bool
    var enableNumbering: Bool
    var startNumber: Int
    var digits: Int
    var template: String
    var renameDiskFile: Bool
    var caseTransform: BatchRenameCaseTransform

    init(
        mode: BatchRenameMode = .affixAndReplace,
        prefix: String = "",
        suffix: String = "",
        findText: String = "",
        replaceText: String = "",
        useRegex: Bool = false,
        caseSensitive: Bool = false,
        enableNumbering: Bool = false,
        startNumber: Int = 1,
        digits: Int = 3,
        template: String = "{name}_{n}",
        renameDiskFile: Bool = false,
        caseTransform: BatchRenameCaseTransform = .none
    ) {
        self.mode = mode
        self.prefix = prefix
        self.suffix = suffix
        self.findText = findText
        self.replaceText = replaceText
        self.useRegex = useRegex
        self.caseSensitive = caseSensitive
        self.enableNumbering = enableNumbering
        self.startNumber = startNumber
        self.digits = digits
        self.template = template
        self.renameDiskFile = renameDiskFile
        self.caseTransform = caseTransform
    }
}

struct BatchRenamePreviewRow: Identifiable, Equatable, Hashable, Sendable {
    let id: String
    let oldName: String
    let newName: String
    let ext: String
    let changed: Bool
    let conflict: String?

    var isValid: Bool { conflict == nil }
}

struct MissingItemEntry: Identifiable, Hashable, Sendable {
    let id: String
    let itemIdx: UInt32
    let name: String
    let ext: String
    let expectedPath: String
    let size: Int64
}

struct MissingRelinkResult: Equatable, Hashable, Sendable {
    let itemId: String
    let newPath: String
    let succeeded: Bool
    let message: String?
}

struct LibrarySnapshotResult: Equatable, Hashable, Sendable {
    let path: String
    let bytes: UInt64
    let libraryId: String
    let mode: String
}

struct LibraryHealthCheckResult: Equatable, Sendable {
    let ok: Bool
    let schemaVersion: Int
    let quickCheckOk: Bool
    let quickCheckMessages: [String]
    let foreignKeyViolations: Int
    let assetCount: Int
    let missingAssets: Int
    let orphanMediaCount: Int
    let dbSizeBytes: UInt64
    let freelistBytes: UInt64
    let syncConflictFiles: [String]
}

struct LibraryCompactResult: Equatable, Sendable {
    let beforeBytes: UInt64
    let afterBytes: UInt64
    let freedBytes: UInt64
    let prunedUndoEntries: Int
}

struct XmpSyncResult: Equatable, Sendable {
    let direction: String
    let scanned: Int
    let imported: Int
    let exported: Int
    let errors: [String]
}

struct VirtualMaterializeResult: Equatable, Sendable {
    let id: String
    let payloadKind: String
    let files: [String]
}

enum FolderOrderByOption: String, CaseIterable, Identifiable, Sendable {
    case global = "GLOBAL"
    case manual = "MANUAL"
    case name = "NAME"
    case fileSize = "FILESIZE"
    case btime = "BTIME"
    case mtime = "MTIME"
    case ext = "EXT"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .global: return TroveL10n.t("model.folder_sort.global", fallback: "跟随全局排序")
        case .manual: return TroveL10n.t("model.folder_sort.manual", fallback: "手动排序")
        case .name: return TroveL10n.t("model.sort.name", fallback: "名称")
        case .fileSize: return TroveL10n.t("model.sort.size", fallback: "文件大小")
        case .btime: return TroveL10n.t("model.sort.btime", fallback: "导入时间")
        case .mtime: return TroveL10n.t("model.sort.mtime", fallback: "修改时间")
        case .ext: return TroveL10n.t("model.sort.ext", fallback: "格式类型")
        }
    }
}

enum BatchSheetRoute: Identifiable, Hashable, Equatable, Sendable {
    case duplicates
    case export(itemIds: [String]?)
    case tagManager
    case batchRename
    case smartFolderEditor(editingId: String?)
    case maintenance
    case syncConflict
    case cloudMove

    var id: String {
        switch self {
        case .duplicates:
            return "duplicates"
        case .export(let ids):
            if let ids {
                return "export:\(ids.count):\(ids.first ?? "")"
            }
            return "export:selection"
        case .tagManager:
            return "tagManager"
        case .batchRename:
            return "batchRename"
        case .smartFolderEditor(let id):
            return "smartFolderEditor:\(id ?? "new")"
        case .maintenance:
            return "maintenance"
        case .syncConflict:
            return "syncConflict"
        case .cloudMove:
            return "cloudMove"
        }
    }
}

// MARK: - Privacy Firewall & MCP 2.0 Client Configuration Models

struct PrivacyFirewallStats: Equatable, Sendable {
    let mcpHiddenFolderCount: Int
    let aiBlockedFolderCount: Int
    let mcpHiddenAssetCount: Int
    let aiBlockedAssetCount: Int
    let totalAliveAssets: Int

    static let empty = PrivacyFirewallStats(
        mcpHiddenFolderCount: 0,
        aiBlockedFolderCount: 0,
        mcpHiddenAssetCount: 0,
        aiBlockedAssetCount: 0,
        totalAliveAssets: 0
    )

    var hasAnyRestriction: Bool {
        mcpHiddenFolderCount > 0 || aiBlockedFolderCount > 0 || mcpHiddenAssetCount > 0 || aiBlockedAssetCount > 0
    }
}

enum MCPWritePolicy: String, CaseIterable, Identifiable, Codable, Sendable {
    case readOnly = "read_only"
    case allowWrite = "allow_write"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .readOnly:
            return TroveL10n.t("model.mcp.readonly_full", fallback: "只读安全模式")
        case .allowWrite:
            return TroveL10n.t("model.mcp.allow_write_full", fallback: "允许写入（默认 dry_run 预览 + 可撤销）")
        }
    }

    var shortLabel: String {
        switch self {
        case .readOnly: return TroveL10n.t("model.mcp.readonly_short", fallback: "只读安全")
        case .allowWrite: return TroveL10n.t("model.mcp.allow_write_short", fallback: "允许写入")
        }
    }

    var allowsWrite: Bool {
        self == .allowWrite
    }

    var detailDescription: String {
        switch self {
        case .readOnly:
            return TroveL10n.t("model.mcp.readonly_desc", fallback: "AI 客户端仅可检索、阅读元数据/OCR/人物/色彩/语义，彻底禁止任何修改或删除。")
        case .allowWrite:
            return TroveL10n.t("model.mcp.allow_write_desc", fallback: "开放受控写工具（含 item_update / 批注 / 标签 / 文件夹归档），默认 dry_run 预览并支持 SQLite 真撤销。")
        }
    }
}

enum MCPConfigFormat: String, Sendable {
    case json
    case toml
}

enum MCPClientKind: String, CaseIterable, Identifiable, Sendable {
    case claudeDesktop
    case cursor
    case vsCode
    case windsurf
    case claudeCode
    case codexCLI
    case antigravity
    case raycast

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .claudeDesktop: return "Claude Desktop"
        case .cursor: return "Cursor"
        case .vsCode: return "VS Code"
        case .windsurf: return "Windsurf"
        case .claudeCode: return "Claude Code"
        case .codexCLI: return "Codex CLI"
        case .antigravity: return "Antigravity"
        case .raycast: return "Raycast"
        }
    }

    var sfSymbol: String {
        switch self {
        case .claudeDesktop: return "sparkles.rectangle.stack"
        case .cursor: return "cursorarrow.rays"
        case .vsCode: return "chevron.left.forwardslash.chevron.right"
        case .windsurf: return "wind"
        case .claudeCode: return "terminal"
        case .codexCLI: return "terminal.fill"
        case .antigravity: return "cpu"
        case .raycast: return "bolt.circle"
        }
    }

    var configFormat: MCPConfigFormat {
        switch self {
        case .codexCLI:
            return .toml
        case .claudeDesktop, .cursor, .vsCode, .windsurf, .claudeCode, .antigravity, .raycast:
            return .json
        }
    }

    var jsonServersRootKey: String {
        switch self {
        case .vsCode:
            return "servers"
        case .claudeDesktop, .cursor, .windsurf, .claudeCode, .codexCLI, .antigravity, .raycast:
            return "mcpServers"
        }
    }

    var includesStdioTypeField: Bool {
        self == .vsCode
    }

    var defaultConfigURL: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch self {
        case .claudeDesktop:
            return home
                .appendingPathComponent("Library/Application Support/Claude/claude_desktop_config.json")
        case .cursor:
            return home
                .appendingPathComponent(".cursor/mcp.json")
        case .vsCode:
            return home
                .appendingPathComponent("Library/Application Support/Code/User/mcp.json")
        case .windsurf:
            return home
                .appendingPathComponent(".codeium/windsurf/mcp_config.json")
        case .claudeCode:
            return home
                .appendingPathComponent(".claude.json")
        case .codexCLI:
            return home
                .appendingPathComponent(".codex/config.toml")
        case .antigravity:
            return home
                .appendingPathComponent(".gemini/antigravity/mcp_config.json")
        case .raycast:
            return home
                .appendingPathComponent("Library/Application Support/com.raycast.macos/mcp-config.json")
        }
    }

    var displayConfigPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let full = defaultConfigURL.path
        if full.hasPrefix(home) {
            return "~" + full.dropFirst(home.count)
        }
        return full
    }

    var usageNote: String {
        switch self {
        case .claudeDesktop:
            return TroveL10n.t("model.mcp.note.claude_desktop", fallback: "写入后重启 Claude Desktop 即可在工具栏看到 Trove MCP 2.0 工具集。")
        case .cursor:
            return TroveL10n.t("model.mcp.note.cursor", fallback: "写入全局 ~/.cursor/mcp.json，重启或在 Cursor Settings → MCP 中刷新即可生效。")
        case .vsCode:
            return TroveL10n.t("models.s2.mcp.note.vscode", fallback: "写入 VS Code 用户级 mcp.json（使用 servers 根节点与 type: stdio），重启或重载窗口即可在 Copilot Chat 中启用 Trove MCP 工具集。")
        case .windsurf:
            return TroveL10n.t("models.s2.mcp.note.windsurf", fallback: "写入全局 ~/.codeium/windsurf/mcp_config.json 的 mcpServers，重启 Windsurf 或在 Cascade MCP 面板刷新即可生效。")
        case .claudeCode:
            return TroveL10n.t("model.mcp.note.claude_code", fallback: "写入用户级 ~/.claude.json 的 mcpServers（保留所有已有项目与 MCP 配置，且永不覆盖首次生成的原始 .bak 备份）。")
        case .codexCLI:
            return TroveL10n.t("models.s2.mcp.note.codex", fallback: "写入 ~/.codex/config.toml 的 [mcp_servers.trove] 配置段（保留其余配置并生成 .bak 备份），也可直接复制下方 TOML 片段或入口命令。")
        case .antigravity:
            return TroveL10n.t("model.mcp.note.antigravity", fallback: "写入 ~/.gemini/antigravity/mcp_config.json 的 mcpServers，重启或刷新 MCP 服务列表即可生效。")
        case .raycast:
            return TroveL10n.t("model.mcp.note.raycast", fallback: "写入 Raycast MCP 配置并支持一键复制 JSON，也可在 Raycast「Install Server」中直接粘贴导入。")
        }
    }
}

enum MCPExecutablePathWarningKind: Equatable, Sendable {
    case appTranslocation
    case mountedVolume
    case downloadsFolder
}

struct MCPExecutablePathResolution: Equatable, Sendable {
    let effectivePath: String
    let runningBundlePath: String
    let warningKind: MCPExecutablePathWarningKind?
    let substitutedInstalledApp: Bool

    var isFragileRunningLocation: Bool {
        warningKind != nil
    }

    var warningMessage: String? {
        guard let warningKind else { return nil }
        let reason: String
        switch warningKind {
        case .appTranslocation:
            reason = TroveL10n.t("model.mcp.warn.translocation", fallback: "当前正从系统临时隔离路径（App Translocation）运行")
        case .mountedVolume:
            reason = TroveL10n.t("model.mcp.warn.volume", fallback: "当前正从挂载的磁盘映像或外置卷（/Volumes/…）运行")
        case .downloadsFolder:
            reason = TroveL10n.t("model.mcp.warn.downloads", fallback: "当前正从「下载」文件夹（~/Downloads/）直接运行")
        }
        if substitutedInstalledApp {
            return TroveL10n.f("model.mcp.warn.substituted", fallback: "%@。已自动优先使用 /Applications 中已安装的稳定入口（%@）；建议始终从「应用程序」启动 Trove。", reason, effectivePath)
        }
        return TroveL10n.f("model.mcp.warn.move_app", fallback: "%@，直接写入配置会在卸载镜像或重启后失效。请先将 Trove 移至「应用程序（/Applications）」并重新打开，再执行写入。", reason)
    }
}

struct MCPConfigRemoveResult: Equatable, Sendable {
    let configURL: URL
    let backupURL: URL?
    let removed: Bool
    let preservedOtherServers: [String]
}

struct MCPEntrypointTestResult: Equatable, Sendable {
    let ok: Bool
    let serverName: String?
    let serverVersion: String?
    let toolCount: Int
    let elapsedMs: Int
    let message: String
    let isPermissionDeniedHint: Bool
}

enum MCPConfigBackupPolicy {
    /// Returns a non-destructive backup URL next to `targetURL`.
    /// Preserves the original `<file>.bak` forever once created, generating timestamped
    /// `<file>.<yyyyMMdd-HHmmss>.bak` backups on subsequent modifications.
    static func nextBackupURL(for targetURL: URL, now: Date = Date()) -> URL {
        let fm = FileManager.default
        let baseBak = URL(fileURLWithPath: targetURL.path + ".bak")
        if !fm.fileExists(atPath: baseBak.path) {
            return baseBak
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: now)
        var candidate = URL(fileURLWithPath: "\(targetURL.path).\(stamp).bak")
        var seq = 2
        while fm.fileExists(atPath: candidate.path) {
            candidate = URL(fileURLWithPath: "\(targetURL.path).\(stamp)-\(seq).bak")
            seq += 1
        }
        return candidate
    }
}
