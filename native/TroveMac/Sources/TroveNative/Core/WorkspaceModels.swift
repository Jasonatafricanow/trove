import Foundation

enum GroupByMode: String, CaseIterable, Identifiable, Codable {
    case none
    case folder
    case tag
    case person
    case rating
    case color
    case format
    case shape
    case date
    case size
    case resolution
    case domain
    case representation
    case subtype

    var id: String { rawValue }

    /// Matches `TroveGroupBy` / `group_by_code_str` in `trove-ffi`.
    var ffiCode: UInt8 {
        switch self {
        case .none: return 0
        case .folder: return 1
        case .tag: return 2
        case .person: return 3
        case .rating: return 4
        case .color: return 5
        case .format: return 6
        case .shape: return 7
        case .date: return 8
        case .size: return 9
        case .resolution: return 10
        case .domain: return 11
        case .representation: return 12
        case .subtype: return 13
        }
    }

    var label: String {
        switch self {
        case .none: return "不分组"
        case .folder: return "文件夹"
        case .tag: return "标签"
        case .person: return "人物"
        case .rating: return "评分"
        case .color: return "色彩"
        case .format: return "格式"
        case .shape: return "比例版式"
        case .date: return "导入日期"
        case .size: return "文件大小"
        case .resolution: return "分辨率"
        case .domain: return TroveL10n.t("groupby.domain", fallback: "资产域")
        case .representation: return TroveL10n.t("groupby.representation", fallback: "载体形态")
        case .subtype: return TroveL10n.t("groupby.subtype", fallback: "细分类型")
        }
    }
}

enum CheckerboardMode: String, CaseIterable, Identifiable, Codable {
    case auto
    case always
    case never

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return "智能检测"
        case .always: return "总是显示"
        case .never: return "隐藏"
        }
    }
}

enum TriageFlag: Int, Codable, CaseIterable, Identifiable, Hashable {
    case none = 0
    case pick = 1
    case reject = 2

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .none: return "未标记"
        case .pick: return "精选 (Pick)"
        case .reject: return "淘汰 (Reject)"
        }
    }

    var shortBadge: String {
        switch self {
        case .none: return ""
        case .pick: return "P"
        case .reject: return "X"
        }
    }
}

enum CanvasSpacingPreset: String, CaseIterable, Identifiable {
    case compact
    case standard
    case loose

    var id: String { rawValue }

    var label: String {
        switch self {
        case .compact: return "紧凑"
        case .standard: return "适中"
        case .loose: return "宽松"
        }
    }

    var gapX: Double {
        switch self {
        case .compact: return 6
        case .standard: return 12
        case .loose: return 20
        }
    }

    var gapY: Double {
        switch self {
        case .compact: return 8
        case .standard: return 14
        case .loose: return 24
        }
    }
}

/// Single source of truth for canvas layout, card metrics, and overlay display options.
struct CanvasDisplayOptions: Codable, Equatable {
    var cardWidth: Double = 216
    var gapX: Double = 12
    var gapY: Double = 14
    var cornerRadius: Double = 10
    var layoutModeRaw: UInt8 = WallLayoutMode.masonry.rawValue
    var fitModeRaw: String = GridFitMode.fit.rawValue
    var groupBy: GroupByMode = .none
    var collapseStacks: Bool = true
    var collapseCompounds: Bool = true
    var showCompoundBadge: Bool = true
    var enableAnimations: Bool = true
    var enableVideoSkimming: Bool = true
    var enableHoverLivePlayback: Bool = true
    var enableAudioHoverPreview: Bool = true
    var audioHoverVolume: Float = 0.75
    var audioHoverRequireModifier: Bool = false
    var hdrDisplayModeRaw: String = WallHDRDisplayMode.auto.rawValue
    var checkerboardMode: CheckerboardMode = .auto

    var showName: Bool = false
    var nameLines: Int = 1
    var showStarBadge: Bool = true
    var showTriageBadge: Bool = true
    var showFormatBadge: Bool = true
    var showCloudBadge: Bool = true
    var showDimensions: Bool = false
    var showFileSize: Bool = false

