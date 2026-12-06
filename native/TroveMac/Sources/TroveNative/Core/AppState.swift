import AppKit
import Combine
import CTroveFFI
import Foundation
import Metal
import SwiftUI

@MainActor
final class InspectorState: ObservableObject {
    @Published var isPresented: Bool = true
    @Published var selectedItemIdx: UInt32?
    @Published var selectedDetail: [String: Any]?
    @Published var selectedOriginalPath: String?
    @Published var selectedImage: NSImage?
    @Published var newTagText: String = ""
    @Published var annotationDraft: String = ""
    @Published var urlDraft: String = ""
    var previewLoadedForItemIdx: UInt32?
}

/// Decoupled selection state so high-frequency clicks, Shift/Cmd range selection, and arrow
/// scrubbing only invalidate selection-aware leaves (Inspector, Batch HUD, selection menus)
/// instead of triggering monolithic `AppState` / `ContentView` / `SidebarView` rebuild storms.
@MainActor
final class SelectionState: ObservableObject {
    @Published var selectedItemIndices: Set<UInt32> = []
    @Published var primarySelectedIndex: UInt32? = nil
    var selectionVersion: UInt64 = 0
}

@MainActor
final class WallHudState: ObservableObject {
    @Published var selectedCount: Int = 0
    @Published var hasBatchSelection: Bool = false
    @Published var layoutCols: Int = 1
    @Published var layoutRevision: UInt64 = 0
    @Published var viewportWidth: Float = 960.0
    @Published var liveZoomCols: Int? = nil
    @Published var liveZoomNorm: Double? = nil
}

/// Coalesced value snapshot for library summary metadata so `applySummaryDict` emits a single
/// `objectWillChange` pulse instead of 25+ individual `@Published` notifications, and caches
/// derived privacy/tag/folder lookups in O(1) for Sidebar & Inspector.
struct LibrarySummarySnapshot: Equatable {
    var libraryName: String = "Trove"
    var libraryKind: LibraryKind = .troveManaged
    var sourceProvider: String? = nil
    var isWritable: Bool = true
    var canUndo: Bool = false
    var canRedo: Bool = false
    var undoLabel: String = ""
    var redoLabel: String = ""
    var totalItems: Int = 0
    var aliveCount: Int = 0
    var aliveBytes: UInt64 = 0
    var inboxCount: Int = 0
    var unfiledCount: Int = 0
    var untaggedCount: Int = 0
    var missingCount: Int = 0
    var deletedCount: Int = 0
    var starCounts: [Int] = [0, 0, 0, 0, 0, 0]
    var folderTree: [FolderTreeNode] = []
    var flatFolders: [FlatFolderItem] = []
    var folderPrivacy: [String: FolderPrivacyState] = [:]
    var isInPlaceOfflineReadOnly: Bool = false
    var syncSafeMode: Bool = false
    var hasSyncConflict: Bool = false
    var syncConflictFiles: [String] = []
    var isCloudSyncedPath: Bool = false
    var isICloudLibrary: Bool = false
    var cloudProviderName: String = "Local"
    var lastWriterHostName: String? = nil
    var lastWriterTimestampMs: Int64? = nil
    var xmpMode: XmpSidecarMode = .off
    var smartFolders: [SmartFolderItem] = []
    var tags: [SidebarTag] = []
    var tagGroups: [TagGroupItem] = []
    var exts: [SidebarExt] = []
    var formatCounts: [FormatStat] = []
    var domainCounts: [DomainStat] = []

    // Precomputed O(1) derived caches rebuilt alongside summary updates
    var effectiveFolderPrivacyById: [String: FolderPrivacyState] = [:]
    var restrictedAIFolderIds: Set<String> = []
    var restrictedMCPFolderIds: Set<String> = []
    var tagCountByLower: [String: Int] = [:]
    var writableFolders: [FlatFolderItem] = []
    var folderById: [String: FlatFolderItem] = [:]

    mutating func rebuildDerivedCaches() {
        var effMap: [String: FolderPrivacyState] = [:]
        effMap.reserveCapacity(max(flatFolders.count, folderPrivacy.count))
        var aiBlocked = Set<String>()
        var mcpBlocked = Set<String>()

        func walkPrivacy(
            _ nodes: [FolderTreeNode],
            parentAI: Bool,
            parentMCP: Bool,
            parentCloud: Bool
        ) {
            for node in nodes {
                let own = folderPrivacy[node.id] ?? .defaultAllowed
                let effAI = parentAI && own.aiIndexingAllowed
                let effMCP = parentMCP && own.mcpVisible
                let effCloud = parentCloud && own.cloudAiAllowed
                effMap[node.id] = FolderPrivacyState(
                    aiIndexingAllowed: effAI,
                    mcpVisible: effMCP,
                    cloudAiAllowed: effCloud
                )
                if !effAI { aiBlocked.insert(node.id) }
                if !effMCP { mcpBlocked.insert(node.id) }
                if !node.children.isEmpty {
                    walkPrivacy(node.children, parentAI: effAI, parentMCP: effMCP, parentCloud: effCloud)
                }
            }
        }
        walkPrivacy(folderTree, parentAI: true, parentMCP: true, parentCloud: true)
        for (fid, st) in folderPrivacy {
            if effMap[fid] == nil {
                effMap[fid] = st
            }
            if !st.aiIndexingAllowed { aiBlocked.insert(fid) }
            if !st.mcpVisible { mcpBlocked.insert(fid) }
        }
        effectiveFolderPrivacyById = effMap
        restrictedAIFolderIds = aiBlocked
        restrictedMCPFolderIds = mcpBlocked

        var tMap: [String: Int] = [:]
        tMap.reserveCapacity(tags.count)
        for t in tags {
            tMap[t.name.lowercased()] = t.count
        }
        tagCountByLower = tMap

        if libraryKind == .inPlaceFolder {
            writableFolders = flatFolders.filter { !$0.isPhysicalFS }
        } else {
            writableFolders = flatFolders
        }

        var fMap: [String: FlatFolderItem] = [:]
        fMap.reserveCapacity(flatFolders.count)
        for f in flatFolders {
            fMap[f.id] = f
        }
        folderById = fMap
    }

    private static func smartFoldersEqual(_ lhs: [SmartFolderItem], _ rhs: [SmartFolderItem]) -> Bool {
        guard lhs.count == rhs.count else { return false }
        for (a, b) in zip(lhs, rhs) {
            if a.id != b.id
                || a.name != b.name
                || a.icon != b.icon
                || a.iconColor != b.iconColor
                || a.count != b.count
                || a.conditionGroups != b.conditionGroups
            {
                return false
            }
        }
        return true
    }

    static func == (lhs: LibrarySummarySnapshot, rhs: LibrarySummarySnapshot) -> Bool {
        lhs.libraryName == rhs.libraryName
            && lhs.libraryKind == rhs.libraryKind
            && lhs.sourceProvider == rhs.sourceProvider
            && lhs.isWritable == rhs.isWritable
            && lhs.canUndo == rhs.canUndo
            && lhs.canRedo == rhs.canRedo
            && lhs.undoLabel == rhs.undoLabel
            && lhs.redoLabel == rhs.redoLabel
            && lhs.totalItems == rhs.totalItems
            && lhs.aliveCount == rhs.aliveCount
            && lhs.aliveBytes == rhs.aliveBytes
            && lhs.inboxCount == rhs.inboxCount
            && lhs.unfiledCount == rhs.unfiledCount
            && lhs.untaggedCount == rhs.untaggedCount
            && lhs.missingCount == rhs.missingCount
            && lhs.deletedCount == rhs.deletedCount
            && lhs.starCounts == rhs.starCounts
            && lhs.folderTree == rhs.folderTree
            && lhs.flatFolders == rhs.flatFolders
            && lhs.folderPrivacy == rhs.folderPrivacy
            && lhs.isInPlaceOfflineReadOnly == rhs.isInPlaceOfflineReadOnly
            && lhs.syncSafeMode == rhs.syncSafeMode
            && lhs.hasSyncConflict == rhs.hasSyncConflict
            && lhs.syncConflictFiles == rhs.syncConflictFiles
            && lhs.isCloudSyncedPath == rhs.isCloudSyncedPath
            && lhs.isICloudLibrary == rhs.isICloudLibrary
            && lhs.cloudProviderName == rhs.cloudProviderName
            && lhs.lastWriterHostName == rhs.lastWriterHostName
            && lhs.lastWriterTimestampMs == rhs.lastWriterTimestampMs
            && lhs.xmpMode == rhs.xmpMode
            && smartFoldersEqual(lhs.smartFolders, rhs.smartFolders)
            && lhs.tags == rhs.tags
            && lhs.tagGroups == rhs.tagGroups
            && lhs.exts == rhs.exts
            && lhs.formatCounts == rhs.formatCounts
            && lhs.domainCounts == rhs.domainCounts
    }
}

enum QuickJumpLaunchMode: String, Equatable, Sendable {
    case standard
    case quickFileFolder
    case quickTag
}

/// Snapshot of search, structured filters, workspace lens, and cloud filter captured alongside
/// each `navHistory` scope entry so `⌘[` / `⌘]` restores the full browsing state cleanly.
struct NavigationQuerySnapshot: Equatable {
    var searchText: String
    var filters: ActiveFilters
    var activeLens: WorkspaceLens
    var cloudFilterMode: CloudFilterMode

    static let empty = NavigationQuerySnapshot(
        searchText: "",
        filters: ActiveFilters(),
        activeLens: .autoAdaptive,
        cloudFilterMode: .all
    )
}

@MainActor
final class AppState: ObservableObject {
    enum AIStudioTab: String, CaseIterable, Identifiable, Hashable, Sendable {
        case overview
        case models
        case settings

        nonisolated var id: String { rawValue }

        nonisolated var label: String {
            switch self {
            case .overview: return TroveL10n.t("model.ai_tab.overview", fallback: "概览")
            case .models: return TroveL10n.t("model.ai_tab.models", fallback: "本地模型")
            case .settings: return TroveL10n.t("model.ai_tab.settings", fallback: "设置与存储")
            }
        }
    }

    #if TROVE_VERIFY
    var isLiveUITestMode: Bool = false
    #endif

    // MARK: - Window Session Identity (Multi-Window Parallelism)
    let windowSessionId: UUID
    let isPrimaryWindowSession: Bool

    // MARK: - Library Summary & Metadata

    /// Structured dynamic read-only reason covering cloud conflicts, iCloud hydration,
    /// multi-device soft leases, In-Place offline volumes, Eagle locks, and filesystem permissions.
    var activeReadOnlyReason: ReadOnlyReason? {
        if hasSyncConflict || !cloudConflictVersions.isEmpty {
            return .syncConflict
        }
        if isHydratingLibraryIndex {
            return .icloudIndexHydrating
        }
        if let peer = cloudSoftLeasePeer {
            return .icloudSoftLease(hostName: peer.hostName)
        }
        if isInPlaceOfflineReadOnly {
            return .inPlaceOffline
        }
        if !isWritable {
            if libraryKind == .eagleLegacy {
                return .eagleLocked
            }
            return .permissionDenied
        }
        return nil
    }

    /// Dynamic read-only explanation distinguishing Cloud Sync Conflict, iCloud index hydration,
    /// multi-device soft lease contention, In-Place offline volume, Eagle lock, and permissions.
    var readOnlyReasonMessage: String {
        if let reason = activeReadOnlyReason {
            return reason.localizedMessage
        }
        if libraryKind == .eagleLegacy {
            return ReadOnlyReason.eagleLocked.localizedMessage
        }
        return ReadOnlyReason.permissionDenied.localizedMessage
    }

    var readOnlyBannerShortTitle: String {
        if let reason = activeReadOnlyReason {
            return reason.shortBannerTitle
        }
        return TroveL10n.t("readonly.generic", fallback: "资源库当前为只读模式")
    }

    @Published var summary = LibrarySummarySnapshot()
    @Published var libraryPath: String = "" {
        didSet {
            if oldValue != libraryPath {
                peopleBrowseState.reset()
                showDSLAssistPopover = false
                activeWorkspacePresetId = nil
                navQuerySnapshots = [.empty]
                loadRecentSearchesForCurrentLibrary()
                loadWorkspacePresetsForCurrentLibrary()
            }
        }
    }
    @Published var isLoadingLibrary: Bool = false
    @Published var showSetupWizard: LibrarySetupWizardMode? = nil
    @Published var isReconcilingInPlace: Bool = false
    @Published var cloudSyncState: CloudSyncState = .local
    @Published var cloudStorageSummary: CloudStorageSummary = .empty
    @Published var cloudItemResidencyById: [String: CloudItemResidency] = [:]
    @Published var cloudOnlyCount: Int = 0
    @Published var cloudConflictVersions: [CloudVersionDescriptor] = []
    @Published var cloudSoftLeasePeer: CloudSoftLeaseInfo? = nil
    @Published var cloudSyncLogs: [CloudSyncLogEntry] = []
    @Published var discoveredICloudLibraries: [URL] = []
    @Published var isCloudSyncPaused: Bool = false
    @Published var cloudFilterMode: CloudFilterMode = .all
    @Published var isHydratingLibraryIndex: Bool = false
    @Published var cloudSyncPolicy: ICloudSyncPolicy = ICloudSyncPolicy.load()
    @Published var recentLibraries: [RecentLibraryEntry] = []
    @Published var showCreateVirtualSheetKind: VirtualPayloadKind? = nil
    @Published var applePhotosAuthState: ApplePhotosAuthState = .notDetermined
    @Published var applePhotosAdjustedIds: Set<String> = []
    @Published var showApplePhotosImportSheet: Bool = false
    let applePhotosSync = ApplePhotosSyncCoordinator()
    let lensState = WorkspaceLensState()
    let fontLensState = FontLensState()
    let lutLensState = LUTLensState()
    let videoLensState = VideoLensState()

