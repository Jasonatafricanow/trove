import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

// MARK: - Native Floating Always-On-Top Reference Panel (PureRef-Lite Mode)

final class FloatingMoodboardPanel: NSPanel {
    var allowKeyFocus: Bool = true
    var allowOffscreenPlacement: Bool = false

    override var canBecomeKey: Bool { allowKeyFocus }
    override var canBecomeMain: Bool { false }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        allowOffscreenPlacement ? frameRect : super.constrainFrameRect(frameRect, to: screen)
    }
}

@MainActor
final class FloatingMoodboardController: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = FloatingMoodboardController()

    private static let opacityDefaultsKey = "trove.floatingMoodboard.opacity"

    @Published private(set) var isVisible: Bool = false
    @Published var opacity: Double {
        didSet {
            let clamped = min(1.0, max(0.30, opacity))
            if abs(clamped - opacity) > 0.0001 {
                opacity = clamped
                return
            }
            panel?.alphaValue = CGFloat(clamped)
            if boundAppState?.shouldPersistUserPreferences ?? true {
                UserDefaults.standard.set(clamped, forKey: Self.opacityDefaultsKey)
            }
        }
    }
    @Published var isAlwaysOnTop: Bool = true {
        didSet {
            applyPanelBehavior()
        }
    }
    @Published var isClickThroughLocked: Bool = false {
        didSet {
            applyPanelBehavior()
        }
    }
    @Published var selectedBoardId: String? = nil
    @Published var isDropTargeted: Bool = false

    private(set) weak var boundAppState: AppState?
    private(set) var panel: FloatingMoodboardPanel?
    var dropPointToCanvasLogical: ((CGPoint) -> CGPoint)?

    override init() {
        let saved = UserDefaults.standard.double(forKey: Self.opacityDefaultsKey)
        self.opacity = (saved >= 0.30 && saved <= 1.0) ? saved : 0.94
        super.init()
    }

    /// Creates or focuses the floating PureRef-lite moodboard `NSPanel`.
    /// Pass `offscreenForTest: true` in headless `.prohibited` verification probes to safely exercise
    /// full panel creation, level/behavior/opacity/click-through attributes, and teardown with zero screen flash.
    @discardableResult
    func show(
        appState: AppState,
        boardId: String? = nil,
        offscreenForTest: Bool = false
    ) -> FloatingMoodboardPanel? {
        if appState.extendedMeta.doc.moodboards.isEmpty && appState.isWritable {
            let def = appState.extendedMeta.ensureDefaultMoodboard()
            appState.activeMoodboardId = def.id
        }
        let targetBoardId = boardId
            ?? appState.activeMoodboardId
            ?? appState.extendedMeta.doc.moodboards.first?.id
        self.selectedBoardId = targetBoardId

        let needsRebuild = (panel == nil) || (boundAppState !== appState)
        self.boundAppState = appState

        if needsRebuild {
            teardownPanel()
            let initialRect: NSRect
            if offscreenForTest {
                initialRect = NSRect(x: -20000, y: -20000, width: 520, height: 380)
            } else if let screenFrame = NSScreen.main?.visibleFrame {
                let w: CGFloat = min(620, max(440, screenFrame.width * 0.36))
                let h: CGFloat = min(480, max(340, screenFrame.height * 0.44))
                initialRect = NSRect(
                    x: screenFrame.maxX - w - 36,
                    y: screenFrame.maxY - h - 56,
                    width: w,
                    height: h
                )
            } else {
                initialRect = NSRect(x: 180, y: 180, width: 560, height: 420)
            }

            let p = FloatingMoodboardPanel(
                contentRect: initialRect,
                styleMask: [.borderless, .resizable, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.allowOffscreenPlacement = offscreenForTest
            p.title = "Trove 悬浮参考板"
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.isReleasedWhenClosed = false
            p.hidesOnDeactivate = false
            p.minSize = NSSize(width: 300, height: 220)
            p.delegate = self

            let container = FloatingMoodboardDropContainerView(
                frame: NSRect(origin: .zero, size: initialRect.size),
                controller: self
            )
            container.autoresizingMask = [.width, .height]

            let hosting = NSHostingView(
                rootView: FloatingMoodboardContentView(appState: appState, controller: self)
            )
            hosting.frame = container.bounds
            hosting.autoresizingMask = [.width, .height]
            container.addSubview(hosting)

            p.contentView = container
            self.panel = p
            applyPanelBehavior()
            if offscreenForTest {
                p.setFrame(initialRect, display: false)
                container.layoutSubtreeIfNeeded()
                hosting.layoutSubtreeIfNeeded()
            }
        } else {
            applyPanelBehavior()
        }

        if let p = panel {
            if !offscreenForTest {
                p.orderFrontRegardless()
            }
            isVisible = true
        }
        return panel
    }

    func toggle(appState: AppState, boardId: String? = nil) {
        if isVisible {
            // Rescue path: if click-through is locked, first unlock so ⌥⌘P never traps the user.
            if isClickThroughLocked {
                isClickThroughLocked = false
                appState.showToast("已解除悬浮参考板锁定穿透")
                return
            }
            close()
        } else {
            _ = show(appState: appState, boardId: boardId)
        }
    }

    func setOpacity(_ value: Double) {
        opacity = min(1.0, max(0.30, value))
    }

    func setAlwaysOnTop(_ enabled: Bool) {
        isAlwaysOnTop = enabled
    }

    func setClickThroughLocked(_ locked: Bool) {
        isClickThroughLocked = locked
    }

    func close() {
        teardownPanel()
        isClickThroughLocked = false
        isDropTargeted = false
        isVisible = false
        dropPointToCanvasLogical = nil
        boundAppState = nil
    }

    func closeIfBound(to appState: AppState) {
        guard boundAppState === appState else { return }
        close()
    }

    func windowWillClose(_ notification: Notification) {
        isClickThroughLocked = false
        isDropTargeted = false
        isVisible = false
        dropPointToCanvasLogical = nil
        panel = nil
    }

    private func applyPanelBehavior() {
        guard let p = panel else { return }
        p.level = isAlwaysOnTop ? .floating : .normal
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        p.alphaValue = CGFloat(min(1.0, max(0.30, opacity)))
        p.ignoresMouseEvents = isClickThroughLocked
        p.allowKeyFocus = !isClickThroughLocked
    }

    private func teardownPanel() {
        if let existing = panel {
            existing.delegate = nil
            existing.orderOut(nil)
            existing.contentView = nil
            existing.close()
        }
        panel = nil
    }

    // MARK: - Native AppKit Drag-and-Drop Pipeline

    static let itemIdPasteboardType = NSPasteboard.PasteboardType("com.trove.item-id")

    private func resolveActiveBoard(in appState: AppState) -> MoodboardDoc {
        let boards = appState.extendedMeta.doc.moodboards
        if let bid = selectedBoardId,
           let hit = boards.first(where: { $0.id == bid }) {
            return hit
        }
        if let aid = appState.activeMoodboardId,
           let hit = boards.first(where: { $0.id == aid }) {
            return hit
        }
        if appState.isWritable {
            let def = appState.extendedMeta.ensureDefaultMoodboard()
            appState.activeMoodboardId = def.id
            selectedBoardId = def.id
            return def
        }
        return boards.first ?? MoodboardDoc(id: "default", name: "默认情绪板", items: [])
    }

    func canAcceptDrop(from pasteboard: NSPasteboard) -> Bool {
        guard !isClickThroughLocked, let appState = boundAppState, appState.libHandle != nil else {
            return false
        }
        guard let types = pasteboard.types else { return false }
        return types.contains(Self.itemIdPasteboardType) || types.contains(.fileURL)
    }

    @discardableResult
    func handlePasteboardDrop(pasteboard: NSPasteboard, viewportLocation: CGPoint) -> Bool {
        guard !isClickThroughLocked, let appState = boundAppState, let lib = appState.libHandle else {
            return false
        }

        let board = resolveActiveBoard(in: appState)
        let dropLogical = dropPointToCanvasLogical?(viewportLocation) ?? CGPoint(
            x: max(20.0, Double(viewportLocation.x) - 90.0),
            y: max(20.0, Double(viewportLocation.y) - 90.0)
        )

        var directItemIds: [String] = []
        var seenDirectIds = Set<String>()
        var fileURLs: [URL] = []

        if let pbItems = pasteboard.pasteboardItems {
            for pbItem in pbItems {
                var matchedItemId = false
                if let rawId = pbItem.string(forType: Self.itemIdPasteboardType)
                    ?? pbItem.data(forType: Self.itemIdPasteboardType).flatMap({ String(data: $0, encoding: .utf8) })
                {
                    let ids = rawId
                        .split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    for iid in ids where appState.itemIndex(forItemId: iid) != nil {
                        matchedItemId = true
                        if seenDirectIds.insert(iid).inserted {
                            directItemIds.append(iid)
                        }
                    }
                }
                if matchedItemId { continue }

                if let urlStr = pbItem.string(forType: .fileURL)
                    ?? pbItem.data(forType: .fileURL).flatMap({ String(data: $0, encoding: .utf8) }),
                   let url = URL(string: urlStr)
                {
                    if let apLocalId = ApplePhotosURI.localIdentifier(fromURL: url) {
                        let apId = ApplePhotosURI.deterministicAssetId(forLocalIdentifier: apLocalId)
                        if appState.itemIndex(forItemId: apId) != nil {
                            if seenDirectIds.insert(apId).inserted {
                                directItemIds.append(apId)
                            }
                            continue
                        }
                    }
                    if url.isFileURL {
                        fileURLs.append(url)
                    }
                }
            }
        }

        if directItemIds.isEmpty && fileURLs.isEmpty {
            if let urls = pasteboard.readObjects(
                forClasses: [NSURL.self],
                options: [.urlReadingFileURLsOnly: true]
            ) as? [URL] {
                for url in urls where url.isFileURL {
                    fileURLs.append(url)
                }
            }
        }

        guard !directItemIds.isEmpty || !fileURLs.isEmpty else {
            return false
        }

        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return false
        }

        var nextOffset = 0
        if !directItemIds.isEmpty {
            NotificationCenter.default.post(
                name: .troveMoodboardWillMutateFromFloating,
                object: nil,
                userInfo: ["label": TroveL10n.t("moodboard.undo.floating_drop", fallback: "悬浮板拖入素材")]
            )
            for iid in directItemIds {
                let pt = CGPoint(
                    x: dropLogical.x + CGFloat(nextOffset) * 24.0,
                    y: dropLogical.y + CGFloat(nextOffset) * 24.0
                )
                _ = appState.addMoodboardItem(iid, boardId: board.id, at: pt)
                nextOffset += 1
            }
        }

        guard !fileURLs.isEmpty else {
            return true
        }

        let targetBoardId = board.id
        let startOffset = nextOffset
        let libPath = appState.libraryPath
        let isApplePhotos = appState.isApplePhotosLibrary
        let isInPlace = appState.isInPlaceLibrary

        Task { @MainActor in
            guard appState.libHandle === lib else { return }

            let resolution = await Self.resolveExistingLibraryItemIds(
                for: fileURLs,
                libraryPath: libPath,
                lib: lib
            )

            var placedOffset = startOffset
            if !resolution.matchedIds.isEmpty {
                NotificationCenter.default.post(
                    name: .troveMoodboardWillMutateFromFloating,
                    object: nil,
                    userInfo: ["label": TroveL10n.t("moodboard.undo.floating_drop", fallback: "悬浮板拖入素材")]
                )
            }
            for iid in resolution.matchedIds where !seenDirectIds.contains(iid) {
                let pt = CGPoint(
                    x: dropLogical.x + CGFloat(placedOffset) * 24.0,
                    y: dropLogical.y + CGFloat(placedOffset) * 24.0
                )
                _ = appState.addMoodboardItem(iid, boardId: targetBoardId, at: pt)
                placedOffset += 1
            }

            let externalURLs = resolution.externalURLs
            guard !externalURLs.isEmpty else { return }

            if isApplePhotos {
                appState.showToast(TroveL10n.t("moodboard.apple_photos_no_external", fallback: "Apple 照片实时挂载库不支持导入外部磁盘文件，请直接拖入当前库内素材"), severity: .warning)
                return
            }

            let summary: ImportJobSummary
            if isInPlace {
                summary = await appState.importExternalURLsIntoInPlace(
                    externalURLs,
                    targetFolderId: nil,
                    preserveFolderStructure: false,
                    reason: TroveL10n.t("moodboard.floating.drop_reason", fallback: "拖入悬浮参考板"),
                    showToastOnComplete: false
                )
            } else {
                summary = await appState.importController.importURLs(
                    externalURLs,
                    appState: appState,
                    preserveFolderStructure: false,
                    skipDuplicates: true,
                    showToastOnComplete: false
                )
            }
            if !summary.importedIds.isEmpty {
                NotificationCenter.default.post(
                    name: .troveMoodboardWillMutateFromFloating,
                    object: nil,
                    userInfo: ["label": TroveL10n.t("moodboard.undo.floating_import", fallback: "悬浮板导入外部素材")]
                )
            }
            for iid in summary.importedIds {
                let pt = CGPoint(
                    x: dropLogical.x + CGFloat(placedOffset) * 24.0,
                    y: dropLogical.y + CGFloat(placedOffset) * 24.0
                )
                _ = appState.addMoodboardItem(iid, boardId: targetBoardId, at: pt)
                placedOffset += 1
            }
        }
        return true
    }

    nonisolated static func resolveExistingLibraryItemIds(
        for urls: [URL],
        libraryPath: String,
        lib: TroveLibraryHandle
    ) async -> (matchedIds: [String], externalURLs: [URL]) {
        await Task.detached(priority: .userInitiated) {
            var candidateInLib: [(url: URL, canon: String)] = []
            var externalURLs: [URL] = []

            for url in urls where url.isFileURL {
                let canon = ImportPipelineController.canonicalNormalizedPath(url)
                if !libraryPath.isEmpty && ImportPipelineController.isSameOrInsideLibrary(url, libraryPath: libraryPath) {
                    candidateInLib.append((url, canon))
                } else {
                    externalURLs.append(url)
                }
            }

            guard !candidateInLib.isEmpty else {
                return ([], externalURLs)
            }

            var remaining = Set(candidateInLib.map(\.canon))
            var matchedIds: [String] = []
            var seenIds = Set<String>()

            // Fast path: indexed stem query before any linear scan.
            for entry in candidateInLib where !remaining.isEmpty {
                let stem = entry.url.deletingPathExtension().lastPathComponent
                guard !stem.isEmpty, let qh = lib.runQueryV2(q: stem) else { continue }
                let cap = min(qh.total, 64)
                for pos in 0..<cap {
                    guard let idx = qh.itemIdx(at: pos) else { continue }
                    let origCanon = lib.originalPath(itemIdx: idx).map {
                        ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: $0))
                    }
                    let thumbCanon = lib.thumbPath(itemIdx: idx).map {
                        ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: $0))
                    }
                    let hit = origCanon.flatMap { remaining.contains($0) ? $0 : nil }
                        ?? thumbCanon.flatMap { remaining.contains($0) ? $0 : nil }
                    if let hit, let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                        remaining.remove(hit)
                        if seenIds.insert(iid).inserted {
                            matchedIds.append(iid)
                        }
                    }
                }
            }

            // Bounded fallback scan for items whose display name differs from filename stem.
            if !remaining.isEmpty {
                let count = min(lib.itemCount, 200_000)
                for i in stride(from: count - 1, through: 0, by: -1) {
                    if remaining.isEmpty { break }
                    let idx = UInt32(i)
                    let origCanon = lib.originalPath(itemIdx: idx).map {
                        ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: $0))
                    }
                    let thumbCanon = lib.thumbPath(itemIdx: idx).map {
                        ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: $0))
                    }
                    let hit = origCanon.flatMap { remaining.contains($0) ? $0 : nil }
                        ?? thumbCanon.flatMap { remaining.contains($0) ? $0 : nil }
                    if let hit, let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                        remaining.remove(hit)
                        if seenIds.insert(iid).inserted {
                            matchedIds.append(iid)
                        }
                    }
                }
            }

            // Any in-library file that still couldn't be matched (e.g. brand-new unindexed file in In-Place)
            // stays external only if it's genuinely outside a managed library bundle.
            if !remaining.isEmpty {
                for entry in candidateInLib where remaining.contains(entry.canon) {
                    externalURLs.append(entry.url)
                }
            }

            return (matchedIds, externalURLs)
        }.value
    }
}