    enum CodingKeys: String, CodingKey {
        case cardWidth, gapX, gapY, cornerRadius, layoutModeRaw, fitModeRaw, groupBy
        case collapseStacks, collapseCompounds, showCompoundBadge
        case enableAnimations, enableVideoSkimming, enableHoverLivePlayback
        case enableAudioHoverPreview, audioHoverVolume, audioHoverRequireModifier
        case hdrDisplayModeRaw, checkerboardMode
        case showName, nameLines, showStarBadge, showTriageBadge, showFormatBadge, showCloudBadge, showDimensions, showFileSize
    }

    init() {}

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        cardWidth = (try? c.decodeIfPresent(Double.self, forKey: .cardWidth)) ?? 216
        gapX = (try? c.decodeIfPresent(Double.self, forKey: .gapX)) ?? 12
        gapY = (try? c.decodeIfPresent(Double.self, forKey: .gapY)) ?? 14
        cornerRadius = (try? c.decodeIfPresent(Double.self, forKey: .cornerRadius)) ?? 10
        layoutModeRaw = (try? c.decodeIfPresent(UInt8.self, forKey: .layoutModeRaw)) ?? WallLayoutMode.masonry.rawValue
        fitModeRaw = (try? c.decodeIfPresent(String.self, forKey: .fitModeRaw)) ?? GridFitMode.fit.rawValue
        groupBy = (try? c.decodeIfPresent(GroupByMode.self, forKey: .groupBy)) ?? .none
        collapseStacks = (try? c.decodeIfPresent(Bool.self, forKey: .collapseStacks)) ?? true
        collapseCompounds = (try? c.decodeIfPresent(Bool.self, forKey: .collapseCompounds)) ?? true
        showCompoundBadge = (try? c.decodeIfPresent(Bool.self, forKey: .showCompoundBadge)) ?? true
        enableAnimations = (try? c.decodeIfPresent(Bool.self, forKey: .enableAnimations)) ?? true
        enableVideoSkimming = (try? c.decodeIfPresent(Bool.self, forKey: .enableVideoSkimming)) ?? true
        enableHoverLivePlayback = (try? c.decodeIfPresent(Bool.self, forKey: .enableHoverLivePlayback)) ?? true
        enableAudioHoverPreview = (try? c.decodeIfPresent(Bool.self, forKey: .enableAudioHoverPreview)) ?? true
        audioHoverVolume = max(0.0, min(1.0, (try? c.decodeIfPresent(Float.self, forKey: .audioHoverVolume)) ?? 0.75))
        audioHoverRequireModifier = (try? c.decodeIfPresent(Bool.self, forKey: .audioHoverRequireModifier)) ?? false
        hdrDisplayModeRaw = (try? c.decodeIfPresent(String.self, forKey: .hdrDisplayModeRaw)) ?? WallHDRDisplayMode.auto.rawValue
        checkerboardMode = (try? c.decodeIfPresent(CheckerboardMode.self, forKey: .checkerboardMode)) ?? .auto
        showName = (try? c.decodeIfPresent(Bool.self, forKey: .showName)) ?? false
        nameLines = (try? c.decodeIfPresent(Int.self, forKey: .nameLines)) ?? 1
        showStarBadge = (try? c.decodeIfPresent(Bool.self, forKey: .showStarBadge)) ?? true
        showTriageBadge = (try? c.decodeIfPresent(Bool.self, forKey: .showTriageBadge)) ?? true
        showFormatBadge = (try? c.decodeIfPresent(Bool.self, forKey: .showFormatBadge)) ?? true
        showCloudBadge = (try? c.decodeIfPresent(Bool.self, forKey: .showCloudBadge)) ?? true
        showDimensions = (try? c.decodeIfPresent(Bool.self, forKey: .showDimensions)) ?? false
        showFileSize = (try? c.decodeIfPresent(Bool.self, forKey: .showFileSize)) ?? false
    }

    var hdrDisplayMode: WallHDRDisplayMode {
        get { WallHDRDisplayMode(rawValue: hdrDisplayModeRaw) ?? .auto }
        set { hdrDisplayModeRaw = newValue.rawValue }
    }

    var layoutMode: WallLayoutMode {
        get { WallLayoutMode(rawValue: layoutModeRaw) ?? .masonry }
        set { layoutModeRaw = newValue.rawValue }
    }

    var fitMode: GridFitMode {
        get { GridFitMode(rawValue: fitModeRaw) ?? .fit }
        set { fitModeRaw = newValue.rawValue }
    }

    var showCaptions: Bool {
        get { showName || showDimensions || showFileSize }
        set {
            showName = newValue
            if !newValue {
                showDimensions = false
                showFileSize = false
            }
        }
    }

    var captionHeight: Float {
        var h: Float = 0
        if showName {
            h += (nameLines >= 2 ? 32 : 18)
        }
        if showDimensions || showFileSize {
            h += 14
        }
        return h > 0 ? (h + 6) : 0
    }

    private static let defaultsKey = "trove.v07.canvasDisplayOptions"

    static func load() -> CanvasDisplayOptions {
        let ud = UserDefaults.standard
        if let data = ud.data(forKey: defaultsKey),
           let dec = try? JSONDecoder().decode(CanvasDisplayOptions.self, from: data)
        {
            return dec
        }
        // One-time migration from legacy individual keys if present.
        var migrated = CanvasDisplayOptions()
        if let rawLayout = ud.object(forKey: "trove.layoutMode") as? Int,
           let mode = WallLayoutMode(rawValue: UInt8(clamping: rawLayout))
        {
            migrated.layoutMode = mode
        }
        let legacyW = ud.float(forKey: "trove.cardWidth")
        if legacyW >= 64 && legacyW <= 2600 {
            migrated.cardWidth = Double(legacyW)
        }
        if let rawFit = ud.string(forKey: "trove.gridFitMode"),
           let fit = GridFitMode(rawValue: rawFit)
        {
            migrated.fitMode = fit
        }
        if ud.object(forKey: "trove.showCaptions") != nil {
            migrated.showName = ud.bool(forKey: "trove.showCaptions")
        }
        return migrated
    }

    func save() {
        if let data = try? JSONEncoder().encode(self) {
            UserDefaults.standard.set(data, forKey: Self.defaultsKey)
        }
    }
}