    // Source-compatible read/write forwarders over coalesced `summary` snapshot
    var libraryName: String { get { summary.libraryName } set { if summary.libraryName != newValue { summary.libraryName = newValue } } }
    var libraryKind: LibraryKind {
        get { summary.libraryKind }
        set {
            guard summary.libraryKind != newValue else { return }
            var next = summary
            next.libraryKind = newValue
            next.rebuildDerivedCaches()
            summary = next
        }
    }
    var isApplePhotosLibrary: Bool { summary.sourceProvider == ApplePhotosURI.sourceProviderKey }
    var needsApplePhotosAuthorization: Bool { isApplePhotosLibrary && !applePhotosAuthState.canReadLibrary }
    var isWritable: Bool { get { summary.isWritable } set { if summary.isWritable != newValue { summary.isWritable = newValue } } }
    var canUndo: Bool { get { summary.canUndo } set { if summary.canUndo != newValue { summary.canUndo = newValue } } }
    var canRedo: Bool { get { summary.canRedo } set { if summary.canRedo != newValue { summary.canRedo = newValue } } }
    var undoLabel: String { get { summary.undoLabel } set { if summary.undoLabel != newValue { summary.undoLabel = newValue } } }
    var redoLabel: String { get { summary.redoLabel } set { if summary.redoLabel != newValue { summary.redoLabel = newValue } } }
    var totalItems: Int { get { summary.totalItems } set { if summary.totalItems != newValue { summary.totalItems = newValue } } }
    var aliveCount: Int { get { summary.aliveCount } set { if summary.aliveCount != newValue { summary.aliveCount = newValue } } }
    var aliveBytes: UInt64 { get { summary.aliveBytes } set { if summary.aliveBytes != newValue { summary.aliveBytes = newValue } } }
    var inboxCount: Int { get { summary.inboxCount } set { if summary.inboxCount != newValue { summary.inboxCount = newValue } } }
    var unfiledCount: Int { get { summary.unfiledCount } set { if summary.unfiledCount != newValue { summary.unfiledCount = newValue } } }
    var untaggedCount: Int { get { summary.untaggedCount } set { if summary.untaggedCount != newValue { summary.untaggedCount = newValue } } }
    var missingCount: Int { get { summary.missingCount } set { if summary.missingCount != newValue { summary.missingCount = newValue } } }
    var deletedCount: Int { get { summary.deletedCount } set { if summary.deletedCount != newValue { summary.deletedCount = newValue } } }
    var starCounts: [Int] { get { summary.starCounts } set { if summary.starCounts != newValue { summary.starCounts = newValue } } }
    var folderTree: [FolderTreeNode] {
        get { summary.folderTree }
        set {
            guard summary.folderTree != newValue else { return }
            var next = summary
            next.folderTree = newValue
            next.rebuildDerivedCaches()
            summary = next
        }
    }
    var flatFolders: [FlatFolderItem] {
        get { summary.flatFolders }
        set {
            guard summary.flatFolders != newValue else { return }
            var next = summary
            next.flatFolders = newValue
            next.rebuildDerivedCaches()
            summary = next
        }
    }
    var folderPrivacy: [String: FolderPrivacyState] {
        get { summary.folderPrivacy }
        set {
            guard summary.folderPrivacy != newValue else { return }
            var next = summary
            next.folderPrivacy = newValue
            next.rebuildDerivedCaches()
            summary = next
        }
    }
    var isInPlaceOfflineReadOnly: Bool { get { summary.isInPlaceOfflineReadOnly } set { if summary.isInPlaceOfflineReadOnly != newValue { summary.isInPlaceOfflineReadOnly = newValue } } }
    var syncSafeMode: Bool { get { summary.syncSafeMode } set { if summary.syncSafeMode != newValue { summary.syncSafeMode = newValue } } }
    var hasSyncConflict: Bool { get { summary.hasSyncConflict } set { if summary.hasSyncConflict != newValue { summary.hasSyncConflict = newValue } } }
    var syncConflictFiles: [String] { get { summary.syncConflictFiles } set { if summary.syncConflictFiles != newValue { summary.syncConflictFiles = newValue } } }
    var isCloudSyncedPath: Bool { get { summary.isCloudSyncedPath } set { if summary.isCloudSyncedPath != newValue { summary.isCloudSyncedPath = newValue } } }
    var isICloudLibrary: Bool { get { summary.isICloudLibrary } set { if summary.isICloudLibrary != newValue { summary.isICloudLibrary = newValue } } }
    var cloudProviderName: String { get { summary.cloudProviderName } set { if summary.cloudProviderName != newValue { summary.cloudProviderName = newValue } } }
    var lastWriterHostName: String? { get { summary.lastWriterHostName } set { if summary.lastWriterHostName != newValue { summary.lastWriterHostName = newValue } } }
    var lastWriterTimestampMs: Int64? { get { summary.lastWriterTimestampMs } set { if summary.lastWriterTimestampMs != newValue { summary.lastWriterTimestampMs = newValue } } }
    var xmpMode: XmpSidecarMode { get { summary.xmpMode } set { if summary.xmpMode != newValue { summary.xmpMode = newValue } } }
    var smartFolders: [SmartFolderItem] { get { summary.smartFolders } set { summary.smartFolders = newValue } }
    var tags: [SidebarTag] {
        get { summary.tags }
        set {
            guard summary.tags != newValue else { return }
            var next = summary
            next.tags = newValue
            next.rebuildDerivedCaches()
            summary = next
        }
    }
    var tagGroups: [TagGroupItem] { get { summary.tagGroups } set { if summary.tagGroups != newValue { summary.tagGroups = newValue } } }
    var exts: [SidebarExt] { get { summary.exts } set { if summary.exts != newValue { summary.exts = newValue } } }
    var formatCounts: [FormatStat] { get { summary.formatCounts } set { if summary.formatCounts != newValue { summary.formatCounts = newValue } } }
    var domainCounts: [DomainStat] { get { summary.domainCounts } set { if summary.domainCounts != newValue { summary.domainCounts = newValue } } }

    // MARK: - Navigation, Search, Filters & View Preferences
    @Published var scope: SidebarScope = .all
    @Published var peopleBrowseState: PeopleBrowseState = PeopleBrowseState()
    @Published var searchText: String = ""
    @Published var sortField: SortField = .btime
    @Published var sortDirection: SortDirection = .desc