// MARK: - AppKit Drop Container View (Direct NSPasteboard Support for Library & Finder Drags)

private final class FloatingMoodboardDropContainerView: NSView {
    private weak var controller: FloatingMoodboardController?

    init(frame frameRect: NSRect, controller: FloatingMoodboardController) {
        self.controller = controller
        super.init(frame: frameRect)
        registerForDraggedTypes([FloatingMoodboardController.itemIdPasteboardType, .fileURL])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func preferredOperation(for sender: NSDraggingInfo) -> NSDragOperation {
        let mask = sender.draggingSourceOperationMask
        if mask.contains(.copy) { return .copy }
        if mask.contains(.move) { return .move }
        return .generic
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let controller, controller.canAcceptDrop(from: sender.draggingPasteboard) else {
            return []
        }
        controller.isDropTargeted = true
        return preferredOperation(for: sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard let controller, controller.canAcceptDrop(from: sender.draggingPasteboard) else {
            return []
        }
        controller.isDropTargeted = true
        return preferredOperation(for: sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        controller?.isDropTargeted = false
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        controller?.isDropTargeted = false
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        controller?.canAcceptDrop(from: sender.draggingPasteboard) ?? false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        guard let controller else { return false }
        controller.isDropTargeted = false
        let local = convert(sender.draggingLocation, from: nil)
        let topLeftPoint = CGPoint(x: local.x, y: bounds.height - local.y)
        return controller.handlePasteboardDrop(
            pasteboard: sender.draggingPasteboard,
            viewportLocation: topLeftPoint
        )
    }
}

// MARK: - Window Drag Handle (Allows Moving Borderless Panel Immediately Without Fighting Canvas Pan)

private struct FloatingPanelDragHandle: NSViewRepresentable {
    private final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
            true
        }

        override func resetCursorRects() {
            addCursorRect(bounds, cursor: .openHand)
        }

        override func mouseDown(with event: NSEvent) {
            NSCursor.closedHand.push()
            defer { NSCursor.pop() }
            window?.performDrag(with: event)
        }
    }

    func makeNSView(context: Context) -> NSView {
        DragView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

// MARK: - Floating PureRef-Lite Moodboard View

private struct FloatingMoodboardContentView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var controller: FloatingMoodboardController
    @ObservedObject private var privacyVault = PrivacyVaultController.shared

    @ViewState private var canvasOffset: CGSize = .zero
    @ViewState private var dragStartOffset: CGSize = .zero
    @ViewState private var canvasScale: CGFloat = 0.85
    @ViewState private var settledCanvasScale: CGFloat = 0.85
    @ViewState private var scaleBase: CGFloat = 0.85
    @ViewState private var isHoveringPanel: Bool = false

    private static let headerBarHeight: CGFloat = 36

    private struct BoardCacheKey: Equatable {
        let boardId: String
        let itemCount: Int
        let metaRevision: UInt64
        let libraryPath: String?
        let layoutRevision: UInt64
        let libRev: UInt64
        let vaultStateRevision: UInt64
    }
    @ViewState private var cachedSortedNodes: [MoodboardNode] = []
    @ViewState private var cachedImagePaths: [String: MoodboardResolvedImagePaths] = [:]
    @ViewState private var cachedPathsLibKey: String = ""
    @ViewState private var cachedBoardKey: BoardCacheKey? = nil

    private var activeBoard: MoodboardDoc {
        let boards = appState.extendedMeta.doc.moodboards
        if let bid = controller.selectedBoardId,
           let hit = boards.first(where: { $0.id == bid }) {
            return hit
        }
        if let aid = appState.activeMoodboardId,
           let hit = boards.first(where: { $0.id == aid }) {
            return hit
        }
        return boards.first ?? MoodboardDoc(id: "default", name: "默认情绪板", items: [])
    }

    var body: some View {
        let board = activeBoard
        let boardCacheKey = BoardCacheKey(
            boardId: board.id,
            itemCount: board.items.count,
            metaRevision: appState.extendedMeta.revision,
            libraryPath: appState.libraryPath,
            layoutRevision: appState.layoutRevision,
            libRev: appState.libHandle?.rev ?? 0,
            vaultStateRevision: privacyVault.stateRevision
        )
        let allSortedNodes = (cachedBoardKey == boardCacheKey)
            ? cachedSortedNodes
            : MoodboardNodeCacheBuilder.sortedNodes(for: board)
        let hasLockedVault = !privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        ).isEmpty
        let sortedNodes: [MoodboardNode] = hasLockedVault
            ? allSortedNodes.filter { !appState.isItemHiddenInLockedVault(itemId: $0.itemId) }
            : allSortedNodes
        let hiddenVaultNodeCount = allSortedNodes.count - sortedNodes.count
        let isWritable = appState.isWritable
        let readOnlyReason = appState.readOnlyReasonMessage

        ZStack(alignment: .top) {
            VStack(spacing: 0) {
                // Dedicated full-width draggable header bar with explicit grip handle
                if !controller.isClickThroughLocked {
                    floatingToolbar(board: board)
                        .frame(height: Self.headerBarHeight)
                        .opacity(isHoveringPanel || board.items.isEmpty ? 1.0 : 0.88)
                        .animation(.easeOut(duration: 0.16), value: isHoveringPanel)
                }

                // Canvas backdrop + pan/zoom surface
                GeometryReader { geo in
                    ZStack(alignment: .topLeading) {
                        Rectangle()
                            .fill(Color.clear)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 2, coordinateSpace: .named(MoodboardCoordinateSpace.floatingViewport))
                                    .onChanged { val in
                                        canvasOffset = CGSize(
                                            width: dragStartOffset.width + val.translation.width,
                                            height: dragStartOffset.height + val.translation.height
                                        )
                                    }
                                    .onEnded { val in
                                        let finalOffset = CGSize(
                                            width: dragStartOffset.width + val.translation.width,
                                            height: dragStartOffset.height + val.translation.height
                                        )
                                        canvasOffset = finalOffset
                                        dragStartOffset = finalOffset
                                    }
                            )

                        if sortedNodes.isEmpty {
                            VStack(spacing: 8) {
                                Image(systemName: hiddenVaultNodeCount > 0 ? "lock.shield" : "pin.circle")
                                    .font(.system(size: 28))
                                    .foregroundStyle(.white.opacity(0.45))
                                Text(
                                    hiddenVaultNodeCount > 0
                                        ? "已隐藏 \(hiddenVaultNodeCount) 项私密空间素材"
                                        : "拖入素材或点按主界面「加入情绪板」"
                                )
                                    .font(.callout.weight(.medium))
                                    .foregroundStyle(.white.opacity(0.75))
                                Text(
                                    hiddenVaultNodeCount > 0
                                        ? "解锁私密空间后自动恢复显示"
                                        : "拖拽顶栏移动窗口 · 画布自由平移缩放 · 与主画板实时同步"
                                )
                                    .font(.caption)
                                    .foregroundStyle(.white.opacity(0.45))
                            }
                            .frame(width: geo.size.width, height: geo.size.height)
                            .allowsHitTesting(false)
                        } else {
                            ZStack(alignment: .topLeading) {
                                ForEach(sortedNodes) { node in
                                    MoodboardNodeCardView(
                                        boardId: board.id,
                                        node: node,
                                        resolutionScale: settledCanvasScale,
                                        resolvedPaths: cachedImagePaths[node.itemId],
                                        isWritable: isWritable,
                                        readOnlyReason: readOnlyReason,
                                        allowLightboxButton: false,
                                        dragCoordinateSpaceName: MoodboardCoordinateSpace.floatingViewport,
                                        liveScaleProvider: { canvasScale },
                                        onBringToFront: {
                                            NotificationCenter.default.post(
                                                name: .troveMoodboardWillMutateFromFloating,
                                                object: nil,
                                                userInfo: ["label": TroveL10n.t("moodboard.undo.bring_front", fallback: "置于顶层")]
                                            )
                                            _ = appState.bringMoodboardNodeToFront(boardId: board.id, nodeId: node.id)
                                        },
                                        onCommitPosition: { newX, newY in
                                            commitNodePosition(boardId: board.id, nodeId: node.id, x: newX, y: newY)
                                        },
                                        onResizeCommit: { newW, newH in
                                            NotificationCenter.default.post(
                                                name: .troveMoodboardWillMutateFromFloating,
                                                object: nil,
                                                userInfo: ["label": TroveL10n.t("moodboard.undo.resize", fallback: "调整大小")]
                                            )
                                            _ = appState.resizeMoodboardNode(
                                                boardId: board.id,
                                                nodeId: node.id,
                                                width: newW,
                                                height: newH
                                            )
                                        },
                                        onSaveNote: { note in
                                            NotificationCenter.default.post(
                                                name: .troveMoodboardWillMutateFromFloating,
                                                object: nil,
                                                userInfo: ["label": TroveL10n.t("moodboard.undo.edit_note", fallback: "编辑节点备注")]
                                            )
                                            _ = appState.setMoodboardNodeNote(boardId: board.id, nodeId: node.id, note: note)
                                        },
                                        onRemove: {
                                            removeNode(boardId: board.id, nodeId: node.id)
                                        },
                                        onOpenLightbox: {
                                            if let idx = appState.itemIndex(forItemId: node.itemId) {
                                                appState.openLightbox(itemIdx: idx)
                                            }
                                        },
                                        onJumpBackToBook: {
                                            MoodboardPageExcerptService.jumpBackToBook(node: node, appState: appState)
                                        },
                                        onShowReadOnlyToast: {
                                            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                                        }
                                    )
                                    .equatable()
                                }
                            }
                            .scaleEffect(canvasScale, anchor: .topLeading)
                            .offset(canvasOffset)
                        }
                    }
                    .coordinateSpace(name: MoodboardCoordinateSpace.floatingViewport)
                    .simultaneousGesture(
                        MagnifyGesture()
                            .onChanged { val in
                                canvasScale = min(2.8, max(0.25, scaleBase * val.magnification))
                            }
                            .onEnded { _ in
                                scaleBase = canvasScale
                                settledCanvasScale = canvasScale
                            }
                    )
                    .clipped()
                }
            }
            .background(Color(nsColor: NSColor(srgbRed: 0.08, green: 0.085, blue: 0.095, alpha: 0.92)))

            if controller.isClickThroughLocked {
                HStack(spacing: 6) {
                    Image(systemName: "hand.raised.slash.fill")
                        .font(.caption2)
                        .foregroundStyle(.orange)
                    Text("已锁定穿透 · 按 ⌥⌘P 解锁")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white.opacity(0.92))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(.black.opacity(0.72), in: Capsule())
                .padding(.top, 8)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    controller.isDropTargeted
                        ? Color.accentColor
                        : (controller.isClickThroughLocked ? Color.orange.opacity(0.55) : Color.white.opacity(0.18)),
                    lineWidth: controller.isDropTargeted ? 2 : 1
                )
                .allowsHitTesting(false)
        )
        .overlay {
            if privacyVault.isPrivacyShieldActive {
                PrivacyShieldOverlayView {
                    privacyVault.deactivatePrivacyShield()
                }
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            }
        }
        .onAppear {
            refreshBoardCache(for: boardCacheKey, board: board)
            syncDropTransform()
        }
        .onChange(of: boardCacheKey) { _, nextKey in
            refreshBoardCache(for: nextKey, board: activeBoard)
        }
        .onChange(of: canvasOffset) { _, _ in
            syncDropTransform()
        }
        .onChange(of: canvasScale) { _, _ in
            syncDropTransform()
        }
        .onChange(of: controller.isClickThroughLocked) { _, _ in
            syncDropTransform()
        }
        .onChange(of: appState.libraryPath) { _, _ in
            cachedImagePaths.removeAll()
            cachedPathsLibKey = ""
            cachedBoardKey = nil
        }
        .onHover { isHoveringPanel = $0 }
        .onChange(of: appState.extendedMeta.doc.moodboards.map(\.id)) { _, ids in
            if let bid = controller.selectedBoardId, !ids.contains(bid) {
                controller.selectedBoardId = appState.activeMoodboardId ?? ids.first
            }
        }
    }

    private func syncDropTransform() {
        let offset = canvasOffset
        let scale = max(0.25, Double(canvasScale))
        let headerOffset = controller.isClickThroughLocked ? 0.0 : Double(Self.headerBarHeight)
        controller.dropPointToCanvasLogical = { viewportPt in
            let canvasY = max(0.0, Double(viewportPt.y) - headerOffset)
            return CGPoint(
                x: (Double(viewportPt.x) - Double(offset.width)) / scale - 90.0,
                y: (canvasY - Double(offset.height)) / scale - 90.0
            )
        }
    }

    private func floatingToolbar(board: MoodboardDoc) -> some View {
        ZStack {
            // Full-bar native drag background so grabbing the grip OR any empty top-bar area moves the window immediately.
            FloatingPanelDragHandle()

            HStack(spacing: 8) {
                // Explicit tactile drag grip visual (non-hit-testing so the underlying DragView receives first-mouse immediately)
                HStack(spacing: 3) {
                    Image(systemName: "circle.grid.2x3.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.78))
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.10), in: Capsule())
                .allowsHitTesting(false)
                .accessibilityHidden(true)

                // Compact board switcher
                Menu {
                    ForEach(appState.extendedMeta.doc.moodboards) { b in
                        Button {
                            controller.selectedBoardId = b.id
                            appState.activeMoodboardId = b.id
                        } label: {
                            HStack {
                                Text("\(b.name) (\(b.items.count))")
                                if b.id == board.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(board.name)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.65))
                    }
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()

                Spacer(minLength: 8)

                // Opacity slider 30%–100%
                HStack(spacing: 4) {
                    Image(systemName: "circle.lefthalf.filled")
                        .font(.system(size: 10))
                        .foregroundStyle(.white.opacity(0.75))
                    Slider(value: $controller.opacity, in: 0.30...1.0)
                        .controlSize(.mini)
                        .frame(width: 68)
                    Text("\(Int((controller.opacity * 100).rounded()))%")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: 30, alignment: .trailing)
                }
                .help("调整悬浮板透明度 (30%–100%)")

                Divider()
                    .frame(height: 12)
                    .overlay(Color.white.opacity(0.22))

                // Zoom reset
                Button {
                    withAnimation(.easeOut(duration: 0.16)) {
                        canvasScale = 0.85
                        scaleBase = 0.85
                        settledCanvasScale = 0.85
                        canvasOffset = .zero
                        dragStartOffset = .zero
                    }
                } label: {
                    Text("\(Int((canvasScale * 100).rounded()))%")
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.82))
                }
                .buttonStyle(.plain)
                .help("重置画布缩放与居中")

                // Always-on-top toggle
                Button {
                    controller.isAlwaysOnTop.toggle()
                } label: {
                    Image(systemName: controller.isAlwaysOnTop ? "pin.fill" : "pin.slash")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(controller.isAlwaysOnTop ? Color.accentColor : Color.white.opacity(0.7))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help(controller.isAlwaysOnTop ? "已置顶（点按取消置顶）" : "未置顶（点按置顶于所有窗口上方）")
                .accessibilityLabel(controller.isAlwaysOnTop ? "取消置顶悬浮参考板" : "置顶悬浮参考板")

                // Click-through lock toggle
                Button {
                    controller.isClickThroughLocked = true
                    appState.showToast("参考板已锁定鼠标穿透，按 ⌥⌘P 或从视图菜单解锁")
                } label: {
                    Image(systemName: "hand.raised.slash")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.82))
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.plain)
                .help("锁定鼠标穿透（可直接在下方绘图软件操作，按 ⌥⌘P 解锁）")
                .accessibilityLabel("锁定鼠标穿透")

                // Close button
                Button {
                    controller.close()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white.opacity(0.82))
                        .frame(width: 20, height: 20)
                        .background(Color.white.opacity(0.10), in: Circle())
                }
                .buttonStyle(.plain)
                .help("关闭悬浮参考板 (⌥⌘P)")
                .accessibilityLabel("关闭悬浮参考板")
            }
            .padding(.horizontal, 10)
        }
        .background(Color.black.opacity(0.55))
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(height: 0.5)
                .allowsHitTesting(false)
        }
        .help("按住抓手或顶栏空白处拖拽移动悬浮参考板")
    }

    private func refreshBoardCache(for key: BoardCacheKey, board: MoodboardDoc) {
        let sorted = MoodboardNodeCacheBuilder.sortedNodes(for: board)
        let hasLockedVault = !privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        ).isEmpty
        let visibleNodes = hasLockedVault
            ? sorted.filter { !appState.isItemHiddenInLockedVault(itemId: $0.itemId) }
            : sorted
        let libKey = "\(key.libraryPath ?? "")|\(key.layoutRevision)|\(key.libRev)|\(key.vaultStateRevision)"
        let existing = (libKey == cachedPathsLibKey) ? cachedImagePaths : [:]
        cachedSortedNodes = sorted
        cachedImagePaths = MoodboardNodeCacheBuilder.resolveImagePaths(
            for: visibleNodes,
            appState: appState,
            reusing: existing
        )
        cachedPathsLibKey = libKey
        cachedBoardKey = key
    }

    private func commitNodePosition(boardId: String, nodeId: String, x: Double, y: Double) {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard var board = appState.extendedMeta.doc.moodboards.first(where: { $0.id == boardId }),
              let idx = board.items.firstIndex(where: { $0.id == nodeId })
        else { return }
        NotificationCenter.default.post(
            name: .troveMoodboardWillMutateFromFloating,
            object: nil,
            userInfo: ["label": TroveL10n.t("moodboard.undo.move", fallback: "移动节点")]
        )
        let maxZ = (board.items.map(\.zIndex).max() ?? 0) + 1
        board.items[idx].x = x
        board.items[idx].y = y
        board.items[idx].zIndex = maxZ
        _ = appState.extendedMeta.upsertMoodboard(board)
    }

    private func removeNode(boardId: String, nodeId: String) {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard var board = appState.extendedMeta.doc.moodboards.first(where: { $0.id == boardId }) else { return }
        NotificationCenter.default.post(
            name: .troveMoodboardWillMutateFromFloating,
            object: nil,
            userInfo: ["label": TroveL10n.t("moodboard.undo.remove", fallback: "移除节点")]
        )
        board.items.removeAll { $0.id == nodeId }
        _ = appState.extendedMeta.upsertMoodboard(board)
    }
}