struct AssetStack: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var leadItemId: String
    var memberIds: [String]
}

struct ExclusiveFolderGroup: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var folderIds: [String]
}

struct FolderBlueprint: Codable, Equatable {
    var autoTags: [String] = []
    var autoStar: Int? = nil
    var autoTriage: TriageFlag? = nil

    enum CodingKeys: String, CodingKey {
        case autoTags, autoStar, autoTriage
    }

    init(autoTags: [String] = [], autoStar: Int? = nil, autoTriage: TriageFlag? = nil) {
        self.autoTags = autoTags
        self.autoStar = autoStar
        self.autoTriage = autoTriage
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.autoTags = (try? c.decodeIfPresent([String].self, forKey: .autoTags)) ?? []
        self.autoStar = try? c.decodeIfPresent(Int.self, forKey: .autoStar)
        self.autoTriage = try? c.decodeIfPresent(TriageFlag.self, forKey: .autoTriage)
    }
}

struct AutoTriageRule: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var enabled: Bool = true
    var extMatch: String = ""
    var minWidth: Int = 0
    var maxSizeMB: Double = 0
    var minStar: Int = 0
    var targetFolderId: String = ""
    var addTags: [String] = []
    var setTriage: TriageFlag? = nil
    var autoOnIngest: Bool = false
    var autoOnWatch: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, name, enabled, extMatch, minWidth, maxSizeMB, minStar, targetFolderId, addTags, setTriage
        case autoOnIngest, autoOnWatch
    }

    init(
        id: String,
        name: String,
        enabled: Bool = true,
        extMatch: String = "",
        minWidth: Int = 0,
        maxSizeMB: Double = 0,
        minStar: Int = 0,
        targetFolderId: String = "",
        addTags: [String] = [],
        setTriage: TriageFlag? = nil,
        autoOnIngest: Bool = false,
        autoOnWatch: Bool = false
    ) {
        self.id = id
        self.name = name
        self.enabled = enabled
        self.extMatch = extMatch
        self.minWidth = minWidth
        self.maxSizeMB = maxSizeMB
        self.minStar = minStar
        self.targetFolderId = targetFolderId
        self.addTags = addTags
        self.setTriage = setTriage
        self.autoOnIngest = autoOnIngest
        self.autoOnWatch = autoOnWatch
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        self.enabled = (try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? true
        self.extMatch = (try? c.decodeIfPresent(String.self, forKey: .extMatch)) ?? ""
        self.minWidth = (try? c.decodeIfPresent(Int.self, forKey: .minWidth)) ?? 0
        self.maxSizeMB = (try? c.decodeIfPresent(Double.self, forKey: .maxSizeMB)) ?? 0
        self.minStar = (try? c.decodeIfPresent(Int.self, forKey: .minStar)) ?? 0
        self.targetFolderId = (try? c.decodeIfPresent(String.self, forKey: .targetFolderId)) ?? ""
        self.addTags = (try? c.decodeIfPresent([String].self, forKey: .addTags)) ?? []
        self.setTriage = try? c.decodeIfPresent(TriageFlag.self, forKey: .setTriage)
        self.autoOnIngest = (try? c.decodeIfPresent(Bool.self, forKey: .autoOnIngest)) ?? false
        self.autoOnWatch = (try? c.decodeIfPresent(Bool.self, forKey: .autoOnWatch)) ?? false
    }
}