    @Published var appearanceMode: AppearanceMode {
        didSet {
            guard oldValue != appearanceMode else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(appearanceMode.rawValue, forKey: "trove.appearanceMode")
            }
            applyAppearance()
        }
    }

    @Published var appIconStyle: AppIconStyle {
        didSet {
            guard oldValue != appIconStyle else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(appIconStyle.rawValue, forKey: "trove.appIconStyle")
            }
            applyAppIcon()
            for session in WorkspaceWindowManager.shared.sessions.values where session !== self {
                if session.appIconStyle != appIconStyle {
                    session.appIconStyle = appIconStyle
                }
            }
        }
    }

    /// Single source of truth for canvas layout, card metrics, and overlay display options.
    @Published var displayOptions: CanvasDisplayOptions

    /// Boolean bridge over `displayOptions.hdrDisplayMode` (single source of truth for EDR/HDR preview).
    var enableHDRPreview: Bool {
        get { displayOptions.hdrDisplayMode != .sdrReference }
        set {
            var next = displayOptions
            next.hdrDisplayMode = newValue ? .auto : .sdrReference
            updateDisplayOptions(next, relayout: false)
        }
    }

    var layoutMode: WallLayoutMode { displayOptions.layoutMode }
    var cardWidth: Float { Float(displayOptions.cardWidth) }
    var gridFitMode: GridFitMode { displayOptions.fitMode }
    var showCaptions: Bool { displayOptions.showCaptions }

    @Published var filters: ActiveFilters = ActiveFilters()
    @Published var currentFacets: QueryFacets = .empty
    @Published var showFilterBar: Bool = false
    @Published var showAdvancedFilterDrawer: Bool = false
    @Published var showQuickJump: Bool = false {
        didSet {
            if !showQuickJump && quickJumpLaunchMode != .standard {
                quickJumpLaunchMode = .standard
            }
        }
    }
    @Published var quickJumpLaunchMode: QuickJumpLaunchMode = .standard
    @Published var showShortcutCheatSheet: Bool = false
    @Published var showDSLAssistPopover: Bool = false
    @Published var recentSearches: [String] = []
    @Published var workspacePresets: [WorkspaceScenePreset] = []
    @Published var activeWorkspacePresetId: String? = nil
    @Published var preferredSidebarVisible: Bool? = nil
    @Published var showViewOptions: Bool = false
    @Published var showShelf: Bool = false
    @Published var shelfItemIds: [String] = []
    @Published var compareItemIndices: [UInt32]? = nil
    @Published var surveyItemIndices: [UInt32]? = nil
    @Published var painterSourceItemIdx: UInt32? = nil
    @Published var showTagOntologySheet: Bool = false
    @Published var showSmartRulesSheet: Bool = false
    @Published var showAIStudioSheet: Bool = false
    @Published var activeBatchSheet: BatchSheetRoute? = nil
    @Published var aiStudioTab: AIStudioTab = .overview
    @Published var selectedSettingsTab: SettingsTab = .general
    @Published var isSafeModeActive: Bool = TroveDiagnostics.launchedInSafeMode
    @Published var customFolderColors: [String: String] = [:]
    @Published var itemRotationQuarters: [String: Int] = [:]
    @Published var lightboxStageBackground: LightboxStageBackground = .auto {
        didSet {
            guard oldValue != lightboxStageBackground else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(lightboxStageBackground.rawValue, forKey: "trove.v08.lightboxStageBg")
            }
        }
    }
    @Published var spaceOpenAction: AssetOpenAction = .lightbox {
        didSet {
            guard oldValue != spaceOpenAction else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(spaceOpenAction.rawValue, forKey: Self.spaceOpenActionDefaultsKey)
            }
        }
    }
    @Published var enterOpenAction: AssetOpenAction = .lightbox {
        didSet {
            guard oldValue != enterOpenAction else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(enterOpenAction.rawValue, forKey: Self.enterOpenActionDefaultsKey)
            }
        }
    }
    @Published var doubleClickOpenAction: AssetOpenAction = .lightbox {
        didSet {
            guard oldValue != doubleClickOpenAction else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(doubleClickOpenAction.rawValue, forKey: Self.doubleClickOpenActionDefaultsKey)
            }
        }
    }

    static let spaceOpenActionDefaultsKey = "trove.v09.openAction.space"
    static let enterOpenActionDefaultsKey = "trove.v09.openAction.enter"
    static let doubleClickOpenActionDefaultsKey = "trove.v09.openAction.doubleClick"

    var assetOpenPreferences: AssetOpenPreferences {
        get {
            AssetOpenPreferences(
                space: spaceOpenAction,
                enter: enterOpenAction,
                doubleClick: doubleClickOpenAction
            )
        }
        set {
            spaceOpenAction = newValue.space
            enterOpenAction = newValue.enter
            doubleClickOpenAction = newValue.doubleClick
        }
    }

    func resetAssetOpenActions() {
        assetOpenPreferences = .default
    }
    @Published var keepMenuBarResident: Bool = false {
        didSet {
            guard oldValue != keepMenuBarResident else { return }
            if shouldPersistUserPreferences {
                UserDefaults.standard.set(keepMenuBarResident, forKey: "trove.v08.keepMenuBarResident")
            }
        }
    }
    @Published var languagePreference: TroveLanguagePreference = TroveL10n.preference {
        didSet {
            if oldValue != languagePreference {
                TroveL10n.preference = languagePreference
                objectWillChange.send()
            }
        }
    }
    @Published var toastQueue: [InteractiveToastItem] = []
    @Published var isToastHoverPaused: Bool = false
    @Published var searchMode: SearchMode = .keyword
    @Published var semanticNegativeQuery: String = ""
    @Published var semanticSensitivity: SemanticSensitivity {
        didSet {
            if oldValue != semanticSensitivity, shouldPersistUserPreferences {
                UserDefaults.standard.set(semanticSensitivity.rawValue, forKey: Self.semanticSensitivityDefaultsKey)
            }
        }
    }
    @Published var semanticReferenceItemIdx: UInt32? = nil
    @Published var semanticScoreById: [String: Float] = [:]
    @Published var semanticLatencyMs: Double = 0
    @Published var isSemanticSearching: Bool = false
    @Published var semanticStatusMessage: String? = nil
    @Published var activeMoodboardId: String? = nil
    @Published var collapsedGroupKeys: Set<String> = []
    @Published var activeSimilarityBanner: String? = nil
    @Published var activeWhitelistIds: [String]? = nil
    @Published var randSeed: UInt64 = 0x5EED_0700

    var showInspector: Bool {
        get { inspector.isPresented }
        set { inspector.isPresented = newValue }
    }

    @Published var canGoBack: Bool = false
    @Published var canGoForward: Bool = false

    // MARK: - Query & Selection
    @Published var matchedTotal: Int = 0
    @Published var matchedBytes: UInt64 = 0
    var layoutCols: Int = 1 {
        didSet { if oldValue != layoutCols { syncHudState() } }
    }
    @Published var layoutRevision: UInt64 = 0 {
        didSet { if oldValue != layoutRevision { syncHudState() } }
    }

    let selectionState = SelectionState()

    /// Non-`@Published` forwarding accessors over `selectionState` so high-frequency selection
    /// updates never emit `AppState.objectWillChange` while keeping full source compatibility.
    var selectedItemIndices: Set<UInt32> {
        get { selectionState.selectedItemIndices }
        set {
            guard selectionState.selectedItemIndices != newValue else { return }
            selectionState.selectionVersion &+= 1
            selectionState.selectedItemIndices = newValue
            syncHudState()
            wallView?.requestRender()
            listView?.syncState()
        }
    }
    var primarySelectedIndex: UInt32? {
        get { selectionState.primarySelectedIndex }
        set {
            guard selectionState.primarySelectedIndex != newValue else { return }
            selectionState.selectionVersion &+= 1
            selectionState.primarySelectedIndex = newValue
            wallView?.requestRender()
        }
    }
    /// Last library selection preserved when entering `.moodboards` so "添加已选" works seamlessly.
    @Published var preservedLibrarySelection: [Int] = []
    var preservedLibrarySelectionIds: [String] = []
    let hudState = WallHudState()

    // MARK: - Modal / Overlay State
    @Published var lightboxItemIdx: UInt32?
    @Published var lightboxHighlightPersonId: String? = nil
    @Published var toastMessage: String?

    @Published var showNewFolderSheet: Bool = false
    @Published var newFolderParentId: String? = nil
    @Published var newFolderNameDraft: String = ""

    @Published var renameTargetItemIdx: UInt32? = nil
    @Published var renameItemDraft: String = ""
    @Published var renameItemAlsoRenameDiskFile: Bool = false

    @Published var renameFolderId: String? = nil
    @Published var renameFolderDraft: String = ""

    @Published var pendingInPlaceDeleteItems: [InPlaceDeleteItem] = []
    @Published var isPerformingInPlaceSystemTrash: Bool = false
    @Published var inPlaceDeleteErrorMessage: String? = nil
    @Published var pendingInPlaceIngestDestination: PendingInPlaceIngestDestination? = nil

    var pendingInPlaceDeleteOnConfirmed: (@MainActor () -> Void)? = nil
    var pendingInPlaceIngestContinuation: (@MainActor (String?) -> Void)? = nil

    // MARK: - Practical Collector Closed-Loop State (Privacy Vault, Highlight Reel, Shuffle, Storyboard Peek)

    struct VideoContactPeekTarget: Identifiable, Equatable, Sendable {
        let id: String
        let itemIdx: Int
        let itemId: String
        let title: String
        let filePath: String
        let duration: Double
        let width: Int
        let height: Int
    }

    enum WatchSortOverride: String, CaseIterable, Identifiable {
        case playCount = "playcount"
        case lastViewed = "lastviewed"

        var id: String { rawValue }

        var label: String {
            switch self {
            case .playCount:
                return TroveL10n.t("sort.play_count", fallback: "观看次数")
            case .lastViewed:
                return TroveL10n.t("sort.last_viewed", fallback: "最近观看")
            }
        }
    }

    let privacyVault = PrivacyVaultController.shared
    let highlightReel = HighlightReelState()
    @Published var videoShuffleSeed: UInt64? = nil
    @Published var watchSortOverride: WatchSortOverride? = nil
    @Published var contactPeekTarget: VideoContactPeekTarget? = nil

    // MARK: - Core Subsystems & Handles
    let inspector = InspectorState()
    let mediaPipeline: MediaDecodePipeline?
    let extendedMeta = ExtendedMetadataStore()
    let vision = VisionIntelligence()
    let aiModels = AIModelManager()
    let semanticEngine = SemanticSearchEngine()
    let faceEngine = FaceRecognitionEngine()
    let backgroundAIQueue: BackgroundAIQueue
    let libraryOps: LibraryOperationsController
    let exportController: BackgroundExportController
    let duplicateController: DuplicateScanController
    let importController = ImportPipelineController()
    let ingestManager = IngestManager()
    var cloudProvider: CloudStorageProvider
    let cloudHydration = ICloudHydrationManager()
    let cloudSoftLease = ICloudSoftLeaseManager()
    let cloudMigrator = ICloudLibraryMigrator()
    let cloudKVS = ICloudKVSBridge()
    var cloudPresentedURL: URL? = nil
    var cloudStatusRefreshTask: Task<Void, Never>? = nil

    var preSimilaritySortField: SortField? = nil
    var preSimilaritySortDirection: SortDirection? = nil
    var semanticSearchTask: Task<Void, Never>?
    var libraryWatcher: LibraryWatcher?
    var libHandle: TroveLibraryHandle?
    var queryHandle: TroveQueryHandle?
    var layoutHandle: TroveLayoutHandle?
    var itemIdToIndexCache: [String: UInt32] = [:]
    var itemIdToIndexRev: UInt64 = UInt64.max
    var openGeneration: UInt64 = 0

    struct ViewMetaSyncKey: Equatable {
        let libPtr: OpaquePointer
        let metaRevision: UInt64
        let collapsedGroups: Set<String>
        let collapseStacks: Bool
    }
    var lastSyncedViewMetaKey: ViewMetaSyncKey?

    weak var wallView: MetalWallHostView?
    weak var listView: NativeListTableHostView?
    var pendingScrollAnchor: (itemIdx: UInt32, offsetY: Float)?

    var viewportWidth: Float = 960.0 {
        didSet { if abs(oldValue - viewportWidth) > 0.5 { syncHudState() } }
    }
    var navHistory: [SidebarScope] = [.all]
    var navScrollAnchors: [(itemIdx: UInt32, offsetY: Float)?] = [nil]
    var navQuerySnapshots: [NavigationQuerySnapshot] = [.empty]
    var navCursor: Int = 0
    var isRestoringNavigationSnapshot: Bool = false
    var navSnapshotPushDebounceTask: Task<Void, Never>?
    let writeQueue = DispatchQueue(label: "com.trove.native.write", qos: .userInitiated)
    var inspectorLoadTask: Task<Void, Never>?
    var inspectorPreviewTask: Task<Void, Never>?
    var inspectorLoadGeneration: UInt64 = 0
    var asyncQueryTask: Task<Void, Never>?
    var queryGeneration: UInt64 = 0
    var searchDebounceTask: Task<Void, Never>?
    var toastTask: Task<Void, Never>?
    var displayOptionsSaveWorkItem: DispatchWorkItem?
    var recentLibrariesSaveWorkItem: DispatchWorkItem?
    private var cancellables: Set<AnyCancellable> = []
    private static let semanticSensitivityDefaultsKey = "trove.semanticSensitivity"

    var shouldPersistUserPreferences: Bool {
        #if TROVE_VERIFY
        return !isLiveUITestMode
        #else
        return true
        #endif
    }

    var sortKey: String {
        if let seed = videoShuffleSeed {
            return "random_seed_\(seed)"
        }
        if let ov = watchSortOverride {
            return "\(ov.rawValue)_\(sortDirection.rawValue)"
        }
        return "\(sortField.rawValue)_\(sortDirection.rawValue)"
    }

    init(
        windowSessionId: UUID = UUID(),
        isPrimaryWindowSession: Bool = true,
        cloudProvider: CloudStorageProvider = SystemICloudDriveProvider.shared
    ) {
        self.windowSessionId = windowSessionId
        self.isPrimaryWindowSession = isPrimaryWindowSession
        self.cloudProvider = cloudProvider
        self.backgroundAIQueue = BackgroundAIQueue(sessionId: windowSessionId)
        self.libraryOps = LibraryOperationsController(sessionId: windowSessionId)
        self.exportController = BackgroundExportController(sessionId: windowSessionId)
        self.duplicateController = DuplicateScanController(sessionId: windowSessionId)
        if TroveBackgroundScheduler.shared.resolveSessionQueue == nil {
            TroveBackgroundScheduler.shared.resolveSessionQueue = { $0.backgroundAIQueue }
        }

        let ud = UserDefaults.standard
        self.displayOptions = CanvasDisplayOptions.load()
        self.appearanceMode = AppearanceMode(rawValue: ud.string(forKey: "trove.appearanceMode") ?? "") ?? .system
        self.appIconStyle = AppIconStyle(rawValue: ud.string(forKey: "trove.appIconStyle") ?? "") ?? .emerald
        self.semanticSensitivity = SemanticSensitivity(rawValue: ud.string(forKey: Self.semanticSensitivityDefaultsKey) ?? "") ?? .balanced
        self.keepMenuBarResident = ud.bool(forKey: "trove.v08.keepMenuBarResident")
        if let rawBg = ud.string(forKey: "trove.v08.lightboxStageBg"),
           let bg = LightboxStageBackground(rawValue: rawBg)
        {
            self.lightboxStageBackground = bg
        }
        if let rawSpace = ud.string(forKey: Self.spaceOpenActionDefaultsKey),
           let act = AssetOpenAction(rawValue: rawSpace)
        {
            self.spaceOpenAction = act
        }
        if let rawEnter = ud.string(forKey: Self.enterOpenActionDefaultsKey),
           let act = AssetOpenAction(rawValue: rawEnter)
        {
            self.enterOpenAction = act
        }
        if let rawDouble = ud.string(forKey: Self.doubleClickOpenActionDefaultsKey),
           let act = AssetOpenAction(rawValue: rawDouble)
        {
            self.doubleClickOpenAction = act
        }
        if let dev = TroveMetalCapabilities.sharedDevice {
            self.mediaPipeline = MediaDecodePipeline(device: dev, diskCacheDir: TrovePaths.nativeThumbCacheDir())
        } else {
            self.mediaPipeline = nil
        }

        TroveDiagnostics.shared.log(
            "AppState init (safeMode=\(TroveDiagnostics.launchedInSafeMode), menuBarResident=\(self.keepMenuBarResident), cloudTier=\(ICloudEntitlements.current.activeTierSummary))",
            level: .info,
            category: .app
        )

        Task.detached(priority: .background) {
            TrovePaths.applyBackupExclusionsIfNeeded()
        }

        // Forward child ObservableObject updates only for sub-stores read directly via `@ObservedObject var appState`.
        // `cloudMigrator` and `cloudKVS` are observed directly by every UI consumer (`SidebarCloudStatusFooter`,
        // `ICloudMoveLibrarySheet`, `ICloudSettingsTab`), so forwarding them into root `AppState` is unnecessary.
        forwardChanges(from: extendedMeta)
        forwardChanges(from: cloudHydration)
        forwardChanges(from: lensState)
        forwardChanges(from: videoLensState)
        forwardChanges(from: privacyVault)
        forwardChanges(from: highlightReel)

        extendedMeta.onHistoryUpdated = { [weak self] hist in
            guard let self else { return }
            var next = self.summary
            next.canUndo = hist.canUndo
            next.canRedo = hist.canRedo
            next.undoLabel = hist.undoLabel
            next.redoLabel = hist.redoLabel
            if self.summary != next {
                self.summary = next
            }
        }
        extendedMeta.onMutationError = { [weak self] msg in
            self?.showToast(msg, severity: .error)
        }
        extendedMeta.canMutateManagedStore = { [weak self] in
            self?.canMutateManagedStore ?? false
        }

        privacyVault.addVaultStateListener(id: windowSessionId) { [weak self] in
            self?.handlePrivacyVaultStateChanged()
        }

        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.flushDisplayOptionsSync()
                self?.flushRecentLibrariesSync()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.refreshWritableStatus(silent: true)
                self?.refreshCloudStatus(silent: true)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: NSNotification.Name.NSUbiquityIdentityDidChange)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshDiscoveredICloudLibraries()
                    self?.refreshCloudStatus(silent: true)
                }
            }
            .store(in: &cancellables)

        // Clear loaded CoreML models whenever the user installs, imports, or deletes a pack.
        aiModels.onPackMutated = { [weak self] domain in
            guard let self else { return }
            switch domain {
            case .semantic:
                self.semanticEngine.invalidateRuntime()
            case .face:
                self.faceEngine.invalidateRuntime()
            }
        }

        loadRecentLibraries()
        loadWorkspacePresetsForCurrentLibrary()
        fontLensState.onRenderParamsChanged = { [weak self] in
            self?.wallView?.requestRender()
        }
        lutLensState.onRenderParamsChanged = { [weak self] in
            self?.wallView?.requestRender()
        }
        videoLensState.onFiltersChanged = { [weak self] in
            self?.runQueryAndLayout()
        }
        videoLensState.onDisplayModeChanged = { [weak self] in
            guard let self else { return }
            if self.videoLensState.displayMode != .filmstrip {
                self.wallView?.releaseVideoFilmstripCache()
            }
            self.pendingScrollAnchor = self.wallView?.captureScrollAnchor()
            self.recomputeLayoutOnly()
        }
        videoLensState.onHoverAudioChanged = { [weak self] in
            self?.wallView?.requestRender()
        }
        ingestManager.isPrimaryHTTPPortOwner = isPrimaryWindowSession
        ingestManager.attach(appState: self)
        cloudKVS.attach(appState: self)
        refreshDiscoveredICloudLibraries()
        applyAppearance()
        applyAppIcon()
    }

    /// Gracefully flushes derived state, stops background AI/watchers/ingest, runs WAL checkpoint,
    /// and releases Rust/Metal resources when closing a window session or quitting.
    /// When `keepIngestAlive == true` (last window closed in menu-bar resident mode), preserves
    /// `libHandle` and `ingestManager` (`127.0.0.1:8770` + Watch Folder) while flushing metadata,
    /// checkpointing WAL, and releasing GPU wall caches.
    func shutdownSession(synchronousCheckpoint: Bool = true, keepIngestAlive: Bool = false) {
        flushDisplayOptionsSync()
        flushRecentLibrariesSync()
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        navSnapshotPushDebounceTask?.cancel()
        navSnapshotPushDebounceTask = nil
        asyncQueryTask?.cancel()
        asyncQueryTask = nil
        semanticSearchTask?.cancel()
        semanticSearchTask = nil
        inspectorLoadTask?.cancel()
        inspectorLoadTask = nil
        inspectorPreviewTask?.cancel()
        inspectorPreviewTask = nil
        toastTask?.cancel()
        toastTask = nil
        extendedMeta.flushSync()
        VideoWatchTracker.shared.flushAndEndSession(lib: libHandle, isReadOnly: !canMutateManagedStore)
        privacyVault.lockVault(libraryKey: currentVaultLibraryKey)
        if !keepIngestAlive {
            privacyVault.removeVaultStateListener(id: windowSessionId)
        }
        highlightReel.stop()
        contactPeekTarget = nil
        Task { await VideoContactPeekCache.shared.clearCache() }
        _ = checkpointCurrentLibrary(truncate: true, synchronous: synchronousCheckpoint)
        mediaPipeline?.clear()
        AmbientAudioEngine.shared.stop()
        AudioHoverPreviewController.shared.stopImmediately()
        wallView?.releaseFontLiveWallCache()
        wallView?.releaseVideoFilmstripCache()
        lutLensState.releaseAll()

        guard !keepIngestAlive else {
            wallView = nil
            listView = nil
            return
        }

        backgroundAIQueue.cancelAll()
        TroveBackgroundScheduler.shared.releaseFallbackQueue(for: self)
        libraryOps.cancelAllForTermination()
        exportController.cancelAllForTermination()
        duplicateController.resetForLibraryChange()
        applePhotosSync.cancelActiveSync()
        let sidPrefix = String(windowSessionId.uuidString.prefix(8))
        TroveBackgroundScheduler.shared.finishTask(id: "lib.open.\(sidPrefix)")
        TroveBackgroundScheduler.shared.finishTask(id: "reconcile.inplace.\(sidPrefix)")
        TroveBackgroundScheduler.shared.finishTask(id: "inplace.trash.\(sidPrefix)")
        importController.cancelCurrentImport()
        cloudStatusRefreshTask?.cancel()
        cloudStatusRefreshTask = nil
        cloudHydration.cancelAll(provider: cloudProvider)
        cloudMigrator.cancel()
        if !libraryPath.isEmpty && libraryKind == .troveManaged && isICloudLibrary {
            cloudSoftLease.release(libraryURL: URL(fileURLWithPath: libraryPath))
        }
        WorkspaceWindowManager.shared.unregisterCloudPresenter(for: self)
        cloudKVS.detach()
        ingestManager.shutdown()
        libraryWatcher?.stop()
        libraryWatcher = nil
        queryHandle = nil
        layoutHandle = nil
        libHandle = nil
        peopleBrowseState.reset()
    }

    func toggleFloatingMoodboard(boardId: String? = nil) {
        FloatingMoodboardController.shared.toggle(appState: self, boardId: boardId ?? activeMoodboardId)
    }

    func openFloatingMoodboard(boardId: String? = nil) {
        _ = FloatingMoodboardController.shared.show(appState: self, boardId: boardId ?? activeMoodboardId)
    }

    /// Computes live AI & MCP privacy firewall counts off the MainActor for settings UI and diagnostics.
    func computePrivacyFirewallStats() async -> PrivacyFirewallStats {
        guard let lib = libHandle else { return .empty }
        let mcpFolders = restrictedMCPFolderIds()
        let aiFolders = restrictedAIFolderIds()
        let mcpFolderCount = mcpFolders.count
        let aiFolderCount = aiFolders.count

        return await Task.detached(priority: .utility) {
            let total = lib.itemCount
            var alive = 0
            var mcpHiddenAssets = 0
            var aiBlockedAssets = 0
            for i in 0..<total {
                guard let brief = lib.itemBrief(itemIdx: UInt32(i)), brief.isDeleted != true else {
                    continue
                }
                alive += 1
                let flags = brief.parsedPrivacyFlags
                let folderBlocksMCP = !mcpFolders.isEmpty && brief.folders.contains { mcpFolders.contains($0) }
                let folderBlocksAI = !aiFolders.isEmpty && brief.folders.contains { aiFolders.contains($0) }
                if !flags.mcpVisible || folderBlocksMCP {
                    mcpHiddenAssets += 1
                }
                if !flags.aiIndexingAllowed || folderBlocksAI {
                    aiBlockedAssets += 1
                }
            }
            return PrivacyFirewallStats(
                mcpHiddenFolderCount: mcpFolderCount,
                aiBlockedFolderCount: aiFolderCount,
                mcpHiddenAssetCount: mcpHiddenAssets,
                aiBlockedAssetCount: aiBlockedAssets,
                totalAliveAssets: alive
            )
        }.value
    }

    func applyAppearance() {
        switch appearanceMode {
        case .system:
            NSApp?.appearance = nil
        case .light:
            NSApp?.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp?.appearance = NSAppearance(named: .darkAqua)
        }
    }

    func applyAppIcon() {
        TroveAppIconRenderer.apply(style: appIconStyle)
    }

    func toggleInspector() {
        if #available(macOS 14.0, *) {
            if !NSApp.sendAction(#selector(NSSplitViewController.toggleInspector(_:)), to: nil, from: nil) {
                inspector.isPresented.toggle()
            }
        } else {
            inspector.isPresented.toggle()
        }
    }

    func syncHudState() {
        let sc = selectedItemIndices.count
        let batch = sc >= 2
        if hudState.selectedCount != sc { hudState.selectedCount = sc }
        if hudState.hasBatchSelection != batch { hudState.hasBatchSelection = batch }
        if hudState.layoutCols != layoutCols { hudState.layoutCols = layoutCols }
        if hudState.layoutRevision != layoutRevision { hudState.layoutRevision = layoutRevision }
        if abs(hudState.viewportWidth - viewportWidth) > 0.5 { hudState.viewportWidth = viewportWidth }
    }

    func openAIStudio(tab: AIStudioTab = .overview) {
        aiStudioTab = tab
        showAIStudioSheet = true
    }

    func openSetupWizard(_ mode: LibrarySetupWizardMode) {
        showSetupWizard = mode
    }

    func openLibraryManager() {
        WorkspaceWindowManager.shared.openLibraryManager(from: self)
    }

    func dismissLibraryManagerAndRun(_ action: @escaping @MainActor () -> Void) {
        WorkspaceWindowManager.shared.dismissLibraryManagerAndRun(from: self, action)
    }

    func openBatchSheet(_ route: BatchSheetRoute) {
        activeBatchSheet = route
    }

    func openExportSheet(itemIds: [String]? = nil) {
        activeBatchSheet = .export(itemIds: itemIds)
    }

    var undoMenuTitle: String {
        if canUndo && !undoLabel.isEmpty {
            return TroveL10n.f("undo.with_label", fallback: "撤销 %@", undoLabel)
        }
        return TroveL10n.t("menu.undo", fallback: "撤销")
    }

    var redoMenuTitle: String {
        if canRedo && !redoLabel.isEmpty {
            return TroveL10n.f("redo.with_label", fallback: "重做 %@", redoLabel)
        }
        return TroveL10n.t("menu.redo", fallback: "重做")
    }

    var supportsRedo: Bool {
        libraryKind != .eagleLegacy
    }

    var isInPlaceLibrary: Bool {
        libraryKind == .inPlaceFolder
    }

    var physicalFolderTree: [FolderTreeNode] {
        folderTree.filter(\.isPhysicalFS)
    }

    var virtualFolderTree: [FolderTreeNode] {
        folderTree.filter(\.isVirtual)
    }

    /// Writable flat folders only: excludes read-only physical filesystem mirrors in In-Place mode.
    var writableFolders: [FlatFolderItem] {
        summary.writableFolders
    }

    /// Writable folder tree only: excludes read-only physical filesystem mirrors in In-Place mode.
    var writableFolderTree: [FolderTreeNode] {
        if libraryKind == .inPlaceFolder {
            return folderTree.filter { !$0.isPhysicalFS }
        }
        return folderTree
    }

    /// True when the active sidebar scope is a read-only In-Place physical filesystem mirror folder.
    var isViewingReadOnlyPhysicalFolder: Bool {
        guard libraryKind == .inPlaceFolder, case .folder(let fid) = scope else { return false }
        return summary.folderById[fid]?.isPhysicalFS == true
    }

    /// Returns the active scope's folder ID only when it accepts writable asset assignments
    /// (excludes read-only physical filesystem mirrors in In-Place mode).
    var activeWritableScopeFolderId: String? {
        guard case .folder(let fid) = scope else { return nil }
        if libraryKind == .inPlaceFolder,
           summary.folderById[fid]?.isPhysicalFS == true
        {
            return nil
        }
        return fid
    }

    var trashScopeTitle: String {
        libraryKind == .inPlaceFolder
            ? TroveL10n.t("term.hidden_assets", fallback: "已隐藏素材")
            : TroveL10n.t("term.trash", fallback: "废纸篓")
    }

    var trashScopeSymbol: String {
        libraryKind == .inPlaceFolder ? "eye.slash" : "trash"
    }

    var moveToTrashActionTitle: String {
        libraryKind == .inPlaceFolder
            ? TroveL10n.t("term.hide_or_trash", fallback: "隐藏或移到废纸篓…")
            : TroveL10n.t("term.move_to_trash", fallback: "移到废纸篓")
    }

    var restoreFromTrashActionTitle: String {
        libraryKind == .inPlaceFolder
            ? TroveL10n.t("term.restore_hidden", fallback: "还原已隐藏素材")
            : TroveL10n.t("term.restore_trash", fallback: "从废纸篓还原")
    }

    func effectiveFolderColor(folderId: String, fallback: String?) -> String? {
        if let custom = customFolderColors[folderId], !custom.isEmpty {
            return custom
        }
        return fallback
    }

    func setCustomFolderColor(_ hex: String?, for folderId: String) {
        let clean = hex?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if clean.isEmpty {
            customFolderColors.removeValue(forKey: folderId)
        } else {
            customFolderColors[folderId] = clean
        }
        if !libraryPath.isEmpty && shouldPersistUserPreferences {
            let key = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
            TrovePaths.saveFolderColors(customFolderColors, forLibraryKey: key)
        }
    }

    func persistShelfItemIds() {
        guard !libraryPath.isEmpty, shouldPersistUserPreferences else { return }
        let key = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        TrovePaths.saveShelfItemIds(shelfItemIds, forLibraryKey: key)
    }

    func rotationQuarters(for itemId: String) -> Int {
        ((itemRotationQuarters[itemId] ?? 0) % 4 + 4) % 4
    }

    func setRotationQuarters(_ quarters: Int, for itemId: String) {
        let norm = ((quarters % 4) + 4) % 4
        if norm == 0 {
            itemRotationQuarters.removeValue(forKey: itemId)
        } else {
            itemRotationQuarters[itemId] = norm
        }
        if !libraryPath.isEmpty && shouldPersistUserPreferences {
            let key = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
            TrovePaths.saveLightboxRotations(itemRotationQuarters, forLibraryKey: key)
        }
    }

    /// True when any long-running process (AI indexing/download, library create/mount/migrate/open,
    /// import, Apple Photos sync/import, cloud hydrate/migrate, export, duplicate scan/merge,
    /// maintenance, transcription) is running in this session so closing a window preserves work
    /// out of sight rather than terminating the session.
    var hasActiveLongRunningTasks: Bool {
        isLoadingLibrary
            || isReconcilingInPlace
            || isPerformingInPlaceSystemTrash
            || importController.isImporting
            || ingestManager.isScanningWatch
            || vision.isIndexingOCR
            || vision.isIndexingVision
            || semanticEngine.isBuilding
            || semanticEngine.isIndexingVideoKeyframes
            || faceEngine.isScanning
            || aiModels.downloadProgress.isActive
            || backgroundAIQueue.isRunning
            || cloudHydration.isHydrating
            || cloudMigrator.phase.isActive
            || applePhotosSync.isSyncing
            || libraryOps.hasActiveOperations
            || exportController.hasActiveExports
            || duplicateController.hasActiveWork
            || SmartCullingEngine.shared.isAnalyzing
            || LocalVLMHub.shared.isEnriching
            || MediaTranscriptionManager.shared.hasActiveTranscriptions
    }

    /// Unified active background task list powering the Sidebar Multi-Task Activity Queue Popover.
    var activeActivityTasks: [ActivityTaskItem] {
        var list: [ActivityTaskItem] = []

        if isLoadingLibrary {
            list.append(ActivityTaskItem(
                id: "lib.open.\(String(windowSessionId.uuidString.prefix(8)))",
                kind: .libraryOpen,
                title: TroveL10n.t("task.library_open", fallback: "正在打开与索引资源库"),
                detail: libraryName,
                fraction: 0,
                isIndeterminate: true,
                canCancel: false,
                onCancel: nil
            ))
        }

        if let p = importController.progress, p.isActive {
            let detail = p.currentFileName.isEmpty
                ? "\(p.processedFiles) / \(max(1, p.totalFiles))"
                : "\(p.processedFiles)/\(max(1, p.totalFiles)) · \(p.currentFileName)"
            list.append(ActivityTaskItem(
                id: "import.\(p.jobId)",
                kind: .import,
                title: p.phase == .scanning
                    ? TroveL10n.t("task.import_scanning", fallback: "扫描导入文件")
                    : TroveL10n.t("task.import_streaming", fallback: "流式导入素材"),
                detail: detail,
                fraction: p.fraction,
                isIndeterminate: p.totalFiles <= 0,
                canCancel: !p.isCancelling,
                onCancel: { [weak self] in self?.importController.cancelCurrentImport() }
            ))
        }

        if ingestManager.isScanningWatch {
            list.append(ActivityTaskItem(
                id: "ingest.watch.scan",
                kind: .import,
                title: TroveL10n.t("task.watch_scan", fallback: "扫描监听文件夹"),
                detail: TroveL10n.t("task.watch_scan.detail", fallback: "自动导入新增素材"),
                fraction: 0,
                isIndeterminate: true,
                canCancel: false,
                onCancel: nil
            ))
        }

        if isReconcilingInPlace {
            list.append(ActivityTaskItem(
                id: "reconcile.inplace.\(String(windowSessionId.uuidString.prefix(8)))",
                kind: .reconcile,
                title: TroveL10n.t("task.reconcile", fallback: "原位目录对账"),
                detail: TroveL10n.t("task.reconcile.detail", fallback: "同步磁盘变更与侧车元数据"),
                fraction: 0,
                isIndeterminate: true,
                canCancel: false,
                onCancel: nil
            ))
        }

        if isPerformingInPlaceSystemTrash {
            list.append(ActivityTaskItem(
                id: "inplace.trash.\(String(windowSessionId.uuidString.prefix(8)))",
                kind: .batchOperation,
                title: TroveL10n.t("task.inplace_trash", fallback: "移到系统废纸篓"),
                detail: TroveL10n.t("task.inplace_trash.detail", fallback: "正在将选中文件移入废纸篓"),
                fraction: 0,
                isIndeterminate: true,
                canCancel: false,
                onCancel: nil
            ))
        }

        if applePhotosSync.isSyncing {
            let total = applePhotosSync.totalCount
            let done = applePhotosSync.processedCount
            let detail = total > 0
                ? "\(done) / \(total) · \(applePhotosSync.phaseLabel)"
                : applePhotosSync.phaseLabel
            list.append(ActivityTaskItem(
                id: "apple_photos.sync.\(ObjectIdentifier(applePhotosSync).hashValue)",
                kind: .applePhotosSync,
                title: TroveL10n.t("task.apple_photos_sync", fallback: "同步 Apple 照片索引"),
                detail: detail,
                fraction: total > 0 ? min(1.0, Double(done) / Double(total)) : 0,
                isIndeterminate: total <= 0,
                canCancel: true,
                onCancel: { [weak self] in self?.applePhotosSync.cancelActiveSync() }
            ))
        }

        if vision.isIndexingOCR {
            list.append(ActivityTaskItem(
                id: "vision.ocr",
                kind: .ocr,
                title: TroveL10n.t("task.ocr", fallback: "OCR 文字索引"),
                detail: "\(vision.ocrProcessedCount) / \(max(1, vision.ocrTotalCandidates))",
                fraction: vision.ocrProgress,
                isIndeterminate: vision.ocrTotalCandidates <= 0,
                canCancel: true,
                onCancel: { [weak self] in self?.vision.cancelOCR() },
                onOpenUI: { [weak self] in self?.openAIStudio(tab: .overview) }
            ))
        }

        if vision.isIndexingVision {
            list.append(ActivityTaskItem(
                id: "vision.fp",
                kind: .vision,
                title: TroveL10n.t("task.vision", fallback: "视觉特征指纹"),
                detail: "\(vision.visionProcessedCount) / \(max(1, vision.visionTotalCandidates))",
                fraction: vision.visionProgress,
                isIndeterminate: vision.visionTotalCandidates <= 0,
                canCancel: true,
                onCancel: { [weak self] in self?.vision.cancelFeaturePrints() },
                onOpenUI: { [weak self] in self?.openAIStudio(tab: .overview) }
            ))
        }

        if semanticEngine.isBuilding {
            list.append(ActivityTaskItem(
                id: "ai.semantic",
                kind: .semantic,
                title: TroveL10n.t("task.semantic", fallback: "SigLIP 2 语义索引"),
                detail: "\(semanticEngine.indexedCount) / \(max(1, semanticEngine.totalCandidates))",
                fraction: semanticEngine.buildProgress,
                isIndeterminate: semanticEngine.totalCandidates <= 0,
                canCancel: true,
                onCancel: { [weak self] in self?.semanticEngine.cancelBuild() },
                onOpenUI: { [weak self] in self?.openAIStudio(tab: .overview) }
            ))
        }

        if faceEngine.isScanning {
            list.append(ActivityTaskItem(
                id: "ai.face",
                kind: .face,
                title: TroveL10n.t("task.face", fallback: "人物检测与聚类"),
                detail: "\(faceEngine.scannedCount) / \(max(1, faceEngine.totalCandidates))",
                fraction: faceEngine.scanProgress,
                isIndeterminate: faceEngine.totalCandidates <= 0,
                canCancel: true,
                onCancel: { [weak self] in self?.faceEngine.cancelScan() },
                onOpenUI: { [weak self] in self?.openAIStudio(tab: .overview) }
            ))
        }

        if cloudHydration.isHydrating {
            let cur = cloudHydration.currentFileName
            let done = cloudHydration.completedCount
            let total = max(1, cloudHydration.totalQueuedCount)
            let detail = cur.isEmpty ? "\(done) / \(total)" : "\(done)/\(total) · \(cur)"
            list.append(ActivityTaskItem(
                id: "cloud.hydrate.\(ObjectIdentifier(cloudHydration).hashValue)",
                kind: .cloudHydrate,
                title: TroveL10n.t("task.cloud_hydrate", fallback: "从 iCloud 下载素材"),
                detail: detail,
                fraction: cloudHydration.overallFraction,
                isIndeterminate: cloudHydration.overallFraction <= 0,
                canCancel: true,
                onCancel: { [weak self] in
                    guard let self else { return }
                    self.cloudHydration.cancelAll(provider: self.cloudProvider)
                }
            ))
        }

        if cloudMigrator.phase.isActive {
            list.append(ActivityTaskItem(
                id: "cloud.migrate.\(ObjectIdentifier(cloudMigrator).hashValue)",
                kind: .cloudMigrate,
                title: TroveL10n.t("task.cloud_migrate", fallback: "iCloud 资源库迁移"),
                detail: cloudMigrator.detailText.isEmpty ? cloudMigrator.phase.label : cloudMigrator.detailText,
                fraction: cloudMigrator.progress,
                isIndeterminate: cloudMigrator.progress <= 0.05,
                canCancel: true,
                onCancel: { [weak self] in self?.cloudMigrator.cancel() },
                onOpenUI: { [weak self] in self?.openBatchSheet(.cloudMove) }
            ))
        }

        switch cloudSyncState {
        case .hydratingIndex(let frac):
            list.append(ActivityTaskItem(
                id: "cloud.sync.index",
                kind: .cloudSync,
                title: TroveL10n.t("task.cloud_sync_index", fallback: "获取 iCloud 资源库索引"),
                detail: cloudSyncState.label,
                fraction: frac,
                isIndeterminate: frac <= 0,
                canCancel: false,
                onCancel: nil
            ))
        case .remoteReloading:
            list.append(ActivityTaskItem(
                id: "cloud.sync.reload",
                kind: .cloudSync,
                title: TroveL10n.t("task.cloud_sync_reload", fallback: "同步远端 Mac 更新"),
                detail: TroveL10n.t("task.cloud_sync_reload.detail", fallback: "重新加载 catalog.sqlite"),
                fraction: 0,
                isIndeterminate: true,
                canCancel: false,
                onCancel: nil
            ))
        default:
            break
        }

        let dl = aiModels.downloadProgress
        if dl.isActive {
            list.append(ActivityTaskItem(
                id: "ai.model.\(dl.packId ?? "dl")",
                kind: .modelDownload,
                title: TroveL10n.t("task.model_download", fallback: "下载本地 AI 模型"),
                detail: dl.phase.isEmpty ? "\(Int(dl.fraction * 100))%" : dl.phase,
                fraction: dl.fraction,
                isIndeterminate: dl.fraction <= 0,
                canCancel: true,
                onCancel: { [weak self] in self?.aiModels.cancelInstall() },
                onOpenUI: { [weak self] in self?.openAIStudio(tab: .models) }
            ))
        }

        return list
    }

    /// Merges session-local `activeActivityTasks` with global `TroveBackgroundScheduler` tasks
    /// (deduplicating tasks tracked by both subsystems) as the single source of truth for Sidebar,
    /// collapsed-sidebar pill, and Diagnostics.
    func mergedActivityTasks(
        schedulerTasks: [ActivityTask]? = nil
    ) -> [ActivityTaskItem] {
        let resolvedSchedulerTasks = schedulerTasks ?? TroveBackgroundScheduler.shared.activeTasks
        var list = activeActivityTasks
        var seenIds = Set<String>(list.map(\.id))

        for st in resolvedSchedulerTasks {
            if st.kind == .semanticIndex && semanticEngine.isBuilding && st.id == "ai.semantic.index" { continue }
            if st.kind == .faceScan && faceEngine.isScanning { continue }
            if st.kind == .ocr && vision.isIndexingOCR { continue }
            if st.kind == .featurePrint && vision.isIndexingVision { continue }
            if st.kind == .modelDownload && aiModels.downloadProgress.isActive { continue }
            if st.kind == .importAssets && importController.isImporting && st.id.hasPrefix("import.") { continue }
            if st.kind == .inPlaceReconcile && isReconcilingInPlace && seenIds.contains(st.id) { continue }
            if seenIds.contains(st.id) { continue }
            seenIds.insert(st.id)

            let mappedKind: ActivityTaskKind = {
                switch st.kind {
                case .semanticIndex: return .semantic
                case .faceScan: return .face
                case .ocr: return .ocr
                case .featurePrint: return .vision
                case .smartCulling: return .smartCulling
                case .vlmEnrichment: return .vlmEnrichment
                case .modelDownload: return .modelDownload
                case .l0Bake: return .l0Bake
                case .inPlaceReconcile: return .reconcile
                case .silentIncremental: return .silentIncremental
                case .libraryCreate: return .libraryCreate
                case .libraryOpen: return .libraryOpen
                case .libraryMount: return .libraryMount
                case .libraryMigrate: return .libraryMigrate
                case .importAssets: return .import
                case .applePhotosSync: return .applePhotosSync
                case .applePhotosImport: return .applePhotosImport
                case .exportAssets: return .exportAssets
                case .duplicateScan: return .duplicateScan
                case .duplicateMerge: return .duplicateMerge
                case .cloudHydrate: return .cloudHydrate
                case .cloudMigrate: return .cloudMigrate
                case .cloudConflict: return .cloudConflict
                case .audioTranscribe: return .audioTranscribe
                case .maintenance: return .maintenance
                case .batchOperation: return .batchOperation
                case .custom: return .custom
                }
            }()

            let stateBadge = (st.state == .running || st.state == .queued) ? "" : " · \(st.state.statusLabel)"
            let detailText = st.detail.isEmpty
                ? (st.total > 0 ? "\(st.processed)/\(st.total)\(stateBadge)" : st.state.statusLabel)
                : "\(st.detail)\(stateBadge)"
            let taskId = st.id
            let cancelAction: (@MainActor () -> Void)? = st.canCancel ? { @MainActor in
                TroveBackgroundScheduler.shared.cancelTask(id: taskId)
            } : nil
            let togglePauseAction: (@MainActor () -> Void)? = st.canPause ? { @MainActor in
                TroveBackgroundScheduler.shared.togglePauseTask(id: taskId)
            } : nil
            let openUIAction: (@MainActor () -> Void)? = st.canOpenUI ? { @MainActor in
                TroveBackgroundScheduler.shared.openTaskUI(id: taskId)
            } : nil

            list.append(ActivityTaskItem(
                id: taskId,
                kind: mappedKind,
                title: st.title,
                detail: detailText,
                fraction: st.progress ?? 0,
                isIndeterminate: st.progress == nil,
                canCancel: st.canCancel,
                onCancel: cancelAction,
                canPause: st.canPause,
                isPaused: st.state == .pausedUser,
                onTogglePause: togglePauseAction,
                onOpenUI: openUIAction
            ))
        }
        return list
    }

    func openSettings(tab: SettingsTab = .general) {
        selectedSettingsTab = tab
        if !(NSApp?.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) ?? false) {
            _ = NSApp?.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
        NSApp?.troveActivate()
    }

    func showToast(_ message: String) {
        let lower = message.lowercased()
        let autoUndo = canUndo && (
            message.contains("⌘Z")
                || message.contains("已归档")
                || message.contains("已删除")
                || message.contains("已更新")
                || message.contains("已移入")
                || message.contains("已隐藏")
                || message.contains("已添加标签")
                || message.contains("已重命名")
                || lower.contains("archived")
                || lower.contains("deleted")
                || lower.contains("updated")
                || lower.contains("moved")
                || lower.contains("hidden")
                || lower.contains("tagged")
                || lower.contains("renamed")
        )
        let sev: ToastSeverity = (message.contains("失败") || message.contains("拒绝") || message.contains("冲突")
            || lower.contains("error") || lower.contains("failed") || lower.contains("denied") || lower.contains("conflict"))
            ? .warning : .info
        showToast(message, severity: sev, undoable: autoUndo)
    }

    func showToast(
        _ message: String,
        severity: ToastSeverity = .info,
        undoable: Bool = false,
        viewActionTitle: String? = nil,
        onView: (@MainActor () -> Void)? = nil
    ) {
        var undoAction: (@MainActor () -> Void)? = nil
        if undoable {
            undoAction = { @MainActor [weak self] in
                self?.undoLast()
            }
        }
        let item = InteractiveToastItem(
            message: message,
            severity: severity,
            showsUndo: undoable && isWritable,
            viewActionTitle: viewActionTitle,
            onUndo: undoAction,
            onView: onView
        )
        // Deduplicate identical consecutive message
        if let last = toastQueue.last, last.message == message {
            toastQueue.removeLast()
        }
        toastQueue.append(item)
        if toastQueue.count > 4 {
            toastQueue.removeFirst(toastQueue.count - 4)
        }
        toastMessage = message
        scheduleToastDismiss()
    }

    func dismissToast(id: UUID) {
        toastQueue.removeAll { $0.id == id }
        toastMessage = toastQueue.last?.message
        if toastQueue.isEmpty {
            toastTask?.cancel()
            toastTask = nil
        } else if !isToastHoverPaused {
            scheduleToastDismiss()
        }
    }

    func dismissAllToasts() {
        toastTask?.cancel()
        toastTask = nil
        toastQueue.removeAll()
        toastMessage = nil
    }

    func setToastHoverPaused(_ paused: Bool) {
        isToastHoverPaused = paused
        if paused {
            toastTask?.cancel()
            toastTask = nil
        } else if !toastQueue.isEmpty {
            scheduleToastDismiss()
        }
    }

    private func scheduleToastDismiss() {
        toastTask?.cancel()
        guard !isToastHoverPaused, let visible = toastQueue.last else { return }
        let targetId = visible.id
        let hasInteractive = visible.showsUndo || visible.onView != nil
        let delayNs: UInt64 = hasInteractive ? 4_200_000_000 : 2_800_000_000
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delayNs)
            guard !Task.isCancelled else { return }
            guard let self, !self.isToastHoverPaused else { return }
            self.toastQueue.removeAll { $0.id == targetId }
            self.toastMessage = self.toastQueue.last?.message
            if !self.toastQueue.isEmpty {
                self.scheduleToastDismiss()
            }
        }
    }

    // MARK: - Navigation & Scope Metadata

    var currentScopeTitle: String {
        switch scope {
        case .all: return TroveL10n.t("scope.all", fallback: "全部素材")
        case .inbox: return TroveL10n.t("scope.inbox", fallback: "收件箱")
        case .unfiled: return TroveL10n.t("scope.unfiled", fallback: "未分类")
        case .untagged: return TroveL10n.t("scope.untagged", fallback: "无标签")
        case .missing: return TroveL10n.t("scope.missing", fallback: "缺失文件")
        case .cloudOnly: return TroveL10n.t("scope.cloud_only", fallback: "仅在 iCloud")
        case .trash: return trashScopeTitle
        case .triagePick: return TroveL10n.t("scope.pick", fallback: "精选")
        case .triageReject: return TroveL10n.t("scope.reject", fallback: "淘汰")
        case .stacks: return TroveL10n.t("scope.stacks", fallback: "叠放组")
        case .people: return TroveL10n.t("scope.people", fallback: "人物")
        case .moodboards: return TroveL10n.t("scope.moodboards", fallback: "情绪板")
        case .folder(let id):
            return flatFolders.first(where: { $0.id == id })?.name ?? TroveL10n.t("scope.folder_fallback", fallback: "文件夹")
        case .smartFolder(let id):
            return smartFolders.first(where: { $0.id == id })?.name ?? TroveL10n.t("scope.smart_folder_fallback", fallback: "智能文件夹")
        case .tag(let name):
            return "#\(name)"
        case .person(let name):
            return name
        case .format(let key):
            return formatCounts.first(where: { $0.key == key })?.label ?? key.uppercased()
        case .ext(let ext):
            return ext.uppercased()
        case .domain(let d):
            return d.displayName
        }
    }

    var currentScopeSubtitle: String {
        guard libHandle != nil else {
            return TroveL10n.t("scope.subtitle.empty", fallback: "打开或拖入资源库开始浏览")
        }
        switch scope {
        case .people:
            let visiblePeople = faceEngine.people.reduce(0) { acc, p in
                acc + ((!(p.hidden ?? false) && p.n > 0) ? 1 : 0)
            }
            return TroveL10n.f(
                "scope.subtitle.people_fmt",
                fallback: "%@ 位人物 · %@ 张人脸",
                TroveFormat.count(visiblePeople),
                TroveFormat.count(faceEngine.totalFaces)
            )
        case .person(let name):
            if let person = faceEngine.person(matchingDisplayLabel: name) {
                return TroveL10n.f(
                    "scope.subtitle.person_stats",
                    fallback: "%@ 项 · %@ 张人脸 · %@",
                    TroveFormat.count(matchedTotal),
                    TroveFormat.count(person.n),
                    TroveFormat.bytesU64(matchedBytes)
                )
            }
            return TroveL10n.f(
                "scope.subtitle.stats",
                fallback: "%@ 项 · %@",
                TroveFormat.count(matchedTotal),
                TroveFormat.bytesU64(matchedBytes)
            )
        default:
            return TroveL10n.f(
                "scope.subtitle.stats",
                fallback: "%@ 项 · %@",
                TroveFormat.count(matchedTotal),
                TroveFormat.bytesU64(matchedBytes)
            )
        }
    }

    var currentScopeSymbol: String {
        switch scope {
        case .all: return "square.grid.2x2"
        case .inbox: return "tray.and.arrow.down"
        case .unfiled: return "tray"
        case .untagged: return "tag.slash"
        case .missing: return "exclamationmark.triangle"
        case .cloudOnly: return "icloud.and.arrow.down"
        case .trash: return trashScopeSymbol
        case .triagePick: return "checkmark.circle"
        case .triageReject: return "xmark.circle"
        case .stacks: return "square.stack.3d.up"
        case .people: return "person.2"
        case .moodboards: return "rectangle.3.group"
        case .folder: return "folder.fill"
        case .smartFolder: return "sparkles.rectangle.stack"
        case .tag: return "tag"
        case .person: return "person.crop.circle"
        case .format(let key): return TroveFormat.sfSymbol(forFormatKey: key)
        case .ext(let e): return TroveFormat.sfSymbol(forExt: e)
        case .domain(let d): return d.sfSymbol
        }
    }

    /// Effective layout mode byte (`0..=7`) honoring active Workspace Lens without breaking persisted `WallLayoutMode` `0..=3`.
    var effectiveLayoutModeRaw: UInt8 {
        if lensState.resolvedLens == .listTable {
            return WallLayoutMode.list.rawValue
        }
        if let overrideCode = lensState.resolvedLens.layoutModeOverrideCode(videoDisplayMode: videoLensState.displayMode) {
            return overrideCode
        }
        return layoutMode.rawValue
    }

    /// Effective `TroveLayoutParamsV3.lens_flags` byte (`bit 0 = collapse_compounds`, `bit 1 = expand_font_family`).
    var effectiveLayoutLensFlags: UInt8 {
        lensState.layoutLensFlags(collapseCompounds: displayOptions.collapseCompounds)
    }

    private func forwardChanges<T: ObservableObject>(from child: T) {
        child.objectWillChange
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
            .store(in: &cancellables)
    }

    func setWorkspaceLens(_ lens: WorkspaceLens) {
        let prevResolved = lensState.resolvedLens
        lensState.setLens(lens, for: scope, fallbackLayoutMode: layoutMode)
        releaseLensCachesIfExited(from: prevResolved, to: lensState.resolvedLens)
        if lens == .listTable && layoutMode != .list {
            displayOptions.layoutMode = .list
            saveDisplayOptionsIfAllowed()
        } else if lens != .listTable && lens != .autoAdaptive && layoutMode == .list {
            displayOptions.layoutMode = .masonry
            saveDisplayOptionsIfAllowed()
        }
        pendingScrollAnchor = wallView?.captureScrollAnchor()
        if !isRestoringNavigationSnapshot {
            recordNavigationStateSnapshot(captureScrollAnchor: true)
        }
        let fontFilterChanged = fontLensState.hasActiveFontFilters && (prevResolved == .fontTryoutWall || lensState.resolvedLens == .fontTryoutWall)
        let videoFilterChanged = videoLensState.isAnyFilterActive && (prevResolved == .videoWall || lensState.resolvedLens == .videoWall)
        if fontFilterChanged || videoFilterChanged {
            runQueryAndLayout()
        } else {
            recomputeLayoutOnly()
        }
    }

    func currentNavigationQuerySnapshot() -> NavigationQuerySnapshot {
        NavigationQuerySnapshot(
            searchText: searchText,
            filters: filters,
            activeLens: lensState.activeLens,
            cloudFilterMode: cloudFilterMode
        )
    }

    private func syncNavScrollAnchorsCount() {
        if navHistory.isEmpty {
            navHistory = [.all]
            navCursor = 0
        }
        if navScrollAnchors.count < navHistory.count {
            navScrollAnchors.append(contentsOf: repeatElement(nil, count: navHistory.count - navScrollAnchors.count))
        } else if navScrollAnchors.count > navHistory.count {
            navScrollAnchors.removeLast(navScrollAnchors.count - navHistory.count)
        }
        if navQuerySnapshots.count < navHistory.count {
            let fill = currentNavigationQuerySnapshot()
            navQuerySnapshots.append(contentsOf: repeatElement(fill, count: navHistory.count - navQuerySnapshots.count))
        } else if navQuerySnapshots.count > navHistory.count {
            navQuerySnapshots.removeLast(navQuerySnapshots.count - navHistory.count)
        }
        navCursor = max(0, min(navHistory.count - 1, navCursor))
    }

    /// Captures the live `(scope, searchText, filters, activeLens, cloudFilterMode)` into `⌘[` / `⌘]`
    /// navigation history when any dimension has changed relative to the current cursor entry.
    func recordNavigationStateSnapshot(captureScrollAnchor: Bool = true) {
        guard !isRestoringNavigationSnapshot, libHandle != nil else { return }
        syncNavScrollAnchorsCount()
        let nextSnap = currentNavigationQuerySnapshot()
        if navHistory[navCursor] == scope && navQuerySnapshots[navCursor] == nextSnap {
            if captureScrollAnchor, !scope.isNonWallScope {
                navScrollAnchors[navCursor] = wallView?.captureScrollAnchor()
            }
            return
        }
        if captureScrollAnchor, !scope.isNonWallScope {
            navScrollAnchors[navCursor] = wallView?.captureScrollAnchor()
        }
        if navCursor < navHistory.count - 1 {
            navHistory.removeSubrange((navCursor + 1)..<navHistory.count)
            navScrollAnchors.removeSubrange((navCursor + 1)..<navScrollAnchors.count)
            navQuerySnapshots.removeSubrange((navCursor + 1)..<navQuerySnapshots.count)
        }
        navHistory.append(scope)
        navScrollAnchors.append(nil)
        navQuerySnapshots.append(nextSnap)
        if navHistory.count > 40 {
            navHistory.removeFirst()
            navScrollAnchors.removeFirst()
            navQuerySnapshots.removeFirst()
        }
        navCursor = navHistory.count - 1
        updateNavFlags()
    }

    func scheduleNavigationStateSnapshotCommit(delayNs: UInt64 = 550_000_000) {
        guard !isRestoringNavigationSnapshot, libHandle != nil else { return }
        navSnapshotPushDebounceTask?.cancel()
        navSnapshotPushDebounceTask = Task { @MainActor [weak self] in
            if delayNs > 0 {
                try? await Task.sleep(nanoseconds: delayNs)
            }
            guard !Task.isCancelled, let self else { return }
            self.navSnapshotPushDebounceTask = nil
            self.recordNavigationStateSnapshot(captureScrollAnchor: true)
        }
    }

    func setScope(
        _ next: SidebarScope,
        pushHistory: Bool = true,
        restoredScrollAnchor: (itemIdx: UInt32, offsetY: Float)? = nil
    ) {
        if case .folder(let fid) = next, isFolderHiddenInLockedVault(fid) {
            showLockedVaultBlockedToast()
            return
        }
        let previousScope = scope
        if previousScope == next { return }

        asyncQueryTask?.cancel()
        asyncQueryTask = nil
        searchDebounceTask?.cancel()
        searchDebounceTask = nil
        navSnapshotPushDebounceTask?.cancel()
        navSnapshotPushDebounceTask = nil
        semanticSearchTask?.cancel()
        semanticSearchTask = nil
        queryGeneration &+= 1

        if case .person = next {
            if isSemanticInputActive || activeWhitelistIds != nil || activeSimilarityBanner != nil {
                isSemanticSearching = false
                searchMode = .keyword
                semanticNegativeQuery = ""
                semanticReferenceItemIdx = nil
                semanticScoreById.removeAll()
                semanticStatusMessage = nil
                semanticLatencyMs = 0
                if searchText.trimmingCharacters(in: .whitespaces).hasPrefix("~") {
                    searchText = ""
                }
                activeWhitelistIds = nil
                activeSimilarityBanner = nil
                restorePreSimilaritySortIfNeeded()
            }
        }

        syncNavScrollAnchorsCount()
        if pushHistory, navCursor >= 0, navCursor < navHistory.count {
            if !previousScope.isNonWallScope {
                navScrollAnchors[navCursor] = wallView?.captureScrollAnchor()
            }
            navQuerySnapshots[navCursor] = currentNavigationQuerySnapshot()
        }
        if next == .moodboards && previousScope != .moodboards {
            capturePreservedLibrarySelection()
        } else if next != .moodboards {
            clearPreservedLibrarySelection()
        }
        scope = next
        let prevResolved = lensState.resolvedLens
        if !isRestoringNavigationSnapshot {
            lensState.applyScopeChange(next, fallbackLayoutMode: layoutMode)
        }
        releaseLensCachesIfExited(from: prevResolved, to: lensState.resolvedLens)
        if pushHistory {
            if navCursor < navHistory.count - 1 {
                navHistory.removeSubrange((navCursor + 1)..<navHistory.count)
                navScrollAnchors.removeSubrange((navCursor + 1)..<navScrollAnchors.count)
                navQuerySnapshots.removeSubrange((navCursor + 1)..<navQuerySnapshots.count)
            }
            navHistory.append(next)
            navScrollAnchors.append(nil)
            navQuerySnapshots.append(currentNavigationQuerySnapshot())
            if navHistory.count > 40 {
                navHistory.removeFirst()
                navScrollAnchors.removeFirst()
                navQuerySnapshots.removeFirst()
            }
            navCursor = navHistory.count - 1
            updateNavFlags()
        }
        clearSelection()
        if next.isNonWallScope {
            // Freeze Metal wall rendering immediately before SwiftUI swaps in PeopleView / MoodboardCanvasView
            // and skip running an unfiltered main-library query so the wall never flashes all assets.
            wallView?.pauseForScopeExit()
            wallView?.clearAnimatedRects()
            pendingScrollAnchor = nil
        } else {
            wallView?.clearAnimatedRects()
            wallView?.scrollToTop()
            pendingScrollAnchor = restoredScrollAnchor
            runQueryAndLayout()
        }
    }

    /// Returns to `.people` without duplicating history when the immediately preceding
    /// history entry is already `.people`.
    func navigateToPeopleOverview() {
        guard scope != .people else { return }
        if navCursor > 0 && navCursor - 1 < navHistory.count && navHistory[navCursor - 1] == .people {
            navBack()
        } else {
            setScope(.people)
        }
    }

    func navBack() {
        syncNavScrollAnchorsCount()
        guard navCursor > 0 else { return }
        if !scope.isNonWallScope && navCursor < navScrollAnchors.count {
            navScrollAnchors[navCursor] = wallView?.captureScrollAnchor()
        }
        navQuerySnapshots[navCursor] = currentNavigationQuerySnapshot()
        navCursor -= 1
        updateNavFlags()
        restoreNavigationHistoryEntry(at: navCursor)
    }

    func navForward() {
        syncNavScrollAnchorsCount()
        guard navCursor + 1 < navHistory.count else { return }
        if !scope.isNonWallScope && navCursor >= 0 && navCursor < navScrollAnchors.count {
            navScrollAnchors[navCursor] = wallView?.captureScrollAnchor()
        }
        navQuerySnapshots[navCursor] = currentNavigationQuerySnapshot()
        navCursor += 1
        updateNavFlags()
        restoreNavigationHistoryEntry(at: navCursor)
    }

    private func restoreNavigationHistoryEntry(at index: Int) {
        guard index >= 0, index < navHistory.count else { return }
        syncNavScrollAnchorsCount()
        navSnapshotPushDebounceTask?.cancel()
        navSnapshotPushDebounceTask = nil
        let targetScope = navHistory[index]
        let targetSnap = navQuerySnapshots[index]
        let savedAnchor = navScrollAnchors[index]

        isRestoringNavigationSnapshot = true
        defer { isRestoringNavigationSnapshot = false }

        if filters != targetSnap.filters {
            filters = targetSnap.filters
        }
        if cloudFilterMode != targetSnap.cloudFilterMode {
            cloudFilterMode = targetSnap.cloudFilterMode
        }
        if searchText != targetSnap.searchText {
            searchText = targetSnap.searchText
        }
        if !targetSnap.searchText.trimmingCharacters(in: .whitespaces).hasPrefix("~"),
           searchMode == .semantic
        {
            searchMode = .keyword
        }
        let prevResolved = lensState.resolvedLens
        if lensState.activeLens != targetSnap.activeLens {
            lensState.setLens(targetSnap.activeLens, for: targetScope, fallbackLayoutMode: layoutMode, persist: false)
        } else {
            lensState.applyScopeChange(targetScope, fallbackLayoutMode: layoutMode)
        }
        releaseLensCachesIfExited(from: prevResolved, to: lensState.resolvedLens)

        if scope != targetScope {
            setScope(targetScope, pushHistory: false, restoredScrollAnchor: savedAnchor)
        } else if !targetScope.isNonWallScope {
            pendingScrollAnchor = savedAnchor
            runQueryAndLayout()
        }
    }

    func updateNavFlags() {
        canGoBack = navCursor > 0
        canGoForward = navCursor + 1 < navHistory.count
    }

    /// Keeps active `.person(...)` scope and navigation history in sync when a person is renamed or merged,
    /// collapsing any adjacent duplicates created by merging two previously visited people.
    func syncPersonScopeLabels(_ labelRemap: [String: String]) {
        guard !labelRemap.isEmpty else { return }
        syncNavScrollAnchorsCount()
        for idx in navHistory.indices {
            if case .person(let oldName) = navHistory[idx],
               let nextName = labelRemap[oldName],
               nextName != oldName
            {
                navHistory[idx] = .person(nextName)
            }
        }
        var dedupHistory: [SidebarScope] = []
        var dedupAnchors: [(itemIdx: UInt32, offsetY: Float)?] = []
        var dedupSnaps: [NavigationQuerySnapshot] = []
        dedupHistory.reserveCapacity(navHistory.count)
        dedupAnchors.reserveCapacity(navScrollAnchors.count)
        dedupSnaps.reserveCapacity(navQuerySnapshots.count)
        var nextCursor = 0
        for idx in navHistory.indices {
            let sc = navHistory[idx]
            let anc = navScrollAnchors[idx]
            let snp = navQuerySnapshots[idx]
            if let last = dedupHistory.last, last == sc, let lastSnap = dedupSnaps.last, lastSnap == snp {
                if idx <= navCursor {
                    dedupAnchors[dedupAnchors.count - 1] = anc ?? dedupAnchors[dedupAnchors.count - 1]
                }
                if idx == navCursor {
                    nextCursor = dedupHistory.count - 1
                }
            } else {
                dedupHistory.append(sc)
                dedupAnchors.append(anc)
                dedupSnaps.append(snp)
                if idx == navCursor {
                    nextCursor = dedupHistory.count - 1
                }
            }
        }
        if dedupHistory.isEmpty {
            dedupHistory = [.all]
            dedupAnchors = [nil]
            dedupSnaps = [.empty]
            nextCursor = 0
        }
        navHistory = dedupHistory
        navScrollAnchors = dedupAnchors
        navQuerySnapshots = dedupSnaps
        navCursor = max(0, min(navHistory.count - 1, nextCursor))
        updateNavFlags()

        if case .person(let curName) = scope,
           let nextName = labelRemap[curName],
           nextName != curName
        {
            scope = .person(nextName)
        }
    }

    /// Prunes removed `.person(...)` entries from navigation history and returns to the People overview
    /// if the currently viewed person no longer exists (e.g. all faces ignored/split, reclustered, or cleared).
    func fallbackFromRemovedPersonScope(validLabels: Set<String>) {
        syncNavScrollAnchorsCount()
        let currentRemoved: Bool = {
            if case .person(let curName) = scope, !validLabels.contains(curName) {
                return true
            }
            return false
        }()

        var prunedHistory: [SidebarScope] = []
        var prunedAnchors: [(itemIdx: UInt32, offsetY: Float)?] = []
        var prunedSnaps: [NavigationQuerySnapshot] = []
        prunedHistory.reserveCapacity(navHistory.count)
        prunedAnchors.reserveCapacity(navScrollAnchors.count)
        prunedSnaps.reserveCapacity(navQuerySnapshots.count)
        var nextCursor = 0

        for idx in navHistory.indices {
            let sc = navHistory[idx]
            if case .person(let lbl) = sc, !validLabels.contains(lbl) {
                continue
            }
            let anc = navScrollAnchors[idx]
            let snp = navQuerySnapshots[idx]
            if let last = prunedHistory.last, last == sc, let lastSnap = prunedSnaps.last, lastSnap == snp {
                if idx <= navCursor {
                    prunedAnchors[prunedAnchors.count - 1] = anc ?? prunedAnchors[prunedAnchors.count - 1]
                    nextCursor = prunedHistory.count - 1
                }
            } else {
                prunedHistory.append(sc)
                prunedAnchors.append(anc)
                prunedSnaps.append(snp)
                if idx <= navCursor {
                    nextCursor = prunedHistory.count - 1
                }
            }
        }

        if prunedHistory.isEmpty {
            prunedHistory = [.all]
            prunedAnchors = [nil]
            prunedSnaps = [.empty]
            nextCursor = 0
        }

        navHistory = prunedHistory
        navScrollAnchors = prunedAnchors
        navQuerySnapshots = prunedSnaps
        navCursor = max(0, min(navHistory.count - 1, nextCursor))
        updateNavFlags()

        if currentRemoved {
            let reuseExistingPeopleSlot = (navHistory[navCursor] == .people)
            setScope(.people, pushHistory: !reuseExistingPeopleSlot)
        }
    }

    // MARK: - Practical Collector Closed-Loop Actions

    var canMutateManagedStore: Bool {
        isWritable
            && !hasSyncConflict
            && cloudConflictVersions.isEmpty
            && !isHydratingLibraryIndex
            && cloudSoftLeasePeer == nil
            && !isInPlaceOfflineReadOnly
    }

    var currentVaultLibraryKey: String? {
        if !extendedMeta.currentLibraryKey.isEmpty {
            return extendedMeta.currentLibraryKey
        }
        if !libraryPath.isEmpty {
            return TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        }
        return nil
    }

    func isFolderHiddenInLockedVault(_ folderId: String) -> Bool {
        let hidden = privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        return !hidden.isEmpty && hidden.contains(folderId)
    }

    func isItemHiddenInLockedVault(itemIdx: UInt32) -> Bool {
        let hidden = privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        guard !hidden.isEmpty, let brief = libHandle?.itemBrief(itemIdx: itemIdx) else { return false }
        return brief.folders.contains(where: { hidden.contains($0) })
    }

    func isItemHiddenInLockedVault(itemId: String) -> Bool {
        guard let idx = itemIndex(forItemId: itemId) else { return false }
        return isItemHiddenInLockedVault(itemIdx: idx)
    }

    func vaultExclusionQueryClause(hiddenIds: Set<String>? = nil) -> String {
        let hidden = hiddenIds ?? privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        guard !hidden.isEmpty else { return "" }
        return hidden.sorted()
            .map { "-folder:\(Self.quoteQueryValue($0))" }
            .joined(separator: " ")
    }

    func showLockedVaultBlockedToast() {
        showToast(
            TroveL10n.t("privacy.vault.sidebar.locked_header", fallback: "私密空间（已锁定）")
                + " · "
                + TroveL10n.t("privacy.vault.toolbar.unlock_hint", fallback: "使用触控 ID 解锁私密空间"),
            severity: .warning
        )
    }

    func handlePrivacyVaultStateChanged() {
        let hidden = privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        if !hidden.isEmpty {
            if case .folder(let fid) = scope, hidden.contains(fid) {
                scope = .all
                syncNavScrollAnchorsCount()
                var keptHistory: [SidebarScope] = []
                var keptAnchors: [(itemIdx: UInt32, offsetY: Float)?] = []
                var keptSnaps: [NavigationQuerySnapshot] = []
                for idx in navHistory.indices {
                    let sc = navHistory[idx]
                    if case .folder(let id) = sc, hidden.contains(id) {
                        continue
                    }
                    keptHistory.append(sc)
                    keptAnchors.append(navScrollAnchors[idx])
                    keptSnaps.append(navQuerySnapshots[idx])
                }
                if keptHistory.isEmpty {
                    navHistory = [.all]
                    navScrollAnchors = [nil]
                    navQuerySnapshots = [.empty]
                } else {
                    navHistory = keptHistory
                    navScrollAnchors = keptAnchors
                    navQuerySnapshots = keptSnaps
                }
                navCursor = max(0, min(navHistory.count - 1, navCursor))
                updateNavFlags()
                clearSelection()
            }

            // Always strip any locked vault items from active selection regardless of current scope
            // (.all, .tag, search, .person, .folder, etc.) so Inspector / batch actions never leak them.
            if !selectionState.selectedItemIndices.isEmpty, let lib = libHandle {
                let remaining = selectionState.selectedItemIndices.filter { idx in
                    !(lib.itemBrief(itemIdx: idx)?.folders.contains(where: { hidden.contains($0) }) ?? false)
                }
                if remaining.count != selectionState.selectedItemIndices.count {
                    if remaining.isEmpty {
                        clearSelection()
                    } else {
                        let nextPrimary: UInt32? = {
                            if let p = selectionState.primarySelectedIndex, remaining.contains(p) {
                                return p
                            }
                            return remaining.min()
                        }()
                        setSelection(remaining, primary: nextPrimary)
                    }
                    listView?.syncState()
                }
            }

            // Completely stop & clear AmbientAudioEngine if its loaded item belongs to a locked vault folder.
            if let playingId = AmbientAudioEngine.shared.currentAssetId,
               !playingId.isEmpty,
               isItemHiddenInLockedVault(itemId: playingId)
            {
                AmbientAudioEngine.shared.stop()
            }

            // Prune locked vault items from Shelf tray so thumbnails / export / drag-out never leak.
            if !shelfItemIds.isEmpty {
                let keptShelf = shelfItemIds.filter { !isItemHiddenInLockedVault(itemId: $0) }
                if keptShelf.count != shelfItemIds.count {
                    shelfItemIds = keptShelf
                }
            }

            if let lbIdx = lightboxItemIdx,
               let brief = libHandle?.itemBrief(itemIdx: lbIdx),
               brief.folders.contains(where: { hidden.contains($0) })
            {
                lightboxItemIdx = nil
                highlightReel.stop()
            }
            if let cmpIndices = compareItemIndices,
               cmpIndices.contains(where: { idx in
                   libHandle?.itemBrief(itemIdx: idx)?.folders.contains(where: { hidden.contains($0) }) == true
               })
            {
                compareItemIndices = nil
            }
            if let srvIndices = surveyItemIndices,
               srvIndices.contains(where: { idx in
                   libHandle?.itemBrief(itemIdx: idx)?.folders.contains(where: { hidden.contains($0) }) == true
               })
            {
                surveyItemIndices = nil
            }
            if let peek = contactPeekTarget,
               peek.itemIdx >= 0,
               let brief = libHandle?.itemBrief(itemIdx: UInt32(peek.itemIdx)),
               brief.folders.contains(where: { hidden.contains($0) })
            {
                contactPeekTarget = nil
            }

            // Also clear any Detached Stage (Lightbox / Compare) indices belonging to locked vault folders.
            let wm = WorkspaceWindowManager.shared
            if wm.activeAppState === self {
                if let detachedLb = wm.detachedLightboxItemIdx,
                   let brief = libHandle?.itemBrief(itemIdx: detachedLb),
                   brief.folders.contains(where: { hidden.contains($0) })
                {
                    wm.detachedLightboxItemIdx = nil
                }
                if let detachedCmp = wm.detachedCompareIndices {
                    let visibleCmp = detachedCmp.filter { idx in
                        !(libHandle?.itemBrief(itemIdx: idx)?.folders.contains(where: { hidden.contains($0) }) ?? false)
                    }
                    if visibleCmp.count != detachedCmp.count {
                        wm.detachedCompareIndices = visibleCmp.isEmpty ? nil : visibleCmp
                    }
                }
            }
        }
        runQueryAndLayout()
        loadPrimaryInspector(immediate: true)
        if scope == .people {
            objectWillChange.send()
        }
    }

    func toggleFolderInVault(_ folderId: String) {
        let cleanId = folderId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return }
        guard guardWritableForLibraryMutation() else { return }

        let libKey = currentVaultLibraryKey
        let currentlyInVault = privacyVault.vaultFolderIds(forLibraryKey: libKey).contains(cleanId)
        if currentlyInVault && !privacyVault.isVaultUnlocked(forLibraryKey: libKey) {
            Task { @MainActor [weak self] in
                guard let self else { return }
                let (ok, errMsg) = await self.privacyVault.authenticateAndUnlock(
                    reason: TroveL10n.t("privacy.vault.auth_remove_reason", fallback: "验证身份以将文件夹移出私密空间"),
                    libraryKey: self.currentVaultLibraryKey
                )
                guard ok else {
                    if let errMsg, !errMsg.isEmpty {
                        self.showToast(errMsg, severity: .warning)
                    }
                    return
                }
                self.commitFolderVaultChange(cleanId, inVault: false)
            }
            return
        }
        commitFolderVaultChange(cleanId, inVault: !currentlyInVault)
    }

    private func commitFolderVaultChange(_ folderId: String, inVault: Bool) {
        let ok = privacyVault.setFolderInVault(
            folderId,
            inVault: inVault,
            lib: libHandle,
            libraryKey: currentVaultLibraryKey,
            isReadOnly: !canMutateManagedStore
        )
        guard ok else {
            showToast(readOnlyReasonMessage, severity: .warning)
            return
        }
        if inVault {
            if libraryKind != .eagleLegacy {
                setFolderPrivacy(
                    folderId: folderId,
                    aiIndexingAllowed: false,
                    mcpVisible: false,
                    cloudAiAllowed: false
                )
            }
            showToast(TroveL10n.t("privacy.vault.toast.added", fallback: "已设为私密空间（同步关闭 AI 索引与 MCP 可见性）"))
        } else {
            showToast(TroveL10n.t("privacy.vault.toast.removed", fallback: "已将文件夹移出私密空间"))
        }
    }

    func startHighlightReelForCurrentScope() {
        guard let lib = libHandle, let qh = queryHandle else {
            showToast(TroveL10n.t("video.reel.empty_toast", fallback: "当前视图的视频尚无时间标记，在灯箱按 M 添加标记后即可高光连播"))
            return
        }
        let scanCap = min(qh.total, 2500)
        var videoItems: [(itemIdx: Int, itemId: String, title: String, duration: Double)] = []
        videoItems.reserveCapacity(min(scanCap, 500))
        for pos in 0..<scanCap {
            guard let idx = qh.itemIdx(at: pos),
                  let brief = lib.itemBrief(itemIdx: idx),
                  brief.isDeleted != true,
                  brief.missing != true
            else { continue }
            guard AssetTaxonomy.videoExts.contains(AssetTaxonomy.normalizeExt(brief.ext)) else { continue }
            videoItems.append((
                itemIdx: Int(idx),
                itemId: brief.id,
                title: brief.name,
                duration: brief.duration ?? 0
            ))
            if videoItems.count >= 500 {
                break
            }
        }
        let entries = HighlightReelState.buildQueue(
            from: videoItems,
            lib: lib,
            libraryKey: extendedMeta.currentLibraryKey
        )
        guard let first = entries.first else {
            showToast(TroveL10n.t("video.reel.empty_toast", fallback: "当前视图的视频尚无时间标记，在灯箱按 M 添加标记后即可高光连播"))
            return
        }
        highlightReel.start(entries: entries, startAt: 0)
        openLightbox(itemIdx: UInt32(first.itemIdx))
        showToast(TroveL10n.f("video.reel.started_toast", fallback: "已开启高光连播（共 %d 个标记片段）", entries.count))
    }

    func stopHighlightReel() {
        highlightReel.stop()
    }

    func toggleOrRerollVideoShuffle() {
        watchSortOverride = nil
        var next = UInt64.random(in: 1...UInt64.max)
        if next == videoShuffleSeed {
            next &+= 0x9E37_79B9_7F4A_7C15
            if next == 0 { next = 1 }
        }
        videoShuffleSeed = next
        runQueryAndLayout()
        showToast(TroveL10n.t("video.shuffle.rerolled", fallback: "已随机重排视频列表"))
    }

    func clearVideoShuffle() {
        guard videoShuffleSeed != nil else { return }
        videoShuffleSeed = nil
        runQueryAndLayout()
    }

    func openVideoContactPeek(itemIdx: Int) {
        guard itemIdx >= 0,
              let lib = libHandle,
              let brief = lib.itemBrief(itemIdx: UInt32(itemIdx))
        else { return }
        if isItemHiddenInLockedVault(itemIdx: UInt32(itemIdx)) {
            showLockedVaultBlockedToast()
            return
        }
        let path = lib.originalPath(itemIdx: UInt32(itemIdx)) ?? ""
        contactPeekTarget = VideoContactPeekTarget(
            id: "\(itemIdx):\(brief.id)",
            itemIdx: itemIdx,
            itemId: brief.id,
            title: brief.name,
            filePath: path,
            duration: brief.duration ?? 0,
            width: Int((brief.width ?? 0).rounded()),
            height: Int((brief.height ?? 0).rounded())
        )
    }

    @discardableResult
    func distillHighlightSubclip(
        sourceItemIdx: Int,
        trimmedURL: URL,
        markOriginalReject: Bool
    ) async -> Bool {
        let stdTrim = trimmedURL.standardizedFileURL.path
        let tmpRoot = FileManager.default.temporaryDirectory.standardizedFileURL.path
        let stateRoot = TrovePaths.stateRoot().standardizedFileURL.path
        defer {
            if stdTrim.hasPrefix(tmpRoot) || stdTrim.hasPrefix(stateRoot)
                || stdTrim.hasPrefix("/tmp/") || stdTrim.hasPrefix("/private/var/folders/")
            {
                try? FileManager.default.removeItem(at: trimmedURL)
            }
        }
        guard guardWritableForLibraryMutation() else { return false }
        guard let lib = libHandle, sourceItemIdx >= 0 else { return false }

        let srcIdx = UInt32(sourceItemIdx)
        let srcBrief = lib.itemBrief(itemIdx: srcIdx)
        let srcDetail = lib.itemDetailDict(itemIdx: srcIdx)
        let srcId = srcBrief?.id ?? ""
        let srcTags = srcBrief?.tags ?? []
        let srcFolders = srcBrief?.folders ?? []
        let srcStar = max(0, min(5, srcBrief?.star ?? 0))
        let srcAnnotation = ((srcDetail?["annotation"] as? String) ?? srcBrief?.annotation ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        let summary = await importController.importURLs(
            [trimmedURL],
            appState: self,
            targetFolderId: srcFolders.first,
            preserveFolderStructure: false,
            autoTags: srcTags,
            skipDuplicates: false,
            showToastOnComplete: false
        )
        guard libHandle === lib else { return false }
        guard summary.imported > 0, let newId = summary.importedIds.first, !newId.isEmpty else {
            let err = summary.errors.first ?? TroveL10n.t("video.distill.import_failed", fallback: "高光片段入库失败")
            showToast(err, severity: .error)
            return false
        }

        var inheritSpec: [String: Any] = [:]
        if srcStar > 0 {
            inheritSpec["star"] = srcStar
        }
        if !srcAnnotation.isEmpty {
            inheritSpec["annotation"] = srcAnnotation
        }
        if srcFolders.count > 1 {
            inheritSpec["addFolders"] = Array(srcFolders.dropFirst())
        }
        if !inheritSpec.isEmpty {
            _ = await updateItemsAsync(ids: [newId], spec: inheritSpec, successToast: nil)
        }

        if !srcId.isEmpty && libraryKind != .eagleLegacy {
            let jdir = journalDir
            let wq = writeQueue
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                wq.async {
                    _ = lib.runAction(
                        name: "asset.link",
                        params: [
                            "src_id": newId,
                            "dst_id": srcId,
                            "link_kind": "derived_from",
                        ],
                        dryRun: false,
                        journalDir: jdir
                    )
                    cont.resume()
                }
            }
        }

        if markOriginalReject && !srcId.isEmpty {
            extendedMeta.setTriage(.reject, for: [srcId])
        }

        runQueryAndLayout()
        loadPrimaryInspector()

        if markOriginalReject {
            showToast(TroveL10n.t("video.distill.success_reject", fallback: "已提纯高光片段入库并标原片为淘汰（原文件已保留）"))
        } else {
            showToast(TroveL10n.t("video.distill.success_keep", fallback: "已提纯高光片段入库并继承标签、评分与笔记"))
        }
        return true
    }
}