enum MoodboardNodeKind: String, Codable, CaseIterable, Hashable, Sendable {
    case image
    case note
    case frame
    case swatch
    case pageExcerpt
}

struct MoodboardNode: Codable, Identifiable, Equatable {
    var id: String
    var itemId: String
    var x: Double
    var y: Double
    var w: Double
    var h: Double
    var zIndex: Int
    var note: String = ""
    var kind: MoodboardNodeKind = .image
    var rotation: Double = 0
    var locked: Bool = false
    var aspectLocked: Bool = true
    var colorHex: String = ""
    var title: String = ""
    var excerptImagePath: String? = nil
    var sourcePageNumber: Int? = nil

    enum CodingKeys: String, CodingKey {
        case id, itemId, x, y, w, h, zIndex, note
        case kind, rotation, locked, aspectLocked, colorHex, title
        case excerptImagePath, sourcePageNumber
    }

    init(
        id: String,
        itemId: String,
        x: Double,
        y: Double,
        w: Double,
        h: Double,
        zIndex: Int,
        note: String = "",
        kind: MoodboardNodeKind = .image,
        rotation: Double = 0,
        locked: Bool = false,
        aspectLocked: Bool = true,
        colorHex: String = "",
        title: String = "",
        excerptImagePath: String? = nil,
        sourcePageNumber: Int? = nil
    ) {
        self.id = id
        self.itemId = itemId
        self.x = x
        self.y = y
        self.w = w
        self.h = h
        self.zIndex = zIndex
        self.note = note
        self.kind = kind
        self.rotation = rotation
        self.locked = locked
        self.aspectLocked = aspectLocked
        self.colorHex = colorHex
        self.title = title
        self.excerptImagePath = excerptImagePath
        self.sourcePageNumber = sourcePageNumber
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.itemId = (try? c.decodeIfPresent(String.self, forKey: .itemId)) ?? ""
        self.x = (try? c.decodeIfPresent(Double.self, forKey: .x)) ?? 0
        self.y = (try? c.decodeIfPresent(Double.self, forKey: .y)) ?? 0
        self.w = (try? c.decodeIfPresent(Double.self, forKey: .w)) ?? 200
        self.h = (try? c.decodeIfPresent(Double.self, forKey: .h)) ?? 200
        self.zIndex = (try? c.decodeIfPresent(Int.self, forKey: .zIndex)) ?? 0
        self.note = (try? c.decodeIfPresent(String.self, forKey: .note)) ?? ""
        self.kind = (try? c.decodeIfPresent(MoodboardNodeKind.self, forKey: .kind)) ?? .image
        self.rotation = (try? c.decodeIfPresent(Double.self, forKey: .rotation)) ?? 0
        self.locked = (try? c.decodeIfPresent(Bool.self, forKey: .locked)) ?? false
        self.aspectLocked = (try? c.decodeIfPresent(Bool.self, forKey: .aspectLocked)) ?? true
        self.colorHex = (try? c.decodeIfPresent(String.self, forKey: .colorHex)) ?? ""
        self.title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        self.excerptImagePath = try? c.decodeIfPresent(String.self, forKey: .excerptImagePath)
        self.sourcePageNumber = try? c.decodeIfPresent(Int.self, forKey: .sourcePageNumber)
    }
}

struct MoodboardDoc: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var items: [MoodboardNode]
    var updatedAt: TimeInterval = Date().timeIntervalSince1970

    enum CodingKeys: String, CodingKey {
        case id, name, items, updatedAt
    }

    init(
        id: String,
        name: String,
        items: [MoodboardNode],
        updatedAt: TimeInterval = Date().timeIntervalSince1970
    ) {
        self.id = id
        self.name = name
        self.items = items
        self.updatedAt = updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(String.self, forKey: .id)
        self.name = (try? c.decodeIfPresent(String.self, forKey: .name)) ?? ""
        self.items = (try? c.decodeIfPresent([MoodboardNode].self, forKey: .items)) ?? []
        self.updatedAt = (try? c.decodeIfPresent(TimeInterval.self, forKey: .updatedAt)) ?? Date().timeIntervalSince1970
    }
}

struct KNNRecommendation: Identifiable, Hashable {
    let id: String
    let kind: String // "folder" | "tag"
    let value: String
    let label: String
    let score: Double
}

// MARK: - v0.8.0 Interactive Toast, Activity Queue, Stage Modes & Export Presets

enum ToastSeverity: String, Sendable {
    case info
    case success
    case warning
    case error
}

struct InteractiveToastItem: Identifiable {
    let id: UUID
    let message: String
    let severity: ToastSeverity
    let createdAt: Date
    let showsUndo: Bool
    let viewActionTitle: String?
    let onUndo: (@MainActor () -> Void)?
    let onView: (@MainActor () -> Void)?

    init(
        id: UUID = UUID(),
        message: String,
        severity: ToastSeverity = .info,
        createdAt: Date = Date(),
        showsUndo: Bool = false,
        viewActionTitle: String? = nil,
        onUndo: (@MainActor () -> Void)? = nil,
        onView: (@MainActor () -> Void)? = nil
    ) {
        self.id = id
        self.message = message
        self.severity = severity
        self.createdAt = createdAt
        self.showsUndo = showsUndo
        self.viewActionTitle = viewActionTitle
        self.onUndo = onUndo
        self.onView = onView
    }
}

enum ActivityTaskKind: String, Sendable {
    case `import`
    case reconcile
    case l0Bake
    case ocr
    case vision
    case semantic
    case face
    case modelDownload
    case cloudHydrate
    case cloudSync
    case cloudMigrate
    case libraryCreate
    case libraryOpen
    case libraryMount
    case libraryMigrate
    case applePhotosSync
    case applePhotosImport
    case exportAssets
    case duplicateScan
    case duplicateMerge
    case cloudConflict
    case audioTranscribe
    case maintenance
    case batchOperation
    case smartCulling
    case vlmEnrichment
    case silentIncremental
    case custom

    var sfSymbol: String {
        switch self {
        case .import: return "square.and.arrow.down"
        case .reconcile: return "folder.badge.gearshape"
        case .l0Bake: return "square.grid.3x3"
        case .ocr: return "text.viewfinder"
        case .vision: return "eye"
        case .semantic: return "sparkle.magnifyingglass"
        case .face: return "person.2"
        case .modelDownload: return "arrow.down.circle"
        case .cloudHydrate: return "icloud.and.arrow.down"
        case .cloudSync: return "arrow.triangle.2.circlepath.icloud"
        case .cloudMigrate: return "icloud.and.arrow.up"
        case .libraryCreate: return "folder.badge.plus"
        case .libraryOpen: return "shippingbox"
        case .libraryMount: return "externaldrive.badge.plus"
        case .libraryMigrate: return "arrow.triangle.2.circlepath"
        case .applePhotosSync: return "photo.on.rectangle.angled"
        case .applePhotosImport: return "square.and.arrow.down.on.square"
        case .exportAssets: return "square.and.arrow.up"
        case .duplicateScan: return "doc.on.doc"
        case .duplicateMerge: return "rectangle.compress.vertical"
        case .cloudConflict: return "exclamationmark.triangle"
        case .audioTranscribe: return "waveform.badge.mic"
        case .maintenance: return "wrench.and.screwdriver"
        case .batchOperation: return "bolt.badge.clock"
        case .smartCulling: return "wand.and.stars"
        case .vlmEnrichment: return "brain.head.profile"
        case .silentIncremental: return "bolt.horizontal.circle"
        case .custom: return "gearshape.2"
        }
    }
}

struct ActivityTaskItem: Identifiable {
    let id: String
    let kind: ActivityTaskKind
    let title: String
    let detail: String
    let fraction: Double
    let isIndeterminate: Bool
    let canCancel: Bool
    let onCancel: (@MainActor () -> Void)?
    var canPause: Bool = false
    var isPaused: Bool = false
    var onTogglePause: (@MainActor () -> Void)? = nil
    var onOpenUI: (@MainActor () -> Void)? = nil
}

enum LightboxStageBackground: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto
    case black
    case midGray
    case lightGray

    var id: String { rawValue }

    var label: String {
        switch self {
        case .auto: return TroveL10n.t("lightbox.stage_auto", fallback: "跟随外观")
        case .black: return TroveL10n.t("lightbox.stage_black", fallback: "纯黑")
        case .midGray: return TroveL10n.t("lightbox.stage_midgray", fallback: "50% 中灰")
        case .lightGray: return TroveL10n.t("lightbox.stage_lightgray", fallback: "浅灰")
        }
    }
}

/// Configurable action executed when opening/previewing an asset via Space, Enter, or double-click.
enum AssetOpenAction: String, CaseIterable, Identifiable, Codable, Sendable {
    case lightbox
    case quickLook
    case defaultApp
    case revealInFinder
    case none

    var id: String { rawValue }

    var label: String {
        switch self {
        case .lightbox:
            return TroveL10n.t("settings.open_action.lightbox", fallback: "Trove 内置灯箱")
        case .quickLook:
            return TroveL10n.t("settings.open_action.quick_look", fallback: "系统快速查看 (QuickLook)")
        case .defaultApp:
            return TroveL10n.t("settings.open_action.default_app", fallback: "系统默认应用")
        case .revealInFinder:
            return TroveL10n.t("settings.open_action.reveal_finder", fallback: "在 Finder 中显示")
        case .none:
            return TroveL10n.t("settings.open_action.none", fallback: "无操作")
        }
    }
}

/// User gesture / keyboard trigger for opening or previewing an asset.
enum AssetOpenTrigger: String, CaseIterable, Identifiable, Sendable {
    case space
    case enter
    case doubleClick

    var id: String { rawValue }
}

/// Portable bundle of per-trigger asset preview/open preferences (defaults to Trove built-in Lightbox).
struct AssetOpenPreferences: Codable, Equatable, Sendable {
    var space: AssetOpenAction = .lightbox
    var enter: AssetOpenAction = .lightbox
    var doubleClick: AssetOpenAction = .lightbox

    static let `default` = AssetOpenPreferences()

    var isDefault: Bool {
        self == .default
    }
}

enum CompareViewMode: String, CaseIterable, Identifiable, Sendable {
    case sideBySide
    case splitWipe
    case onionSkin
    case quad

    var id: String { rawValue }

    var label: String {
        switch self {
        case .sideBySide: return TroveL10n.t("compare.mode.side_by_side", fallback: "左右双图")
        case .splitWipe: return TroveL10n.t("compare.mode.split_wipe", fallback: "分屏卷帘")
        case .onionSkin: return TroveL10n.t("compare.mode.onion_skin", fallback: "洋葱皮叠透")
        case .quad: return TroveL10n.t("compare.mode.quad", fallback: "四图同步")
        }
    }

    var sfSymbol: String {
        switch self {
        case .sideBySide: return "rectangle.split.2x1"
        case .splitWipe: return "slider.horizontal.below.rectangle"
        case .onionSkin: return "square.on.square.intersection.dashed"
        case .quad: return "square.grid.2x2"
        }
    }
}

enum ExportColorProfileOption: String, CaseIterable, Identifiable, Codable, Sendable {
    case preserve = "preserve"
    case srgb = "srgb"
    case displayP3 = "p3"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .preserve: return "保留原色域"
        case .srgb: return "转换至 sRGB"
        case .displayP3: return "转换至 Display P3"
        }
    }
}

struct ExportPreset: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var name: String
    var format: String // "original", "jpg", "png", "webp", "heic", "tiff"
    var quality: Int
    var maxEdge: Int
    var keepOriginalFormatOnResize: Bool
    var filenameTemplate: String
    var stripEXIF: Bool
    var stripGPS: Bool
    var stripAIPrompt: Bool
    var colorProfile: ExportColorProfileOption
    var overwrite: Bool

    static let builtInPresets: [ExportPreset] = [
        ExportPreset(
            id: "web_share_clean",
            name: "社媒安全分享 (WebP · 去隐私)",
            format: "webp",
            quality: 86,
            maxEdge: 2048,
            keepOriginalFormatOnResize: false,
            filenameTemplate: "{name}",
            stripEXIF: true,
            stripGPS: true,
            stripAIPrompt: true,
            colorProfile: .srgb,
            overwrite: false
        ),
        ExportPreset(
            id: "print_p3_full",
            name: "印刷/展示高画质 (JPEG 95 · P3)",
            format: "jpg",
            quality: 95,
            maxEdge: 0,
            keepOriginalFormatOnResize: false,
            filenameTemplate: "{name}_{date}",
            stripEXIF: false,
            stripGPS: true,
            stripAIPrompt: false,
            colorProfile: .displayP3,
            overwrite: false
        ),
        ExportPreset(
            id: "client_proof_resize",
            name: "客户审片小样 (原格式缩图 1600px)",
            format: "original",
            quality: 88,
            maxEdge: 1600,
            keepOriginalFormatOnResize: true,
            filenameTemplate: "{seq}_{name}",
            stripEXIF: false,
            stripGPS: true,
            stripAIPrompt: true,
            colorProfile: .srgb,
            overwrite: false
        ),
    ]
}

enum DetachedStageKind: String, Codable, Hashable, Sendable {
    case lightbox
    case compare
    case moodboard

    var windowTitle: String {
        switch self {
        case .lightbox: return "Trove — 副屏灯箱"
        case .compare: return "Trove — 副屏对比"
        case .moodboard: return "Trove — 副屏情绪板"
        }
    }
}

struct DetachedStageRequest: Codable, Hashable, Sendable {
    let kind: DetachedStageKind
    let id: UUID

    init(kind: DetachedStageKind, id: UUID = UUID()) {
        self.kind = kind
        self.id = id
    }
}
