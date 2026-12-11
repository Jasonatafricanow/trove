import AppKit
import SwiftUI

final class LightboxPreloadCache: @unchecked Sendable {
    static let shared = LightboxPreloadCache()
    private let lock = NSLock()
    private var entries: [String: NSImage] = [:]
    private var order: [String] = []
    private let maxEntries = 6

    func image(forKey key: String) -> NSImage? {
        lock.lock()
        defer { lock.unlock() }
        return entries[key]
    }

    func store(_ img: NSImage, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if entries[key] != nil { return }
        entries[key] = img
        order.append(key)
        while order.count > maxEntries {
            let victim = order.removeFirst()
            entries.removeValue(forKey: victim)
        }
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        order.removeAll()
        lock.unlock()
        MetalStageTextureCache.shared.clear()
    }
}

/// Bounded full-resolution cache for 1:1 original-pixel inspection (max 2 items to bound RAM on 45MP+ assets).
final class LightboxFullResCache: @unchecked Sendable {
    static let shared = LightboxFullResCache()
    private let lock = NSLock()
    private var entries: [String: NSImage] = [:]
    private var order: [String] = []
    private let maxEntries = 2

    func image(forKey key: String) -> NSImage? {
        lock.lock()
        defer { lock.unlock() }
        return entries[key]
    }

    func store(_ img: NSImage, forKey key: String) {
        lock.lock()
        defer { lock.unlock() }
        if entries[key] != nil {
            entries[key] = img
            return
        }
        entries[key] = img
        order.append(key)
        while order.count > maxEntries {
            let victim = order.removeFirst()
            entries.removeValue(forKey: victim)
        }
    }

    func clear() {
        lock.lock()
        entries.removeAll()
        order.removeAll()
        lock.unlock()
        MetalStageTextureCache.shared.clear()
    }
}

private struct LightboxFilmstripEntry: Identifiable, Equatable {
    let idx: UInt32
    let itemId: String
    let path: String?

    var id: UInt32 { idx }
}

struct LightboxOverlayView: View {
    @ObservedObject var appState: AppState
    let itemIdx: UInt32
    var presentationMode: StagePresentationMode = .inline

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.openWindow) private var openWindow

    @ViewState private var mediaKind: LightboxMediaKind = .staticImage
    @ViewState private var stageKind: InspectionStageKind = .metal2DCanvas
    @ViewState private var stageContext: AssetStageContext? = nil
    @ViewState private var originalPath: String? = nil
    @ViewState private var cachedThumbPath: String? = nil
    @ViewState private var cachedIsOriginalDataless: Bool = false
    @ViewState private var cachedPositionText: String = ""
    @ViewState private var cachedAssetLinks: [AssetLinkRecord] = []
    @ViewState private var cachedItemAIPrivacy: Int = 0
    @ViewState private var cachedFolderAIAllowed: Bool = true
    @ViewState private var filmstripEntries: [LightboxFilmstripEntry] = []
    @ViewState private var hasLoadedCurrentItem: Bool = false
    @ViewState private var isPrimaryPresented: Bool = false
    @ViewState private var imagePixelSize: CGSize? = nil
    @ViewState private var viewportSize: CGSize = .zero
    @ViewState private var isOneToOneMode = false
    @ViewState private var zoomScale: CGFloat = 1.0
    @ViewState private var baseZoomScale: CGFloat = 1.0
    @ViewState private var panOffset: CGSize = .zero
    @ViewState private var dragStartOffset: CGSize = .zero
    @ViewState private var rotationDegrees: Double = 0.0
    @ViewState private var showCheckerboard = false
    @ViewState private var isCleanMode = false
    @AppStorage("trove.v08.lightboxShowFilmstrip") private var showFilmstrip = true
    @ViewState private var brief: ItemBrief? = nil
    @ViewState private var loadTask: Task<Void, Never>? = nil
    @ViewState private var preloadTask: Task<Void, Never>? = nil
    @ViewState private var knnTask: Task<Void, Never>? = nil
    @ViewState private var autoAdvance: Bool = UserDefaults.standard.bool(forKey: "trove.v07.lightboxAutoAdvance")
    @ViewState private var knnRecs: [KNNRecommendation] = []
    @ViewState private var showKnnRecsPopover: Bool = false
    @ViewState private var showQuickTagPopover: Bool = false
    @ViewState private var quickTagDraft: String = ""
    @ViewState private var show2DInspectStrip: Bool = false
    @ViewState private var userDismissedAuto2DInspect: Bool = false
    @ViewState private var isCompactHUD: Bool = false
    @ViewState private var showFaceOverlays: Bool = false
    @ViewState private var editingFaceOverlay: FaceOverlayInfo? = nil
    @ViewState private var faceNameDraft: String = ""
    @StateObject private var videoController = LightboxVideoController()
    @StateObject private var animatedController = LightboxAnimatedController()
    @StateObject private var metalStageController = MetalMediaStageController()
    @ViewState private var applePhotosMeta: ApplePhotosItemMeta? = nil
    @ViewState private var applePhotosVersion: ApplePhotosVersionMode = .edited
    @ViewState private var selectedArtboardPath: String? = nil
    @ViewState private var pdfUseBookSpread: Bool = false
    @ViewState private var pendingJumpBookPage: Int? = nil
    @ViewState private var svgRecolorMode: SVGRecolorMode = .original
    @ViewState private var svgCustomHex: String = "#0A84FF"
    @ViewState private var isRoISelectionMode: Bool = false
    @ViewState private var roiDragStart: CGPoint? = nil
    @ViewState private var roiDragCurrent: CGPoint? = nil
    @StateObject private var cmdKeyMonitor = TroveLocalKeyMonitor()
    @StateObject private var hostWindowRef = StageHostWindowRef()
    @FocusState private var isFocused: Bool

    @MainActor
    private var stagePresentation: StagePresentationContext {
        StagePresentationContext(
            mode: presentationMode,
            appState: appState,
            windowManager: .shared,
            hostWindow: hostWindowRef.window,
            openDetachedStage: { req in
                openWindow(id: "detached-stage", value: req)
            }
        )
    }

    private var effectiveStageColorScheme: ColorScheme {
        appState.lightboxStageBackground.resolvedColorScheme(for: systemColorScheme)
    }

    private var stageBackdropStyle: StageBackdropStyle {
        appState.lightboxStageBackground.resolvedMetalBackdropStyle(
            for: systemColorScheme,
            checkerboard: showCheckerboard
        )
    }

    private func syncMetalStagePreferences() {
        let nextBackdrop = stageBackdropStyle
        if metalStageController.backdropStyle != nextBackdrop {
            metalStageController.backdropStyle = nextBackdrop
        }
        let nextHDR = appState.displayOptions.hdrDisplayMode
        if metalStageController.hdrDisplayMode != nextHDR {
            metalStageController.hdrDisplayMode = nextHDR
        }
        let nextLoupe = !isCleanMode
        if metalStageController.showLoupe != nextLoupe {
            metalStageController.showLoupe = nextLoupe
        }
        if metalStageController.rotationDegrees != rotationDegrees {
            metalStageController.rotationDegrees = rotationDegrees
        }
    }

    private var stageBackgroundColor: Color {
        appState.lightboxStageBackground.resolvedBackdropColor(for: systemColorScheme)
    }

    @MainActor
    private var effectiveBackingScale: CGFloat {
        let winScale = hostWindowRef.window?.backingScaleFactor
            ?? NSApp?.keyWindow?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? displayScale
        return max(1.0, winScale > 0 ? winScale : max(1.0, displayScale))
    }

    private var resolvedPixelSize: CGSize {
        if let px = imagePixelSize, px.width > 0, px.height > 0 {
            return px
        }
        if let w = brief?.width, let h = brief?.height, w > 0, h > 0 {
            return CGSize(width: CGFloat(w), height: CGFloat(h))
        }
        return CGSize(width: 1, height: 1)
    }

    @MainActor
    private var currentScaleMetrics: LightboxScaleMetrics {
        MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: resolvedPixelSize,
            viewportSize: viewportSize,
            backingScaleFactor: effectiveBackingScale,
            rotationDegrees: rotationDegrees
        )
    }

    private var supportsZoomAndRotate: Bool {
        stageKind.supportsZoomAndRotate && (mediaKind == .staticImage || mediaKind == .animatedImage)
    }

    private var is2DStaticStage: Bool {
        stageKind == .metal2DCanvas && mediaKind == .staticImage
    }

    private var hasAuto2DInspectContext: Bool {
        guard let ctx = stageContext else { return false }
        return ctx.traits.contains(.pixelArt) || ctx.traits.contains(.tileable)
    }

    private var isPDFStage: Bool {
        guard stageKind == .pdfBookStage, let ctx = stageContext else { return false }
        return AssetTaxonomy.normalizeExt(ctx.ext) == "pdf"
    }

    private var isOriginalDataless: Bool {
        cachedIsOriginalDataless
    }

    private var safeOriginalPath: String? {
        guard let op = originalPath, !op.isEmpty, !cachedIsOriginalDataless else {
            return nil
        }
        return op
    }

    private var inspectorLoupeThumbnail: NSImage? {
        guard appState.primarySelectedIndex == itemIdx,
              let expectedId = brief?.id, !expectedId.isEmpty,
              (appState.inspector.selectedDetail?["id"] as? String) == expectedId
        else { return nil }
        return appState.inspector.selectedImage
    }

    /// Guarded Frame-0 check to avoid briefly mounting MetalMediaStageView when Inspector already
    /// cached metadata for this exact item ID proving the asset is non-static (video/PDF/3D/animated).
    private var shouldPreMountMetalStageOnFrameZero: Bool {
        if appState.primarySelectedIndex == itemIdx,
           let detail = appState.inspector.selectedDetail,
           let cachedId = detail["id"] as? String, !cachedId.isEmpty,
           let expectedId = brief?.id ?? appState.libHandle?.itemId(itemIdx: itemIdx),
           cachedId == expectedId,
           let ext = detail["ext"] as? String,
           !ext.isEmpty
        {
            if LightboxMediaKind.fastClassify(ext: ext) != .staticImage {
                return false
            }
            let normExt = AssetTaxonomy.normalizeExt(ext)
            if normExt == "gif" || normExt == "apng" {
                return false
            }
            let traits = TroveLibraryHandle.parseTraits(from: detail)
            if traits.contains(.animated) {
                return false
            }
            if LightboxMediaKind.isDisguisedAnimatedCandidateExt(normExt),
               let op = appState.libHandle?.originalPath(itemIdx: itemIdx),
               MediaImageDecoder.sniffAnimatedContainerUTI(atPath: op) != nil
            {
                return false
            }
            let domain = TroveLibraryHandle.parseDomain(from: detail, fallbackExt: ext)
            if domain != .visual2d && domain != .unknown {
                return false
            }
            let rep = TroveLibraryHandle.parseRepresentation(from: detail)
            if rep == .virtual {
                return false
            }
            return true
        }
        return true
    }

    @MainActor
    private func currentStageCursorLocation() -> CGPoint? {
        if mediaKind == .staticImage,
           let stageView = metalStageController.stageView,
           let win = stageView.window
        {
            let pt = stageView.convert(win.mouseLocationOutsideOfEventStream, from: nil)
            if stageView.bounds.contains(pt) {
                return pt
            }
        }
        return nil
    }

    var body: some View {
        ZStack {
            Rectangle()
                .fill(stageBackgroundColor)
                .ignoresSafeArea()

            // Structural 3-Zone Lightbox Layout (Top HUD | Pure Media Stage | Unified Bottom Dock).
            VStack(spacing: 0) {
                if !isCleanMode {
                    topHUD
                        .padding(.horizontal, 16)
                        .padding(.top, 12)
                        .padding(.bottom, 8)
                }

                ZStack {
                    Button {
                        let isZoomed: Bool = (mediaKind == .staticImage)
                            ? (metalStageController.isOneToOneMode || metalStageController.zoomScale > 1.01)
                            : (isOneToOneMode || zoomScale > 1.01)
                        if !isZoomed {
                            closeLightboxAndStopReel()
                        }
                    } label: {
                        Color.clear.contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .focusable(false)
                    .accessibilityHidden(true)

                    mediaStage
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(.horizontal, isCleanMode ? 8 : 64)
                        .padding(.vertical, isCleanMode ? 8 : 4)

                    if !isCleanMode {
                        navArrowsOverlay
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if !isCleanMode {
                    bottomDock
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 12)
                }
            }

            if isCleanMode {
                cleanModeRestoreButton
            }
        }
        .background(
            ZStack {
                StageHostWindowAccessor(ref: hostWindowRef) { win in
                    if case .detached(let windowId) = presentationMode {
                        WorkspaceWindowManager.shared.attachDetachedStageWindow(win, id: windowId)
                    }
                }
                GeometryReader { geo in
                    Color.clear
                        .onAppear {
                            let compact = geo.size.width < 840
                            if isCompactHUD != compact { isCompactHUD = compact }
                        }
                        .troveOnChange(of: geo.size.width) { _, nextW in
                            let compact = nextW < 840
                            if isCompactHUD != compact { isCompactHUD = compact }
                        }
                }
            }
            .allowsHitTesting(false)
        )
        .environment(\.colorScheme, effectiveStageColorScheme)
        .focusable()
        .focused($isFocused)
        .troveFocusEffectDisabled()
        .onAppear(perform: handleLightboxAppear)
        .troveOnChange(of: itemIdx) { _, _ in handleLightboxItemChanged() }
        .troveOnChange(of: showCheckerboard) { _, _ in syncMetalStagePreferences() }
        .troveOnChange(of: appState.lightboxStageBackground) { _, _ in syncMetalStagePreferences() }
        .troveOnChange(of: systemColorScheme) { _, _ in syncMetalStagePreferences() }
        .troveOnChange(of: appState.displayOptions.hdrDisplayMode) { _, _ in syncMetalStagePreferences() }
        .troveOnChange(of: isCleanMode) { _, _ in syncMetalStagePreferences() }
        .troveOnChange(of: showFilmstrip) { _, visible in
            if visible && filmstripEntries.isEmpty {
                rebuildFilmstripWindow()
            }
        }
        .troveOnChange(of: mediaKind) { _, _ in updateCommandZoomMonitorHandler() }
        .troveOnChange(of: stageKind) { _, _ in updateCommandZoomMonitorHandler() }
        .troveOnChange(of: appState.layoutRevision) { _, _ in refreshStageContextFromLibrary() }
        .troveOnChange(of: appState.activeReadOnlyReason) { _, _ in syncVideoWatchTrackingContext() }
        .onDisappear(perform: handleLightboxDisappear)
        .troveOnKeyPress(.tab) { handleTabKeyPress() }
        .troveOnKeyPress(.escape) { handleEscapeKeyPress() }
        .troveOnKeyPress(.space) { handleLightboxSpaceKey() ? .handled : .ignored }
        .troveOnKeyPress(.leftArrow) { handleArrowKeyPress(delta: -1) }
        .troveOnKeyPress(.rightArrow) { handleArrowKeyPress(delta: 1) }
        .troveOnKeyPress(.delete) { handleDeleteKeyPress() }
        .troveOnKeyPress(characters: Self.lightboxShortcutChars) { handleCharacterKeyPress($0) }
    }

    private static let lightboxShortcutChars = CharacterSet(
        charactersIn: "012345rRgGbBaAiIpPxXuUcCnNtTfFzZhHjJkKlLoOmM,.<>[]\\"
    )

    private var navArrowsOverlay: some View {
        HStack {
            navArrowButton(
                systemImage: "chevron.left",
                disabled: !stagePresentation.canStepLightbox(-1, from: itemIdx),
                label: TroveL10n.t("lightbox.nav.prev", fallback: "上一张素材"),
                helpText: TroveL10n.t("lightbox.nav.prev_help", fallback: "上一张素材 (←)")
            ) {
                stopHighlightReelIfActive()
                stagePresentation.stepLightbox(-1, from: itemIdx)
            }
            Spacer()
            navArrowButton(
                systemImage: "chevron.right",
                disabled: !stagePresentation.canStepLightbox(1, from: itemIdx),
                label: TroveL10n.t("lightbox.nav.next", fallback: "下一张素材"),
                helpText: TroveL10n.t("lightbox.nav.next_help", fallback: "下一张素材 (→)")
            ) {
                stopHighlightReelIfActive()
                stagePresentation.stepLightbox(1, from: itemIdx)
            }
        }
        .padding(.horizontal, 16)
    }

    private var cleanModeRestoreButton: some View {
        VStack {
            HStack {
                Spacer()
                Button {
                    troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                        isCleanMode = false
                    }
                } label: {
                    Label(TroveL10n.t("lightbox.clean.restore", fallback: "显示控制栏 (Tab)"), systemImage: "eye")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .troveDarkStageGlassPill(interactive: true)
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .troveNoFocusRing()
                .accessibilityLabel(TroveL10n.t("lightbox.clean.restore_a11y", fallback: "退出纯净全屏并显示控制栏"))
                .help(TroveL10n.t("lightbox.clean.restore", fallback: "显示控制栏 (Tab)"))
            }
            Spacer()
        }
        .padding(16)
    }

    @MainActor
    private func syncMetalStageCallbacks() {
        let stage = metalStageController
        let expectedIdx = itemIdx
        stage.onDatalessAssetEncountered = { [weak stage] _, itemId in
            guard let iid = itemId, !iid.isEmpty, appState.cloudSyncPolicy.autoHydrateOnLightbox else { return }
            Task { @MainActor in
                let ok = await appState.hydrateItem(id: iid)
                if ok && stagePresentation.isCurrentLightboxItem(expectedIdx) {
                    stage?.reloadPrimaryAfterHydration()
                    loadItem()
                }
            }
        }
        stage.onPrimaryPresented = { _ in
            guard stagePresentation.isCurrentLightboxItem(expectedIdx) else { return }
            if !isPrimaryPresented {
                isPrimaryPresented = true
            }
            if let lib = appState.libHandle {
                preloadStaticNeighbors(lib: lib)
            }
        }
    }

    private func handleLightboxAppear() {
        AudioHoverPreviewController.shared.stopImmediately()
        syncVideoWatchTrackingContext()
        isFocused = true
        syncMetalStageCallbacks()
        if appState.lightboxHighlightPersonId != nil {
            showFaceOverlays = true
        }
        syncMetalStagePreferences()
        installCommandZoomMonitor()
        loadItem()
    }

    private func handleLightboxItemChanged() {
        editingFaceOverlay = nil
        showQuickTagPopover = false
        showKnnRecsPopover = false
        userDismissedAuto2DInspect = false
        selectedArtboardPath = nil
        pdfUseBookSpread = false
        pendingJumpBookPage = nil
        svgRecolorMode = .original
        isRoISelectionMode = false
        roiDragStart = nil
        roiDragCurrent = nil
        if appState.lightboxHighlightPersonId != nil {
            showFaceOverlays = true
        }
        resetTransform()
        syncMetalStageCallbacks()
        syncMetalStagePreferences()
        updateCommandZoomMonitorHandler()
        loadItem()
    }

    private func handleLightboxDisappear() {
        removeCommandZoomMonitor()
        metalStageController.onPrimaryPresented = nil
        metalStageController.onDatalessAssetEncountered = nil
        loadTask?.cancel()
        preloadTask?.cancel()
        knnTask?.cancel()
        stopHighlightReelIfActive()
        videoController.teardown()
        animatedController.teardown()
    }

    private func handleTabKeyPress() -> TroveKeyPressResult {
        if ClipboardService.isTextInputFirstResponder()
            || showQuickTagPopover
            || showKnnRecsPopover
            || editingFaceOverlay != nil
            || isRoISelectionMode
            || !appState.pendingInPlaceDeleteItems.isEmpty
            || appState.activeBatchSheet != nil
            || NSApp.keyWindow?.attachedSheet != nil
        {
            return .ignored
        }
        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .easeOut(duration: 0.16)) {
            isCleanMode.toggle()
        }
        return .handled
    }

    private func handleEscapeKeyPress() -> TroveKeyPressResult {
        if isRoISelectionMode {
            isRoISelectionMode = false
            roiDragStart = nil
            roiDragCurrent = nil
            return .handled
        }
        if isCleanMode { isCleanMode = false; return .handled }
        if showQuickTagPopover { showQuickTagPopover = false; return .handled }
        if showKnnRecsPopover { showKnnRecsPopover = false; return .handled }
        if editingFaceOverlay != nil { editingFaceOverlay = nil; return .handled }
        let escBox = LightboxEscapeConsumeBox()
        NotificationCenter.default.post(name: .troveLightboxEscapePressed, object: escBox)
        if escBox.consumed { return .handled }
        closeLightboxAndStopReel()
        return .handled
    }

    private func handleArrowKeyPress(delta: Int) -> TroveKeyPressResult {
        if !appState.pendingInPlaceDeleteItems.isEmpty || ClipboardService.isTextInputFirstResponder() {
            return .ignored
        }
        if stageKind == .pdfBookStage && (!isPDFStage || pdfUseBookSpread) && !NSEvent.modifierFlags.contains(.option) {
            let box = LightboxEscapeConsumeBox()
            NotificationCenter.default.post(
                name: .troveBookTurnPage,
                object: box,
                userInfo: ["itemId": stageContext?.itemId ?? "", "delta": delta]
            )
            if box.consumed { return .handled }
        }
        stopHighlightReelIfActive()
        stagePresentation.stepLightbox(delta, from: itemIdx)
        return .handled
    }

    private func handleDeleteKeyPress() -> TroveKeyPressResult {
        if !appState.pendingInPlaceDeleteItems.isEmpty || ClipboardService.isTextInputFirstResponder() {
            return .ignored
        }
        if appState.scope == .trash {
            // Unify with Wall / List / Audio Strip: Delete / ⌘⌫ in Trash never silently restores.
            return .ignored
        }
        guard appState.guardWritableForLibraryMutation() else { return .handled }
        if !appState.selectedItemIndices.contains(itemIdx) {
            appState.setSelection([itemIdx], primary: itemIdx)
        }
        let deletingIdx = itemIdx
        let fallbackNextIdx: UInt32? = {
            guard let qh = appState.queryHandle, let pos = qh.pos(for: deletingIdx) else { return nil }
            if pos + 1 < qh.total { return qh.itemIdx(at: pos + 1) }
            if pos > 0 { return qh.itemIdx(at: pos - 1) }
            return nil
        }()
        // In-place mode presents InPlaceDeleteConfirmSheet first and only invokes `onConfirmed`
        // after the user explicitly confirms hide or system trash, avoiding premature Lightbox advance.
        appState.moveSelectedToTrash {
            guard stagePresentation.isCurrentLightboxItem(deletingIdx) else { return }
            advanceLightboxAfterRemoval(fallbackNextIdx: fallbackNextIdx, allowFirstFallback: true)
        }
        return .handled
    }

    private func advanceLightboxAfterRemoval(fallbackNextIdx: UInt32?, allowFirstFallback: Bool) {
        if stagePresentation.canStepLightbox(1, from: itemIdx) {
            stagePresentation.stepLightbox(1, from: itemIdx)
        } else if let fallbackNextIdx, appState.queryHandle?.pos(for: fallbackNextIdx) != nil {
            stagePresentation.navigateLightbox(to: fallbackNextIdx)
        } else if allowFirstFallback, let qh = appState.queryHandle, qh.total > 0, let first = qh.itemIdx(at: 0) {
            stagePresentation.navigateLightbox(to: first)
        } else {
            stagePresentation.closeLightbox()
        }
    }

    private func handleCharacterKeyPress(_ press: TroveKeyPressEvent) -> TroveKeyPressResult {
        if !appState.pendingInPlaceDeleteItems.isEmpty || ClipboardService.isTextInputFirstResponder() {
            return .ignored
        }
        if !press.modifiers.intersection([.command, .control, .option]).isEmpty {
            return .ignored
        }
        let ch = press.characters.lowercased()
        let hasShift = press.modifiers.contains(.shift)

        // Phase 1 D1 channel isolation shortcuts (⇧R / ⇧G / ⇧B / ⇧A) on 2D Metal stage
        if hasShift && stageKind == .metal2DCanvas && mediaKind == .staticImage {
            switch ch {
            case "r": metalStageController.toggleChannel(.red); return .handled
            case "g": metalStageController.toggleChannel(.green); return .handled
            case "b": metalStageController.toggleChannel(.blue); return .handled
            case "a": metalStageController.toggleChannel(.alpha); return .handled
            default: break
            }
        }

        // Pro video review keyboard controls (strictly gated on `.videoMotionStage`)
        if stageKind == .videoMotionStage, let res = handleVideoStageKey(ch: ch, hasShift: hasShift) {
            return res
        }

        // P0-6 Audio studio shortcuts: I / [ = In, O / ] = Out, L = Loop toggle
        if stageKind == .audioStudioStage && !hasShift {
            let targetAudioId = (stageContext?.itemId.isEmpty == false) ? stageContext?.itemId : safeOriginalPath
            if let targetAudioId, AmbientAudioEngine.shared.currentAssetId == targetAudioId {
                switch ch {
                case "i", "[": AmbientAudioEngine.shared.inPoint = AmbientAudioEngine.shared.currentTime; return .handled
                case "o", "]": AmbientAudioEngine.shared.outPoint = AmbientAudioEngine.shared.currentTime; return .handled
                case "l": AmbientAudioEngine.shared.toggleLoop(); return .handled
                default: break
                }
            }
        }

        if ["g", "a", "\\", "[", "]", "<", ">"].contains(ch) { return .ignored }
        if ch == "h" {
            troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .easeOut(duration: 0.16)) {
                isCleanMode.toggle()
            }
            return .handled
        }
        if ch == "," || ch == "." {
            guard mediaKind == .animatedImage else { return .ignored }
            animatedController.stepFrame(ch == "," ? -1 : 1)
            return .handled
        }
        if ch == "z" {
            guard supportsZoomAndRotate else { return .ignored }
            toggleOneToOneMode(anchorInViewport: currentStageCursorLocation())
            return .handled
        }
        if let digit = Int(ch), (0...5).contains(digit) {
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return .handled
            }
            if let iid = brief?.id {
                appState.updateItems(ids: [iid], spec: ["star": digit])
            } else {
                appState.updateSelectedItems(spec: ["star": digit])
            }
            if autoAdvance && digit > 0 && stagePresentation.canStepLightbox(1, from: itemIdx) {
                stagePresentation.stepLightbox(1, from: itemIdx)
            }
            return .handled
        }
        if ch == "r" {
            guard supportsZoomAndRotate else { return .ignored }
            rotateClockwiseAndPersist()
            return .handled
        }
        if ch == "i" {
            troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.22)) {
                appState.showInspector.toggle()
            }
            return .handled
        }
        if let iid = brief?.id {
            switch ch {
            case "p":
                appState.setTriage(.pick, forItemIds: [iid])
                if autoAdvance && stagePresentation.canStepLightbox(1, from: itemIdx) { stagePresentation.stepLightbox(1, from: itemIdx) }
                return .handled
            case "x":
                appState.setTriage(.reject, forItemIds: [iid])
                if autoAdvance && stagePresentation.canStepLightbox(1, from: itemIdx) { stagePresentation.stepLightbox(1, from: itemIdx) }
                return .handled
            case "u": appState.setTriage(.none, forItemIds: [iid]); return .handled
            case "b": appState.toggleShelf(itemIdx: itemIdx); return .handled
            default: break
            }
        }
        switch ch {
        case "t":
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return .handled
            }
            showQuickTagPopover.toggle()
            return .handled
        case "c":
            var pair = [itemIdx]
            if let next = appState.neighborItemIndices(around: itemIdx).first { pair.append(next) }
            stopHighlightReelIfActive()
            stagePresentation.switchFromLightboxToCompare(indices: pair)
            return .handled
        case "n":
            let list = Array(Set([itemIdx] + appState.neighborItemIndices(around: itemIdx))).prefix(6).map { $0 }
            stopHighlightReelIfActive()
            stagePresentation.switchFromLightboxToSurvey(indices: list)
            return .handled
        case "f":
            guard mediaKind == .staticImage else { return .ignored }
            withAnimation(.easeOut(duration: 0.16)) { showFaceOverlays.toggle() }
            return .handled
        default:
            return .ignored
        }
    }

    private func handleVideoStageKey(ch: String, hasShift: Bool) -> TroveKeyPressResult? {
        func postVideoAction(_ action: VideoStageShortcutAction) -> TroveKeyPressResult {
            NotificationCenter.default.post(name: .troveVideoStageAction, object: nil, userInfo: ["action": action.rawValue])
            return .handled
        }
        switch ch {
        case "j": videoController.shuttleBackward(); return .handled
        case "k": videoController.shuttleStop(); return .handled
        case "l": videoController.shuttleForward(); return .handled
        case "i": videoController.setLoopIn(); return .handled
        case "o": videoController.setLoopOut(); return .handled
        case "m":
            guard canMutateLibraryStore else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return .handled
            }
            if hasShift {
                _ = videoController.addRangeBookmark()
                appState.showToast(TroveL10n.t("video.marker.range_added_toast", fallback: "已添加区间镜头标记"))
            } else {
                _ = videoController.addBookmarkAtCurrentTime()
                appState.showToast(TroveL10n.t("video.marker.added_toast", fallback: "已添加视频镜头标记"))
            }
            return .handled
        case ",": videoController.stepFrame(hasShift ? -10 : -1); return .handled
        case "<": videoController.stepFrame(-10); return .handled
        case ".": videoController.stepFrame(hasShift ? 10 : 1); return .handled
        case ">": videoController.stepFrame(10); return .handled
        case "[": videoController.jumpToPreviousBookmark(); return .handled
        case "]": videoController.jumpToNextBookmark(); return .handled
        case "\\": return postVideoAction(.toggleLUTBypass)
        case "g" where !hasShift: return postVideoAction(.cycleGuides)
        case "f" where !hasShift: return postVideoAction(.toggleFlipHorizontal)
        case "z" where !hasShift: return postVideoAction(.toggleZoom)
        default: return nil
        }
    }

    // MARK: - Extensible 13-Way Inspection Stage Router (Domain × Traits + 7-Way Parity, Typed @ViewBuilder)

    @ViewBuilder
    private var mediaStage: some View {
        if let ctx = stageContext {
            let copyAction: (String) -> Void = { text in
                TrovePasteboard.copy(text, appState: appState)
            }
            let toastAction: (String, ToastSeverity) -> Void = { msg, severity in
                appState.showToast(msg, severity: severity)
            }
            routedInspectionStage(
                ctx: ctx,
                localOrigPath: safeOriginalPath,
                isDatalessOrig: isOriginalDataless,
                copyAction: copyAction,
                toastAction: toastAction
            )
        } else if shouldPreMountMetalStageOnFrameZero {
            staticImageStage
        } else {
            Color.clear
        }
    }

    @ViewBuilder
    private func routedInspectionStage(
        ctx: AssetStageContext,
        localOrigPath: String?,
        isDatalessOrig: Bool,
        copyAction: @escaping (String) -> Void,
        toastAction: @escaping (String, ToastSeverity) -> Void
    ) -> some View {
        switch stageKind {
        case .typographicPromptStage, .codeSnippetStage, .designAtomStage, .archiveBrowserStage:
            creativeAndArchiveStage(
                ctx: ctx,
                localOrigPath: localOrigPath,
                isDatalessOrig: isDatalessOrig,
                copyAction: copyAction,
                toastAction: toastAction
            )
        case .lutGradeStage, .shaderSandboxStage, .spatial3DStage, .sandboxedWebStage, .fontFamilyStage:
            visualAndSpatialStage(
                ctx: ctx,
                localOrigPath: localOrigPath,
                isDatalessOrig: isDatalessOrig,
                toastAction: toastAction
            )
        case .audioStudioStage, .videoMotionStage, .pdfBookStage, .animatedRaster, .metal2DCanvas:
            mediaAndDocumentStage(
                ctx: ctx,
                localOrigPath: localOrigPath,
                isDatalessOrig: isDatalessOrig,
                toastAction: toastAction
            )
        }
    }

    @ViewBuilder
    private func creativeAndArchiveStage(
        ctx: AssetStageContext,
        localOrigPath: String?,
        isDatalessOrig: Bool,
        copyAction: @escaping (String) -> Void,
        toastAction: @escaping (String, ToastSeverity) -> Void
    ) -> some View {
        switch stageKind {
        case .typographicPromptStage:
            TypographicPromptStageView(
                appState: appState,
                context: ctx,
                onCopyText: copyAction
            )

        case .codeSnippetStage:
            if ctx.payload == nil && localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else {
                CodeSandboxStageView(
                    context: ctx,
                    primaryURL: localOrigPath.map(URL.init(fileURLWithPath:)),
                    onCopyText: copyAction,
                    appState: appState,
                    onSaveVirtualBody: appState.isWritable ? { updatedBody in
                        appState.updateVirtualAsset(id: ctx.itemId, bodyText: updatedBody)
                    } : nil,
                    onToast: toastAction
                )
            }

        case .designAtomStage:
            if ctx.payload == nil && localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else {
                let isVirtualAtom = (ctx.representation == .virtual || ctx.payload != nil)
                DesignAtomStageView(
                    context: ctx,
                    primaryURL: localOrigPath.map(URL.init(fileURLWithPath:)),
                    assetLinks: cachedAssetLinks,
                    isWritable: appState.isWritable,
                    readOnlyReason: appState.readOnlyReasonMessage,
                    onOpenLinkedAsset: { targetId in
                        if let idx = appState.itemIndex(forItemId: targetId) {
                            stagePresentation.navigateLightbox(to: idx)
                        }
                    },
                    onSaveVirtualPayload: isVirtualAtom ? { bodyText, bodyJson in
                        appState.updateVirtualAsset(id: ctx.itemId, bodyText: bodyText, bodyJson: bodyJson)
                    } : nil,
                    onToast: toastAction,
                    onCopyText: copyAction
                )
            }

        case .archiveBrowserStage:
            let normExt = AssetTaxonomy.normalizeExt(ctx.ext)
            if ctx.payload?.typedKind == .webBookmark || ctx.payload?.typedKind == .cloudRef {
                VirtualPayloadStageView(
                    context: ctx,
                    onCopyText: copyAction,
                    onUpdatePayload: appState.isWritable ? { updatedBody in
                        appState.updateVirtualAsset(id: ctx.itemId, bodyText: updatedBody)
                    } : nil
                )
            } else if ctx.traits.contains(.webBookmark) || normExt == "url" || normExt == "webloc" {
                if localOrigPath == nil && isDatalessOrig {
                    datalessMediaFallback
                } else if let path = localOrigPath {
                    LightboxWebBookmarkCardView(
                        title: ctx.name,
                        filePath: path,
                        onCopyText: copyAction
                    )
                } else {
                    missingMediaFallback
                }
            } else if ctx.payload == nil && localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else {
                ArchiveBrowserStageView(
                    appState: appState,
                    context: ctx,
                    primaryURL: localOrigPath.map(URL.init(fileURLWithPath:)),
                    onToast: toastAction
                )
            }

        default:
            staticImageStage
        }
    }

    @ViewBuilder
    private func visualAndSpatialStage(
        ctx: AssetStageContext,
        localOrigPath: String?,
        isDatalessOrig: Bool,
        toastAction: @escaping (String, ToastSeverity) -> Void
    ) -> some View {
        switch stageKind {
        case .lutGradeStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                LUTGradeStageView(
                    lutURL: URL(fileURLWithPath: path),
                    title: ctx.name,
                    lutLensState: appState.lutLensState,
                    sharedRenderer: appState.lutLensState.existingRenderer,
                    onToast: toastAction
                )
            } else {
                missingMediaFallback
            }

        case .shaderSandboxStage:
            if ctx.payload == nil && localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else {
                let isVirtualShader = (ctx.representation == .virtual || ctx.payload != nil)
                MetalShaderSandboxView(
                    shaderURL: localOrigPath.map(URL.init(fileURLWithPath:)),
                    initialSource: ctx.payload?.bodyText,
                    title: ctx.name,
                    isWritable: appState.isWritable,
                    readOnlyReason: appState.readOnlyReasonMessage,
                    onSaveVirtualSource: isVirtualShader ? { updatedCode in
                        appState.updateVirtualAsset(id: ctx.itemId, bodyText: updatedCode)
                    } : nil,
                    onToast: toastAction
                )
            }

        case .spatial3DStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                Spatial3DMaterialStageView(
                    context: ctx,
                    primaryURL: URL(fileURLWithPath: path),
                    libHandle: appState.libHandle,
                    vaultFilter: StageVaultFilter.from(appState),
                    onOpenQuickLook: { openSystemQuickLook() },
                    onOpenDefaultApp: { appState.openSelectedInDefaultApp() },
                    onToast: toastAction
                )
            } else {
                missingMediaFallback
            }

        case .sandboxedWebStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                let webKind = InspectionStageRegistry.sandboxedWebKind(for: ctx) ?? .lottieJSON
                let subParts: [String] = {
                    var parts: [String] = []
                    if !ctx.ext.isEmpty { parts.append(ctx.ext.uppercased()) }
                    if let w = brief?.width, let h = brief?.height, w > 0, h > 0 {
                        parts.append("\(Int(w))×\(Int(h))")
                    }
                    if let dur = brief?.duration, dur > 0.05 {
                        parts.append(TroveFormat.duration(dur))
                    }
                    return parts
                }()
                SandboxedWebStageView(
                    assetPath: path,
                    kind: webKind,
                    title: ctx.name.isEmpty ? URL(fileURLWithPath: path).lastPathComponent : ctx.name,
                    subtitle: subParts.isEmpty ? nil : subParts.joined(separator: " · ")
                )
            } else {
                missingMediaFallback
            }

        case .fontFamilyStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                FontFamilyStageView(
                    context: ctx,
                    primaryURL: URL(fileURLWithPath: path),
                    onOpenQuickLook: { openSystemQuickLook() },
                    onOpenDefaultApp: { appState.openSelectedInDefaultApp() },
                    onToast: toastAction,
                    fontLensState: appState.fontLensState,
                    libHandle: appState.libHandle,
                    vaultFilter: StageVaultFilter.from(appState)
                )
            } else {
                missingMediaFallback
            }

        default:
            staticImageStage
        }
    }

    @ViewBuilder
    private func mediaAndDocumentStage(
        ctx: AssetStageContext,
        localOrigPath: String?,
        isDatalessOrig: Bool,
        toastAction: @escaping (String, ToastSeverity) -> Void
    ) -> some View {
        switch stageKind {
        case .audioStudioStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                AudioStudioStageView(
                    context: ctx,
                    primaryURL: URL(fileURLWithPath: path),
                    fileSize: brief?.size ?? 0,
                    isWritable: appState.isWritable,
                    aiPrivacy: cachedItemAIPrivacy,
                    folderAllowed: cachedFolderAIAllowed,
                    onToast: toastAction,
                    onTranscriptUpdated: { segments, soundTags in
                        guard !ctx.itemId.isEmpty else { return }
                        let textBody = segments
                            .map { $0.text.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                            .joined(separator: " ")
                        let tagBody = soundTags
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                            .joined(separator: " ")
                        let combined = [textBody, tagBody].filter { !$0.isEmpty }.joined(separator: "\n")
                        guard !combined.isEmpty else { return }
                        let entry = [ctx.itemId: combined]
                        appState.extendedMeta.mergeOCRResults(entry)
                        _ = appState.libHandle?.setOCRMap(entry)
                        appState.showToast(
                            TroveL10n.t("audio.ai.indexed_toast", fallback: "语音转写与声音标签已写入全文检索"),
                            severity: .success
                        )
                    },
                    libHandle: appState.libHandle,
                    vaultFilter: StageVaultFilter.from(appState),
                    onOpenABCompare: { idxA, idxB in
                        AmbientAudioEngine.shared.pause()
                        appState.lightboxItemIdx = nil
                        appState.compareItemIndices = [idxA, idxB]
                    }
                )
            } else {
                missingMediaFallback
            }

        case .videoMotionStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                MotionVideoStageView(
                    context: ctx,
                    primaryURL: URL(fileURLWithPath: path),
                    videoController: videoController,
                    canImportFrame: appState.isWritable,
                    readOnlyReason: appState.readOnlyReasonMessage,
                    onCaptureFrame: { captureCurrentVideoFrame() },
                    onOpenQuickLook: { openSystemQuickLook() },
                    onOpenDefaultApp: { appState.openSelectedInDefaultApp() },
                    onToast: toastAction,
                    appState: appState,
                    aiPrivacy: cachedItemAIPrivacy,
                    folderAllowed: cachedFolderAIAllowed,
                    onSaveFrameImage: { cg, sec in
                        saveCapturedVideoFrameToLibrary(cg, timestampSeconds: sec)
                    }
                )
            } else {
                missingMediaFallback
            }

        case .pdfBookStage:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                let isPDF = AssetTaxonomy.normalizeExt(ctx.ext) == "pdf"
                if !isPDF || pdfUseBookSpread {
                    BookSpreadStageView(
                        appState: appState,
                        context: ctx,
                        primaryURL: URL(fileURLWithPath: path),
                        initialPage: pendingJumpBookPage,
                        onConsumeArrowKeys: true,
                        onToast: toastAction
                    )
                } else {
                    LightboxPDFViewer(url: URL(fileURLWithPath: path))
                        .onReceive(NotificationCenter.default.publisher(for: .troveJumpToBookPage)) { note in
                            if let targetId = note.userInfo?["itemId"] as? String, targetId == ctx.itemId {
                                if let pageNum = note.userInfo?["page"] as? Int {
                                    pendingJumpBookPage = max(0, pageNum - 1)
                                }
                                pdfUseBookSpread = true
                            }
                        }
                }
            } else {
                missingMediaFallback
            }

        case .animatedRaster:
            if localOrigPath == nil && isDatalessOrig {
                datalessMediaFallback
            } else if let path = localOrigPath {
                LightboxAnimatedImageView(
                    path: path,
                    controller: animatedController,
                    zoomScale: $zoomScale,
                    baseZoomScale: $baseZoomScale,
                    panOffset: $panOffset,
                    dragStartOffset: $dragStartOffset,
                    isOneToOneMode: $isOneToOneMode,
                    rotationDegrees: rotationDegrees,
                    showCheckerboard: showCheckerboard,
                    backingScaleFactor: effectiveBackingScale,
                    onViewportMetricsChanged: { vp, px in
                        viewportSize = vp
                        if px.width > 0 && px.height > 0 {
                            imagePixelSize = px
                        }
                    }
                )
            } else {
                missingMediaFallback
            }

        case .metal2DCanvas:
            staticImageStage

        default:
            staticImageStage
        }
    }

    @ViewBuilder
    private var staticImageStage: some View {
        let hasStageMedia = !hasLoadedCurrentItem || (originalPath != nil) || (cachedThumbPath != nil)
        if hasStageMedia {
            ZStack {
                MetalMediaStageView(
                    controller: metalStageController,
                    loupeThumbnail: inspectorLoupeThumbnail
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                if showFaceOverlays, let iid = brief?.id {
                    LightboxMetalFaceOverlayAnchor(
                        appState: appState,
                        stageController: metalStageController,
                        itemId: iid,
                        fallbackPixelSize: resolvedPixelSize,
                        backingScale: effectiveBackingScale,
                        rotationDegrees: rotationDegrees,
                        highlightedPersonId: appState.lightboxHighlightPersonId,
                        editingFaceOverlay: $editingFaceOverlay,
                        faceNameDraft: $faceNameDraft
                    )
                }

                if isRoISelectionMode {
                    GeometryReader { geo in
                        roiSelectionOverlay(viewportSize: geo.size)
                    }
                }
            }
            .clipped()
        } else {
            missingMediaFallback
        }
    }

    @ViewBuilder
    private func roiSelectionOverlay(viewportSize vp: CGSize) -> some View {
        let activeRect: CGRect? = {
            guard let s = roiDragStart, let e = roiDragCurrent else { return nil }
            return CGRect(
                x: min(s.x, e.x),
                y: min(s.y, e.y),
                width: abs(e.x - s.x),
                height: abs(e.y - s.y)
            )
        }()

        ZStack(alignment: .top) {
            TroveGlassTokens.darkStageTint
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 6, coordinateSpace: .local)
                        .onChanged { val in
                            if roiDragStart == nil { roiDragStart = val.startLocation }
                            roiDragCurrent = val.location
                        }
                        .onEnded { val in
                            let s = roiDragStart ?? val.startLocation
                            let e = val.location
                            roiDragStart = nil
                            roiDragCurrent = nil
                            let dragRect = CGRect(
                                x: min(s.x, e.x),
                                y: min(s.y, e.y),
                                width: abs(e.x - s.x),
                                height: abs(e.y - s.y)
                            )
                            commitRoISearch(dragRect: dragRect, inViewport: vp)
                        }
                )

            if let rect = activeRect, rect.width >= 4, rect.height >= 4 {
                Rectangle()
                    .fill(Color.accentColor.opacity(0.16))
                    .overlay(
                        Rectangle()
                            .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                    )
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)
                    .allowsHitTesting(false)
            }

            HStack(spacing: 8) {
                Image(systemName: "viewfinder")
                    .font(.caption.weight(.semibold))
                Text(TroveL10n.t("lightbox.roi.hint", fallback: "拖动画框选择局部区域进行语义搜图（Esc 取消）"))
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                TroveGlassPillButton(title: TroveL10n.t("common.cancel", fallback: "取消"), style: .darkStage, compact: true) {
                    isRoISelectionMode = false
                    roiDragStart = nil
                    roiDragCurrent = nil
                }
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .troveDarkStageGlassPill(interactive: false)
            .padding(.top, 12)
        }
    }

    @MainActor
    private func commitRoISearch(dragRect: CGRect, inViewport vp: CGSize) {
        guard dragRect.width >= 14, dragRect.height >= 14, vp.width > 10, vp.height > 10 else {
            appState.showToast("框选区域过小，请拖动更大区域")
            return
        }
        let px = metalStageController.imagePixelSize.width > 0 ? metalStageController.imagePixelSize : resolvedPixelSize
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: px,
            viewportSize: vp,
            backingScaleFactor: effectiveBackingScale,
            rotationDegrees: rotationDegrees
        )
        let visW = max(1.0, metrics.fittedPointSize.width * metalStageController.zoomScale)
        let visH = max(1.0, metrics.fittedPointSize.height * metalStageController.zoomScale)
        let imgOriginX = vp.width * 0.5 + metalStageController.panOffset.width - visW * 0.5
        let imgOriginY = vp.height * 0.5 + metalStageController.panOffset.height - visH * 0.5
        let imgRect = CGRect(x: imgOriginX, y: imgOriginY, width: visW, height: visH)
        let inter = dragRect.intersection(imgRect)
        guard !inter.isNull, inter.width >= 8, inter.height >= 8 else {
            appState.showToast("请在图像区域内框选搜索目标")
            return
        }
        let normRect = CGRect(
            x: max(0.0, min(1.0, (inter.minX - imgRect.minX) / imgRect.width)),
            y: max(0.0, min(1.0, (inter.minY - imgRect.minY) / imgRect.height)),
            width: max(0.02, min(1.0, inter.width / imgRect.width)),
            height: max(0.02, min(1.0, inter.height / imgRect.height))
        )
        isRoISelectionMode = false
        let targetIdx = itemIdx
        stagePresentation.closeLightbox()
        if stagePresentation.isDetached,
           let mainWin = WorkspaceWindowManager.shared.window(for: appState.windowSessionId)
        {
            mainWin.makeKeyAndOrderFront(nil)
        }
        appState.searchByImageRegion(itemIdx: targetIdx, normalizedRect: normRect)
    }

    private var missingMediaFallback: some View {
        VStack(spacing: 12) {
            Image(systemName: mediaKind != .staticImage ? mediaKind.sfSymbol : TroveFormat.sfSymbol(forExt: brief?.ext ?? ""))
                .font(.system(size: 52))
                .foregroundStyle(.secondary)
            Text(brief?.name ?? "无法预览")
                .foregroundStyle(.primary)
        }
    }

    private var datalessMediaFallback: some View {
        let iid = brief?.id ?? stageContext?.itemId ?? ""
        return VStack(spacing: 14) {
            Image(systemName: "icloud.and.arrow.down")
                .font(.system(size: 46))
                .foregroundStyle(Color.accentColor)
            Text(brief?.name ?? stageContext?.name ?? "iCloud 云端素材")
                .font(.headline)
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.center)
            Text("该原文件位于 iCloud 云端（尚未下载到本地）。为避免静默下载风暴，请先下载原文件后再预览。")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
            if !iid.isEmpty {
                TroveGlassPillButton(
                    title: TroveL10n.t("icloud.action.download_original", fallback: "下载原文件"),
                    systemImage: "icloud.and.arrow.down",
                    style: .accent
                ) {
                    Task { @MainActor in
                        let ok = await appState.hydrateItem(id: iid)
                        if ok && (brief?.id == iid || stageContext?.itemId == iid) {
                            metalStageController.reloadPrimaryAfterHydration()
                            loadItem()
                        }
                    }
                }
            }
            if appState.highlightReel.isActive {
                datalessHighlightReelBar
            }
        }
        .padding(28)
        .troveDarkStageGlassCard(cornerRadius: 20, interactive: true)
    }

    private var datalessHighlightReelBar: some View {
        let reel = appState.highlightReel
        return HStack(spacing: 8) {
            Text(
                TroveL10n.f(
                    "video.reel.pill_progress",
                    fallback: "高光连播 %d/%d",
                    reel.currentIndex + 1,
                    max(1, reel.count)
                )
            )
            .font(.caption.monospacedDigit().weight(.semibold))
            .foregroundStyle(.secondary)

            TroveGlassPillButton(
                title: TroveL10n.t("video.reel.next", fallback: "下一个高光片段"),
                systemImage: "forward.end.fill",
                style: .darkStage,
                compact: true
            ) {
                if let next = appState.highlightReel.advanceNext(), next.itemIdx >= 0 {
                    let targetIdx = UInt32(next.itemIdx)
                    if !stagePresentation.isCurrentLightboxItem(targetIdx) {
                        stagePresentation.navigateLightbox(to: targetIdx)
                    }
                } else {
                    appState.stopHighlightReel()
                }
            }

            TroveGlassIconButton(
                systemImage: "xmark",
                size: 24,
                iconSize: 10,
                iconWeight: .bold,
                isCircular: true,
                darkStage: true
            ) {
                appState.stopHighlightReel()
            }
            .help(TroveL10n.t("video.reel.exit", fallback: "退出高光连播"))
            .accessibilityLabel(TroveL10n.t("video.reel.exit", fallback: "退出高光连播"))
        }
        .padding(.top, 4)
    }

    // MARK: - Top HUD (Locked 40pt Single-Row Height, Zero Wrap, Zero Glass Shudder)

    @ViewBuilder
    private var topHUD: some View {
        let posInfo = cachedPositionText

        TroveGlassContainer(spacing: 12) {
            HStack(spacing: 12) {
                // Leading Identity Pill (flexible width with lower priority so trailing tools never wrap)
                HStack(spacing: 8) {
                    TroveGlassIconButton(
                        systemImage: "xmark",
                        size: 28,
                        iconSize: 12.5,
                        iconWeight: .semibold,
                        isCircular: true,
                        darkStage: true
                    ) {
                        closeLightboxAndStopReel()
                    }
                    .help(TroveL10n.t("lightbox.action.close_help", fallback: "关闭大图 (Esc)"))
                    .accessibilityLabel(TroveL10n.t("lightbox.action.close", fallback: "关闭大图"))

                    VStack(alignment: .leading, spacing: 1) {
                        Text(brief?.name ?? TroveL10n.t("common.loading", fallback: "加载中…"))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.middle)

                        HStack(spacing: 4) {
                            if !posInfo.isEmpty {
                                Text(posInfo)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            if let ext = brief?.ext, !ext.isEmpty {
                                Text("· \(ext.uppercased())")
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            if let badge = stageKind.badgeLabel ?? mediaKind.badgeLabel {
                                Text(badge)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.accentColor.opacity(0.84), in: Capsule())
                            }
                            if let ctx = stageContext, ctx.compoundKind != .none {
                                Text(ctx.compoundKind.badgeText(memberCount: ctx.members.count))
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.white)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 1)
                                    .background(Color.blue.opacity(0.78), in: Capsule())
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                        .lineLimit(1)
                    }
                    .frame(minWidth: 88, maxWidth: isCompactHUD ? 200 : 280, alignment: .leading)
                    .padding(.trailing, 6)
                }
                .padding(.horizontal, 8)
                .frame(height: 40)
                .troveDarkStageGlassPill(interactive: false)
                .layoutPriority(0)

                // Apple Photos Edited / Original Version Switch Pill (shown when asset has adjustments)
                if let apMeta = applePhotosMeta,
                   apMeta.hasAdjustments,
                   stageKind == .metal2DCanvas || stageKind == .videoMotionStage
                {
                    HStack(spacing: 2) {
                        ForEach(ApplePhotosVersionMode.allCases) { ver in
                            let selected = (applePhotosVersion == ver)
                            Button {
                                guard applePhotosVersion != ver else { return }
                                applePhotosVersion = ver
                                if stageKind == .videoMotionStage {
                                    videoController.reloadApplePhotosVersion(ver)
                                } else {
                                    metalStageController.setApplePhotosVersion(ver)
                                }
                            } label: {
                                Text(ver.shortLabel)
                                    .font(.caption.weight(selected ? .semibold : .medium))
                                    .foregroundStyle(selected ? .primary : .secondary)
                                    .padding(.horizontal, 10)
                                    .frame(height: 26)
                                    .background(
                                        selected ? Color.accentColor.opacity(0.28) : Color.clear,
                                        in: Capsule()
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(ver.description)
                            .accessibilityLabel(ver.shortLabel)
                        }
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 40)
                    .troveDarkStageGlassPill(interactive: false)
                    .layoutPriority(1)
                }

                Spacer(minLength: 8)

                // Trailing Action Toolbar Pill (fixed 40pt height, single-line locked, interactive: false prevents whole-bar wobble)
                HStack(spacing: 4) {
                    if supportsZoomAndRotate {
                        LightboxZoomControlsCluster(
                            controller: metalStageController,
                            isStaticImage: mediaKind == .staticImage,
                            fallbackPixelSize: resolvedPixelSize,
                            animatedViewportSize: viewportSize,
                            rotationDegrees: rotationDegrees,
                            backingScale: effectiveBackingScale,
                            animationsEnabled: appState.displayOptions.enableAnimations,
                            reduceMotion: reduceMotion,
                            animatedZoomScale: $zoomScale,
                            animatedBaseZoomScale: $baseZoomScale,
                            animatedIsOneToOne: $isOneToOneMode,
                            onToggleAnimatedOneToOne: { toggleOneToOneMode() }
                        )

                        Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

                        TroveGlassIconButton(
                            systemImage: "rotate.right",
                            size: 28,
                            iconSize: 12.5,
                            isCircular: true,
                            darkStage: true
                        ) {
                            rotateClockwiseAndPersist()
                        }
                        .help(TroveL10n.t("lightbox.action.rotate_help", fallback: "顺时针旋转 90° 并记住方向 (R)"))
                        .accessibilityLabel(TroveL10n.t("lightbox.action.rotate", fallback: "顺时针旋转 90 度"))

                        // Unified Stage Backdrop + Transparency Grid Menu
                        Menu {
                            ForEach(LightboxStageBackground.allCases) { bg in
                                Button {
                                    appState.lightboxStageBackground = bg
                                } label: {
                                    if appState.lightboxStageBackground == bg {
                                        Label(bg.label, systemImage: "checkmark")
                                    } else {
                                        Text(bg.label)
                                    }
                                }
                            }
                            Divider()
                            Button {
                                showCheckerboard.toggle()
                            } label: {
                                if showCheckerboard {
                                    Label(TroveL10n.t("lightbox.stage.checkerboard", fallback: "透明背景棋盘格"), systemImage: "checkmark")
                                } else {
                                    Label(TroveL10n.t("lightbox.stage.checkerboard", fallback: "透明背景棋盘格"), systemImage: "checkerboard.rectangle")
                                }
                            }
                        } label: {
                            LightboxCircularMenuLabel(
                                systemImage: showCheckerboard ? "checkerboard.rectangle" : "circle.lefthalf.filled",
                                isActive: showCheckerboard || appState.lightboxStageBackground != .auto
                            )
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .troveNoFocusRing()
                        .fixedSize()
                        .help(TroveL10n.t("lightbox.stage.backdrop_help", fallback: "舞台背景与透明棋盘格（跟随外观 / 纯黑 / 中灰 / 浅灰）"))
                        .accessibilityLabel(TroveL10n.t("lightbox.stage.backdrop", fallback: "切换舞台背景与透明网格"))

                        if mediaKind == .staticImage {
                            LightboxInspectToggleButton(
                                controller: metalStageController,
                                isManuallyExpanded: $show2DInspectStrip,
                                userDismissedAuto: $userDismissedAuto2DInspect,
                                hasAutoContext: hasAuto2DInspectContext
                            )

                            TroveGlassIconButton(
                                systemImage: "crop",
                                size: 28,
                                iconSize: 12.5,
                                isCircular: true,
                                isActive: isRoISelectionMode,
                                darkStage: true
                            ) {
                                isRoISelectionMode.toggle()
                            }
                            .help(TroveL10n.t("lightbox.roi.help", fallback: "框选局部区域语义搜图 (RoI)"))
                            .accessibilityLabel(TroveL10n.t("lightbox.roi.a11y", fallback: "局部区域语义搜图"))

                            LightboxFaceToggleButton(
                                faceEngine: appState.faceEngine,
                                itemId: brief?.id,
                                showFaceOverlays: $showFaceOverlays
                            )
                        }

                        Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
                    } else if isPDFStage {
                        TroveGlassIconButton(
                            systemImage: pdfUseBookSpread ? "doc.plaintext" : "book.pages",
                            size: 28,
                            iconSize: 12.5,
                            isCircular: true,
                            isActive: pdfUseBookSpread,
                            darkStage: true
                        ) {
                            pdfUseBookSpread.toggle()
                        }
                        .help(
                            pdfUseBookSpread
                                ? TroveL10n.t("stage.book.switch_pdf", fallback: "返回连续 PDF 视图")
                                : TroveL10n.t("stage.book.switch_spread", fallback: "双页画册 / 摘页情绪板")
                        )
                        .accessibilityLabel(
                            pdfUseBookSpread
                                ? TroveL10n.t("stage.book.switch_pdf", fallback: "返回连续 PDF 视图")
                                : TroveL10n.t("stage.book.switch_spread", fallback: "双页画册视图")
                        )

                        Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
                    }

                    TroveGlassIconButton(
                        systemImage: "film.stack",
                        size: 28,
                        iconSize: 12.5,
                        isCircular: true,
                        isActive: showFilmstrip,
                        darkStage: true
                    ) {
                        showFilmstrip.toggle()
                    }
                    .help(TroveL10n.t("lightbox.action.filmstrip_help", fallback: "显示或隐藏底部胶片带"))
                    .accessibilityLabel(TroveL10n.t("lightbox.action.filmstrip", fallback: "显示或隐藏胶片带"))

                    TroveGlassIconButton(
                        systemImage: "viewfinder",
                        size: 28,
                        iconSize: 12.5,
                        isCircular: true,
                        darkStage: true
                    ) {
                        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                            isCleanMode.toggle()
                        }
                    }
                    .help(TroveL10n.t("lightbox.clean_mode", fallback: "纯净全屏 (Tab / H)"))
                    .accessibilityLabel(TroveL10n.t("lightbox.action.clean_a11y", fallback: "纯净全屏隐藏控制栏"))

                    TroveGlassIconButton(
                        systemImage: "sidebar.trailing",
                        size: 28,
                        iconSize: 12.5,
                        isCircular: true,
                        isActive: appState.showInspector,
                        darkStage: true
                    ) {
                        appState.showInspector.toggle()
                    }
                    .help(TroveL10n.t("lightbox.action.inspector_help", fallback: "显示或隐藏检查器 (I)"))
                    .accessibilityLabel(TroveL10n.t("lightbox.action.inspector", fallback: "显示或隐藏检查器"))

                    TroveGlassIconButton(
                        systemImage: "doc.on.doc",
                        size: 28,
                        iconSize: 12.5,
                        isCircular: true,
                        darkStage: true
                    ) {
                        _ = ClipboardService.copySelection(from: appState, itemIndices: [itemIdx])
                    }
                    .help(TroveL10n.t("lightbox.action.copy_help", fallback: "复制素材 (⌘C)"))
                    .accessibilityLabel(TroveL10n.t("lightbox.action.copy", fallback: "复制素材"))

                    if isCompactHUD {
                        Menu {
                            Button {
                                appState.libHandle?.revealItem(itemIdx: itemIdx)
                            } label: {
                                Label(TroveL10n.t("lightbox.action.reveal", fallback: "在 Finder 中显示"), systemImage: "folder")
                            }
                            Button {
                                appState.openSelectedInDefaultApp()
                            } label: {
                                Label(TroveL10n.t("lightbox.action.open_default", fallback: "用默认应用打开"), systemImage: "arrow.up.forward.app")
                            }
                            Divider()
                            Button {
                                openSystemQuickLook()
                            } label: {
                                Label(TroveL10n.t("lightbox.action.quicklook", fallback: "系统快速查看 (⌥Space)"), systemImage: "eye")
                            }
                        } label: {
                            LightboxCircularMenuLabel(systemImage: "ellipsis", isActive: false)
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .troveNoFocusRing()
                        .fixedSize()
                        .help(TroveL10n.t("lightbox.action.more", fallback: "更多文件操作"))
                        .accessibilityLabel(TroveL10n.t("lightbox.action.more", fallback: "更多文件操作"))
                    } else {
                        TroveGlassIconButton(
                            systemImage: "folder",
                            size: 28,
                            iconSize: 12.5,
                            isCircular: true,
                            darkStage: true
                        ) {
                            appState.libHandle?.revealItem(itemIdx: itemIdx)
                        }
                        .help(TroveL10n.t("lightbox.action.reveal", fallback: "在 Finder 中显示"))
                        .accessibilityLabel(TroveL10n.t("lightbox.action.reveal", fallback: "在 Finder 中显示"))

                        TroveGlassIconButton(
                            systemImage: "arrow.up.forward.app",
                            size: 28,
                            iconSize: 12.5,
                            isCircular: true,
                            darkStage: true
                        ) {
                            appState.openSelectedInDefaultApp()
                        }
                        .help(TroveL10n.t("lightbox.action.open_default", fallback: "用默认应用打开"))
                        .accessibilityLabel(TroveL10n.t("lightbox.action.open_default", fallback: "用默认应用打开"))

                        TroveGlassIconButton(
                            systemImage: "eye",
                            size: 28,
                            iconSize: 12.5,
                            isCircular: true,
                            darkStage: true
                        ) {
                            openSystemQuickLook()
                        }
                        .help(TroveL10n.t("lightbox.action.quicklook", fallback: "系统快速查看 (⌥Space)"))
                        .accessibilityLabel(TroveL10n.t("lightbox.action.quicklook", fallback: "系统快速查看 (⌥Space)"))
                    }
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .frame(height: 40)
                .troveDarkStageGlassPill(interactive: false)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(1)
            }
        }
        .transaction { $0.animation = nil }
    }

    // MARK: - Unified Bottom Dock (Zero Overlap Across All 15 Inspection Stages)

    private var bottomDock: some View {
        VStack(spacing: 8) {
            if let iid = brief?.id, appState.isICloudLibrary {
                LightboxCloudHydrationPill(
                    appState: appState,
                    hydration: appState.cloudHydration,
                    metalStageController: metalStageController,
                    videoController: videoController,
                    itemId: iid,
                    onReloadAfterHydration: {
                        metalStageController.reloadPrimaryAfterHydration()
                        if stageKind == .videoMotionStage, let op = originalPath {
                            videoController.teardown()
                            videoController.load(url: URL(fileURLWithPath: op), itemId: iid)
                        }
                        loadItem()
                    }
                )
            }

            if is2DStaticStage && !isRoISelectionMode {
                let normExt = AssetTaxonomy.normalizeExt(brief?.ext ?? "")
                if let iid = brief?.id,
                   !iid.isEmpty,
                   (AssetTaxonomy.designExts.contains(normExt)
                       || stageContext?.traits.contains(.multiArtboard) == true)
                {
                    DesignArtboardStripView(
                        itemId: iid,
                        primaryImagePath: safeOriginalPath,
                        selectedArtboardPath: $selectedArtboardPath
                    ) { boardPath in
                        let target = boardPath ?? safeOriginalPath ?? appState.libHandle?.thumbPath(itemIdx: itemIdx)
                        if let target, !target.isEmpty {
                            metalStageController.loadPrimary(
                                path: target,
                                itemId: iid,
                                mediaPipeline: appState.mediaPipeline,
                                resetView: true
                            )
                        }
                    }
                }

                Lightbox2DInspectStripHost(
                    controller: metalStageController,
                    itemId: brief?.id,
                    originalPath: safeOriginalPath,
                    mediaPipeline: appState.mediaPipeline,
                    isManuallyExpanded: $show2DInspectStrip,
                    userDismissedAuto: $userDismissedAuto2DInspect,
                    hasAutoContext: hasAuto2DInspectContext,
                    svgRecolorMode: $svgRecolorMode,
                    svgCustomHex: $svgCustomHex,
                    showCheckerboard: $showCheckerboard,
                    stageBackground: $appState.lightboxStageBackground,
                    onToast: { msg, sev in
                        appState.showToast(msg, severity: sev)
                    }
                )
            }

            bottomTriageBar

            if showFilmstrip {
                lightboxFilmstrip
            }
        }
        .transaction { $0.animation = nil }
    }

    @ViewBuilder
    private var bottomTriageBar: some View {
        ViewThatFits(in: .horizontal) {
            triageBarRow(compact: false, showTags: true)
            triageBarRow(compact: false, showTags: false)
            triageBarRow(compact: true, showTags: false)
            ScrollView(.horizontal, showsIndicators: false) {
                triageBarRow(compact: true, showTags: false)
            }
        }
        .frame(height: 40)
        .troveDarkStageGlassPill(interactive: false)
    }

    private var resolvedMetadataParts: (primary: String?, secondary: String?) {
        var primary: String? = nil
        var secondary: String? = nil

        if let px = imagePixelSize, px.width > 0, px.height > 0, supportsZoomAndRotate {
            primary = "\(Int(px.width.rounded())) × \(Int(px.height.rounded()))"
        } else if let w = brief?.width, let h = brief?.height, w > 0, h > 0 {
            primary = "\(Int(w)) × \(Int(h))"
        } else if let dur = brief?.duration, dur > 0.05 {
            primary = TroveFormat.duration(dur)
        } else if let kindName = stageContext?.payload?.typedKind?.displayName, !kindName.isEmpty {
            primary = kindName
        }

        if let sz = brief?.size, sz > 0 {
            if primary == nil, let dur = brief?.duration, dur > 0.05 {
                primary = TroveFormat.duration(dur)
            }
            secondary = TroveFormat.bytes(sz)
        } else if primary != nil, let dur = brief?.duration, dur > 0.05,
                  stageKind == .videoMotionStage || stageKind == .audioStudioStage
        {
            secondary = TroveFormat.duration(dur)
        }

        return (primary, secondary)
    }

    @ViewBuilder
    private func triageBarRow(compact: Bool, showTags: Bool) -> some View {
        let triage = brief.map { appState.extendedMeta.triageFlag(for: $0.id) } ?? .none
        let inShelf = brief.map { appState.shelfItemIds.contains($0.id) } ?? false
        let meta = resolvedMetadataParts
        let hasMetadata = is2DStaticStage || (meta.primary != nil || meta.secondary != nil)

        HStack(spacing: compact ? 8 : 10) {
            if hasMetadata {
                HStack(spacing: 6) {
                    if is2DStaticStage {
                        LightboxStaticResolutionLabel(
                            controller: metalStageController,
                            fallbackWidth: brief?.width,
                            fallbackHeight: brief?.height
                        )
                    } else if let primary = meta.primary {
                        Text(primary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if let secondary = meta.secondary {
                        Text(secondary)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    if is2DStaticStage {
                        LightboxHDRMicroBadge(controller: metalStageController)
                    }
                }

                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
            }

            // Pick / Reject / Shelf / Tag / Folder / Smart Recs / Auto-Advance Triage Cluster
            HStack(spacing: 4) {
                TroveGlassIconButton(
                    systemImage: triage == .pick ? "checkmark.circle.fill" : "checkmark.circle",
                    size: 28,
                    iconSize: 13.5,
                    isCircular: true,
                    isActive: triage == .pick,
                    darkStage: true,
                    activeTint: .green
                ) {
                    if let iid = brief?.id {
                        appState.setTriage(triage == .pick ? .none : .pick, forItemIds: [iid])
                        if autoAdvance && triage != .pick && stagePresentation.canStepLightbox(1, from: itemIdx) {
                            stagePresentation.stepLightbox(1, from: itemIdx)
                        }
                    }
                }
                .help(triage == .pick ? "取消精选 (P)" : "标记为精选 (P)")
                .accessibilityLabel(triage == .pick ? "取消精选" : "标记为精选")

                TroveGlassIconButton(
                    systemImage: triage == .reject ? "xmark.circle.fill" : "xmark.circle",
                    size: 28,
                    iconSize: 13.5,
                    isCircular: true,
                    isActive: triage == .reject,
                    darkStage: true,
                    activeTint: .red
                ) {
                    if let iid = brief?.id {
                        appState.setTriage(triage == .reject ? .none : .reject, forItemIds: [iid])
                        if autoAdvance && triage != .reject && stagePresentation.canStepLightbox(1, from: itemIdx) {
                            stagePresentation.stepLightbox(1, from: itemIdx)
                        }
                    }
                }
                .help(triage == .reject ? "取消淘汰 (X)" : "标记为淘汰 (X)")
                .accessibilityLabel(triage == .reject ? "取消淘汰" : "标记为淘汰")

                TroveGlassIconButton(
                    systemImage: inShelf ? "tray.full.fill" : "tray.and.arrow.down",
                    size: 28,
                    iconSize: 13,
                    isCircular: true,
                    isActive: inShelf,
                    darkStage: true
                ) {
                    appState.toggleShelf(itemIdx: itemIdx)
                }
                .help(inShelf ? "移出暂存架 (B)" : "加入暂存架 (B)")
                .accessibilityLabel(inShelf ? "移出暂存架" : "加入暂存架")

                TroveGlassIconButton(
                    systemImage: "tag",
                    size: 28,
                    iconSize: 13,
                    isCircular: true,
                    isActive: showQuickTagPopover,
                    isDisabled: !appState.isWritable,
                    darkStage: true
                ) {
                    showQuickTagPopover.toggle()
                }
                .help(appState.isWritable ? "快速打标签 (T)" : appState.readOnlyReasonMessage)
                .accessibilityLabel("快速打标签")
                .popover(isPresented: $showQuickTagPopover, arrowEdge: .top) {
                    quickTagPopoverBody
                }

                if !appState.writableFolders.isEmpty {
                    FolderPickerMenu(
                        folders: appState.writableFolders,
                        arrowEdge: .top,
                        isDisabled: !appState.isWritable
                    ) { f in
                        if let iid = brief?.id {
                            appState.addItems(ids: [iid], toFolder: f.id)
                            if autoAdvance && stagePresentation.canStepLightbox(1, from: itemIdx) {
                                stagePresentation.stepLightbox(1, from: itemIdx)
                            }
                        }
                    } label: {
                        LightboxCircularMenuLabel(
                            systemImage: "folder.badge.plus",
                            isActive: false,
                            isDisabled: !appState.isWritable
                        )
                    }
                    .buttonStyle(.plain)
                    .troveNoFocusRing()
                    .fixedSize()
                    .help(appState.isWritable ? (appState.isInPlaceLibrary ? "归档到虚拟合集" : "归档到文件夹") : appState.readOnlyReasonMessage)
                    .accessibilityLabel("归档当前素材")
                }

                if !knnRecs.isEmpty {
                    Button {
                        showKnnRecsPopover.toggle()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles")
                                .font(.caption2.weight(.semibold))
                            if !compact {
                                Text(TroveL10n.t("lightbox.knn.button", fallback: "推荐"))
                                    .font(.caption2.weight(.medium))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                            Text("\(knnRecs.count)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(showKnnRecsPopover ? Color.white : Color.accentColor)
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(
                            showKnnRecsPopover ? Color.accentColor : Color.accentColor.opacity(0.14),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .troveNoFocusRing()
                    .fixedSize(horizontal: true, vertical: false)
                    .help(TroveL10n.t("lightbox.knn.help", fallback: "查看智能推荐分类与标签"))
                    .accessibilityLabel(TroveL10n.f("lightbox.knn.a11y", fallback: "智能推荐分类（%d 项）", knnRecs.count))
                    .popover(isPresented: $showKnnRecsPopover, arrowEdge: .top) {
                        knnRecommendationsPopoverBody
                    }
                }

                if compact {
                    TroveGlassIconButton(
                        systemImage: autoAdvance ? "arrow.right.circle.fill" : "arrow.right.circle",
                        size: 28,
                        iconSize: 13,
                        isCircular: true,
                        isActive: autoAdvance,
                        darkStage: true
                    ) {
                        toggleAutoAdvance()
                    }
                    .help("评分、审片或归档后自动切换至下一张")
                    .accessibilityLabel("自动下一张")
                } else {
                    Button {
                        toggleAutoAdvance()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: autoAdvance ? "arrow.right.circle.fill" : "arrow.right.circle")
                                .font(.caption2.weight(.semibold))
                            Text(TroveL10n.t("lightbox.triage.auto_advance", fallback: "自动下一张"))
                                .font(.caption2.weight(autoAdvance ? .semibold : .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(autoAdvance ? Color.white : Color.secondary)
                        .padding(.horizontal, 10)
                        .frame(height: 26)
                        .background(
                            autoAdvance ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .troveNoFocusRing()
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.leading, 2)
                    .help("评分、审片或归档后自动切换至下一张")
                    .accessibilityLabel("自动下一张")
                }
            }

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            let currentStar = brief?.star ?? 0
            HStack(spacing: 2) {
                ForEach(1...5, id: \.self) { n in
                    Button {
                        let nextStar = currentStar == n ? 0 : n
                        if let iid = brief?.id {
                            appState.updateItems(ids: [iid], spec: ["star": nextStar])
                        } else {
                            appState.updateSelectedItems(spec: ["star": nextStar])
                        }
                        if autoAdvance && currentStar != n && stagePresentation.canStepLightbox(1, from: itemIdx) {
                            stagePresentation.stepLightbox(1, from: itemIdx)
                        }
                    } label: {
                        Image(systemName: n <= currentStar ? "star.fill" : "star")
                            .font(.caption)
                            .foregroundStyle(n <= currentStar ? Color.yellow : Color.secondary.opacity(0.55))
                            .frame(width: 20, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .troveNoFocusRing()
                    .disabled(!appState.isWritable)
                    .help(appState.isWritable ? "\(n) 星评分 (\(n))" : appState.readOnlyReasonMessage)
                    .accessibilityLabel("\(n) 星评分")
                }
            }
            .opacity(appState.isWritable ? 1.0 : 0.4)

            if showTags, let tags = brief?.tags, !tags.isEmpty {
                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
                Button {
                    if appState.isWritable {
                        showQuickTagPopover = true
                    }
                } label: {
                    Text(tags.prefix(5).map { "#\($0)" }.joined(separator: " "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 148, alignment: .leading)
                }
                .buttonStyle(.plain)
                .troveNoFocusRing()
                .disabled(!appState.isWritable)
                .help(tags.map { "#\($0)" }.joined(separator: " "))
            }
        }
        .padding(.horizontal, 12)
    }

    private func toggleAutoAdvance() {
        let next = !autoAdvance
        autoAdvance = next
        UserDefaults.standard.set(next, forKey: "trove.v07.lightboxAutoAdvance")
    }

    private var quickTagPopoverBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(TroveL10n.t("lightbox.tag.title", fallback: "添加标签"))
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TroveGlassTextField(
                placeholder: TroveL10n.t("lightbox.tag.placeholder", fallback: "输入标签（逗号分隔）"),
                text: $quickTagDraft,
                leadingIcon: "number",
                font: .callout,
                showsClearButton: true,
                autoFocusOnAppear: true,
                paddingH: 8,
                paddingV: 5,
                onSubmit: { commitQuickTag() }
            )
            TagAutocompleteSuggestionBar(
                query: quickTagDraft,
                allTags: appState.tags,
                excludedTags: Set(brief?.tags ?? [])
            ) { picked in
                var parts = quickTagDraft.split(whereSeparator: { $0 == "," || $0 == "，" }).map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
                if !parts.isEmpty && !quickTagDraft.hasSuffix(",") && !quickTagDraft.hasSuffix("，") {
                    parts.removeLast()
                }
                parts.append(picked)
                quickTagDraft = parts.joined(separator: ", ") + ", "
            }
            HStack(spacing: 8) {
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                    showQuickTagPopover = false
                }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)

                TroveGlassPillButton(
                    title: TroveL10n.t("common.apply", fallback: "应用"),
                    style: .accent,
                    isDisabled: quickTagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    compact: true
                ) {
                    commitQuickTag()
                }
            }
        }
        .padding(12)
        .frame(width: 280)
        .troveGlassPanel(edge: .floating)
    }

    private var knnRecommendationsPopoverBody: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Label(TroveL10n.t("lightbox.knn.popover_title", fallback: "智能推荐分类"), systemImage: "sparkles")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                if knnRecs.count > 1 && appState.isWritable {
                    Button(TroveL10n.t("lightbox.knn.apply_all", fallback: "全部应用")) {
                        applyAllKnnRecommendations()
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                }
            }

            FlowLayout(spacing: 6, lineSpacing: 6) {
                ForEach(knnRecs.prefix(8)) { rec in
                    Button {
                        applyKnnRecommendation(rec)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: rec.kind == "folder" ? "folder.badge.plus" : "plus.circle")
                                .font(.caption2)
                            Text(rec.label)
                                .font(.caption.weight(.medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(appState.isWritable ? Color.primary : Color.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .troveNoFocusRing()
                    .disabled(!appState.isWritable)
                    .help(appState.isWritable ? TroveL10n.t("lightbox.knn.apply_help", fallback: "点按应用推荐分类") : appState.readOnlyReasonMessage)
                }
            }

            if !appState.isWritable {
                Text(appState.readOnlyReasonMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Spacer()
                Button(TroveL10n.t("common.close", fallback: "关闭"), role: .cancel) {
                    showKnnRecsPopover = false
                }
                .controlSize(.small)
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(12)
        .frame(minWidth: 240, idealWidth: 280, maxWidth: 340)
        .troveGlassPanel(edge: .floating)
    }

    @MainActor
    private func applyKnnRecommendation(_ rec: KNNRecommendation) {
        guard let iid = brief?.id else { return }
        if rec.kind == "folder" {
            appState.addItems(ids: [iid], toFolder: rec.value)
        } else {
            appState.appendTags([rec.value], toItemIds: [iid])
        }
        knnRecs.removeAll { $0.id == rec.id }
        if knnRecs.isEmpty {
            showKnnRecsPopover = false
        }
    }

    @MainActor
    private func applyAllKnnRecommendations() {
        guard let iid = brief?.id, !knnRecs.isEmpty else { return }
        let items = Array(knnRecs.prefix(8))
        var tagsToAdd: [String] = []
        for rec in items {
            if rec.kind == "folder" {
                appState.addItems(ids: [iid], toFolder: rec.value)
            } else {
                tagsToAdd.append(rec.value)
            }
        }
        if !tagsToAdd.isEmpty {
            appState.appendTags(tagsToAdd, toItemIds: [iid])
        }
        let appliedIds = Set(items.map(\.id))
        knnRecs.removeAll { appliedIds.contains($0.id) }
        if knnRecs.isEmpty {
            showKnnRecsPopover = false
        }
    }

    // MARK: - Collapsible Filmstrip

    @MainActor
    private func rebuildFilmstripWindow() {
        guard showFilmstrip, let lib = appState.libHandle, let qh = appState.queryHandle, qh.total > 0 else {
            if !filmstripEntries.isEmpty { filmstripEntries = [] }
            return
        }
        let curPos = qh.pos(for: itemIdx) ?? 0
        let lo = max(0, curPos - 30)
        let hi = min(qh.total - 1, curPos + 30)
        var out: [LightboxFilmstripEntry] = []
        out.reserveCapacity(hi - lo + 1)
        for p in lo...hi {
            if let idx = qh.itemIdx(at: p) {
                let iid = lib.itemId(itemIdx: idx) ?? "idx_\(idx)"
                let path = lib.thumbPath(itemIdx: idx) ?? lib.originalPath(itemIdx: idx)
                out.append(LightboxFilmstripEntry(idx: idx, itemId: iid, path: path))
            }
        }
        if filmstripEntries != out {
            filmstripEntries = out
        }
    }

    @ViewBuilder
    private var lightboxFilmstrip: some View {
        let entries = filmstripEntries
        if entries.count > 1 {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 4) {
                        ForEach(entries) { entry in
                            let isCurrent = entry.idx == itemIdx
                            Button {
                                if entry.idx != itemIdx {
                                    stopHighlightReelIfActive()
                                }
                                stagePresentation.navigateLightbox(to: entry.idx)
                            } label: {
                                LightboxFilmstripThumbCell(
                                    itemId: entry.itemId,
                                    path: entry.path,
                                    isCurrent: isCurrent,
                                    deferUncachedDecode: !isPrimaryPresented,
                                    colorSchemeContrast: colorSchemeContrast
                                )
                            }
                            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                            .troveNoFocusRing()
                            .id(entry.idx)
                            .accessibilityLabel(isCurrent ? "当前胶片项" : "跳转至该素材")
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                }
                .frame(height: 56)
                .frame(maxWidth: 760)
                .troveDarkStageGlassCard(cornerRadius: 12, interactive: false)
                .onAppear {
                    proxy.scrollTo(itemIdx, anchor: .center)
                }
                .troveOnChange(of: itemIdx) { _, next in
                    troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .easeOut(duration: 0.16)) {
                        proxy.scrollTo(next, anchor: .center)
                    }
                }
            }
        }
    }

    // MARK: - 1:1 Original Pixel & Fit Mode Actions

    @MainActor
    private func rotateClockwiseAndPersist() {
        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.22)) {
            rotationDegrees += 90
            metalStageController.rotationDegrees = rotationDegrees
            if let iid = brief?.id {
                appState.setRotationQuarters(Int((rotationDegrees / 90.0).rounded()), for: iid)
            }
            if mediaKind == .staticImage {
                if metalStageController.isOneToOneMode {
                    metalStageController.zoomToOneToOne()
                }
            } else if isOneToOneMode {
                let nextMetrics = MediaImageDecoder.computeLightboxScaleMetrics(
                    imagePixelSize: resolvedPixelSize,
                    viewportSize: viewportSize,
                    backingScaleFactor: effectiveBackingScale,
                    rotationDegrees: rotationDegrees
                )
                zoomScale = nextMetrics.oneToOneZoomScale
                baseZoomScale = nextMetrics.oneToOneZoomScale
                panOffset = .zero
                dragStartOffset = .zero
            }
        }
    }

    @MainActor
    private func setFitMode() {
        if mediaKind == .staticImage {
            metalStageController.zoomToFit()
            return
        }
        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.24)) {
            isOneToOneMode = false
            zoomScale = 1.0
            baseZoomScale = 1.0
            panOffset = .zero
            dragStartOffset = .zero
        }
    }

    @MainActor
    private func setOneToOneMode(anchorInViewport: CGPoint? = nil) {
        if mediaKind == .staticImage {
            metalStageController.zoomToOneToOne(anchorInView: anchorInViewport)
            return
        }
        let metrics = currentScaleMetrics
        let targetScale = metrics.oneToOneZoomScale
        var targetPan: CGSize = .zero
        if let pt = anchorInViewport, viewportSize.width > 10, viewportSize.height > 10 {
            // Keep pixel at `pt` stationary when scaling from 1.0 -> targetScale (exact < 1px error)
            let dx = pt.x - viewportSize.width * 0.5
            let dy = pt.y - viewportSize.height * 0.5
            let visW = max(1, metrics.fittedPointSize.width * targetScale)
            let visH = max(1, metrics.fittedPointSize.height * targetScale)
            let maxX = max(24.0, (visW - viewportSize.width) * 0.5 + 48.0)
            let maxY = max(24.0, (visH - viewportSize.height) * 0.5 + 48.0)
            targetPan = CGSize(
                width: min(maxX, max(-maxX, -dx * (targetScale - 1.0))),
                height: min(maxY, max(-maxY, -dy * (targetScale - 1.0)))
            )
        }
        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.24)) {
            isOneToOneMode = true
            zoomScale = targetScale
            baseZoomScale = targetScale
            panOffset = targetPan
            dragStartOffset = targetPan
        }
    }

    @MainActor
    private func toggleOneToOneMode(anchorInViewport: CGPoint? = nil) {
        guard supportsZoomAndRotate else { return }
        if mediaKind == .staticImage {
            metalStageController.toggleOneToOne(anchorInView: anchorInViewport)
            return
        }
        if isOneToOneMode || abs(zoomScale - 1.0) > 0.02 {
            setFitMode()
        } else {
            setOneToOneMode(anchorInViewport: anchorInViewport)
        }
    }

    // MARK: - Command & Space Shortcuts Monitor (⌘1 = 1:1, ⌘0 = Fit, Space, ⌥Space)

    @MainActor
    private func handleLightboxSpaceKey() -> Bool {
        if ClipboardService.isTextInputFirstResponder()
            || !appState.pendingInPlaceDeleteItems.isEmpty
            || appState.activeBatchSheet != nil
            || showQuickTagPopover
            || showKnnRecsPopover
            || editingFaceOverlay != nil
        {
            return false
        }
        if stageKind == .lutGradeStage {
            // Yield Space to LUTGradeStageView's hold-to-bypass monitor so it never closes Lightbox.
            return false
        }
        if stageKind == .sandboxedWebStage || stageKind == .shaderSandboxStage {
            NotificationCenter.default.post(
                name: .troveStageTogglePlayPause,
                object: nil,
                userInfo: ["itemId": stageContext?.itemId ?? ""]
            )
            return true
        }
        if stageKind == .videoMotionStage {
            let isSeqOrLive = stageContext?.compoundKind == .imageSequence
                || stageContext?.traits.contains(.imageSequence) == true
                || stageContext?.compoundKind == .livePhoto
                || stageContext?.traits.contains(.livePhoto) == true
            if isSeqOrLive {
                NotificationCenter.default.post(
                    name: .troveStageTogglePlayPause,
                    object: nil,
                    userInfo: ["itemId": stageContext?.itemId ?? ""]
                )
                return true
            }
            videoController.togglePlayPause()
            return true
        }
        if stageKind == .audioStudioStage || mediaKind == .audio {
            let targetId = (stageContext?.itemId.isEmpty == false) ? stageContext?.itemId : safeOriginalPath
            if let targetId, AmbientAudioEngine.shared.currentAssetId == targetId {
                AmbientAudioEngine.shared.togglePlayPause()
                return true
            } else if let path = safeOriginalPath, let ctx = stageContext {
                let resolvedStems = AudioStemTrack.resolve(from: ctx, primaryPath: path)
                AmbientAudioEngine.shared.play(
                    assetId: ctx.itemId.isEmpty ? path : ctx.itemId,
                    title: ctx.name,
                    path: path,
                    stems: resolvedStems
                )
                return true
            }
        }
        switch mediaKind {
        case .video:
            videoController.togglePlayPause()
            return true
        case .audio:
            AmbientAudioEngine.shared.togglePlayPause()
            return true
        case .animatedImage:
            animatedController.togglePlayPause()
            return true
        default:
            if appState.spaceOpenAction == .lightbox {
                closeLightboxAndStopReel()
                return true
            }
            return false
        }
    }

    @MainActor
    private func makeCommandZoomMonitorHandler() -> (NSEvent) -> NSEvent? {
        return { event in
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            let isSpaceKey = event.keyCode == 49 && (flags.isEmpty || flags == .option)
            let chars = event.charactersIgnoringModifiers?.lowercased()
            let isCmdZoomKey = flags == .command && (chars == "1" || chars == "0")
            let isCmdInspectorKey = flags == .command && chars == "i"
            let isCmdShiftCopyFrame = flags == [.command, .shift] && chars == "c"
            let isOptionArrowKey = flags == .option && (event.keyCode == 123 || event.keyCode == 124)
            guard isSpaceKey || isCmdZoomKey || isCmdInspectorKey || isCmdShiftCopyFrame || isOptionArrowKey else {
                return event
            }
            let handled: Bool = MainActor.assumeIsolated {
                if PrivacyVaultController.shared.isPrivacyShieldActive {
                    return false
                }
                // Strictly bind local monitor to THIS stage's host window so detached Lightbox
                // never hijacks Space / ⌘1 / ⌘0 / ⌘I / ⌥←→ from the main workspace window.
                guard let win = event.window, stagePresentation.ownsKeyEventWindow(win) else {
                    return false
                }
                // ⌘I always toggles Inspector cleanly in every stage (even when video/audio bind bare I to In-point).
                if isCmdInspectorKey {
                    troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.22)) {
                        appState.showInspector.toggle()
                    }
                    return true
                }
                // Strictly yield to text inputs (font typer, quick tag, face naming, PDF jump, inspector fields)
                if ClipboardService.isTextInputFirstResponder() {
                    return false
                }
                if !appState.pendingInPlaceDeleteItems.isEmpty || appState.activeBatchSheet != nil {
                    return false
                }
                if isCmdShiftCopyFrame {
                    guard stageKind == .videoMotionStage else { return false }
                    NotificationCenter.default.post(
                        name: .troveVideoStageAction,
                        object: nil,
                        userInfo: ["action": VideoStageShortcutAction.copyCurrentFrame.rawValue]
                    )
                    return true
                }
                if isOptionArrowKey {
                    stopHighlightReelIfActive()
                    stagePresentation.stepLightbox(event.keyCode == 123 ? -1 : 1, from: itemIdx)
                    return true
                }
                if isSpaceKey {
                    if flags == .option {
                        openSystemQuickLook()
                        return true
                    }
                    return handleLightboxSpaceKey()
                }
                guard supportsZoomAndRotate else { return false }
                if chars == "1" {
                    setOneToOneMode()
                    return true
                }
                if chars == "0" {
                    setFitMode()
                    return true
                }
                return false
            }
            return handled ? nil : event
        }
    }

    @MainActor
    private func installCommandZoomMonitor() {
        cmdKeyMonitor.attach(makeCommandZoomMonitorHandler())
    }

    @MainActor
    private func updateCommandZoomMonitorHandler() {
        cmdKeyMonitor.updateHandler(makeCommandZoomMonitorHandler())
    }

    @MainActor
    private func removeCommandZoomMonitor() {
        cmdKeyMonitor.detach()
    }

    // MARK: - Video Frame Capture & QuickLook Helpers

    @MainActor
    private func captureCurrentVideoFrame() {
        guard appState.guardWritableForLibraryMutation() else { return }
        Task { @MainActor in
            guard let captured = await videoController.captureCurrentFrame() else {
                appState.showToast(TroveL10n.t("video.capture.failed", fallback: "当前视频帧抓取失败"), severity: .warning)
                return
            }
            saveCapturedVideoFrameToLibrary(captured.cgImage, timestampSeconds: captured.timestampSeconds)
        }
    }

    @MainActor
    private func saveCapturedVideoFrameToLibrary(_ cgImage: CGImage, timestampSeconds: Double) {
        guard appState.guardWritableForLibraryMutation() else { return }
        let sourceIdx = Int(itemIdx)
        let sourceVideoId = brief?.id ?? stageContext?.itemId
        let lib = appState.libHandle
        let jdir = appState.journalDir
        Task { @MainActor in
            guard let newId = await appState.importCapturedVideoFrame(
                cgImage,
                sourceItemIdx: sourceIdx,
                timestampSeconds: timestampSeconds
            ) else { return }
            // Record `derived_from` link back to source video (strictly serialized via Rust `ffi_guard`)
            if let srcId = sourceVideoId, !srcId.isEmpty, let lib {
                Task.detached(priority: .utility) {
                    _ = lib.runAction(
                        name: "asset.link",
                        params: [
                            "src_id": newId,
                            "dst_id": srcId,
                            "link_kind": "derived_from",
                            "meta_json": ["timestampSeconds": timestampSeconds],
                        ],
                        dryRun: false,
                        journalDir: jdir
                    )
                }
            }
        }
    }

    @MainActor
    private func openSystemQuickLook() {
        guard let lib = appState.libHandle else { return }
        QuickLookPresenter.shared.toggle(owner: appState, itemIndices: [itemIdx], lib: lib)
    }

    @MainActor
    private func commitQuickTag() {
        if let iid = brief?.id {
            let ts = TroveFormat.parseTags(quickTagDraft)
            if !ts.isEmpty { appState.appendTags(ts, toItemIds: [iid]) }
        }
        quickTagDraft = ""
        showQuickTagPopover = false
    }

    @ViewBuilder
    private func navArrowButton(
        systemImage: String,
        disabled: Bool,
        label: String,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.title3.weight(.semibold))
                .foregroundStyle(disabled ? Color.secondary.opacity(0.32) : Color.primary)
                .frame(width: 40, height: 40)
                .contentShape(Circle())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .disabled(disabled)
        .accessibilityLabel(label)
        .help(helpText)
        .troveDarkStageGlassPill(interactive: !disabled)
    }

    private var canMutateLibraryStore: Bool {
        appState.activeReadOnlyReason == nil
    }

    private func syncVideoWatchTrackingContext() {
        videoController.watchTrackingLib = appState.libHandle
        videoController.watchTrackingIsReadOnly = !canMutateLibraryStore
    }

    private func stopHighlightReelIfActive() {
        if appState.highlightReel.isActive {
            appState.stopHighlightReel()
        }
    }

    private func closeLightboxAndStopReel() {
        stopHighlightReelIfActive()
        stagePresentation.closeLightbox()
    }

    private func resetTransform() {
        isOneToOneMode = false
        zoomScale = 1.0
        baseZoomScale = 1.0
        panOffset = .zero
        dragStartOffset = .zero
        rotationDegrees = 0.0
    }

    // MARK: - Loading, Cached Metadata, Deferred KNN & Neighbor GPU Preload

    @MainActor
    private func resolvedItemDetail(lib: TroveLibraryHandle, brief: ItemBrief?) -> [String: Any]? {
        if appState.primarySelectedIndex == itemIdx,
           let cached = appState.inspector.selectedDetail,
           let cachedId = cached["id"] as? String,
           !cachedId.isEmpty,
           let expectedId = brief?.id,
           cachedId == expectedId
        {
            return cached
        }
        return lib.itemDetailDict(itemIdx: itemIdx)
    }

    @MainActor
    private func refreshStageContextFromLibrary() {
        guard let lib = appState.libHandle else { return }
        let b = lib.itemBrief(itemIdx: itemIdx)
        brief = b
        let origPath = lib.originalPath(itemIdx: itemIdx)
        let thumbPath = lib.thumbPath(itemIdx: itemIdx)
        originalPath = origPath
        cachedThumbPath = thumbPath
        let isOrigDataless: Bool = {
            guard let op = origPath, !op.isEmpty else { return false }
            return appState.cloudProvider.isDataless(path: op)
        }()
        cachedIsOriginalDataless = isOrigDataless
        cachedPositionText = stagePresentation.lightboxPositionText(for: itemIdx)
        let itemFlags = lib.itemPrivacyFlags(itemIdx: itemIdx)
        cachedItemAIPrivacy = itemFlags.noAI ? Int(ItemPrivacyFlags.noAI.rawValue) : 0
        cachedFolderAIAllowed = appState.isAIIndexingAllowed(itemIdx: itemIdx)
        rebuildFilmstripWindow()

        let safeOrigPath: String? = isOrigDataless ? nil : origPath
        let ext = b?.ext ?? ""
        let fastKind = LightboxMediaKind.fastClassify(ext: ext, fallbackPath: origPath)
        let detail = resolvedItemDetail(lib: lib, brief: b)
        let apMeta = ApplePhotosItemMeta.parse(from: detail)
        applePhotosMeta = apMeta
        cachedAssetLinks = TroveLibraryHandle.parseLinks(from: detail)
        let refreshedCtx = AssetStageContext(
            itemIdx: itemIdx,
            itemId: b?.id ?? "",
            name: b?.name ?? "",
            domain: TroveLibraryHandle.parseDomain(from: detail, fallbackExt: ext),
            representation: TroveLibraryHandle.parseRepresentation(from: detail),
            traits: TroveLibraryHandle.parseTraits(from: detail),
            compoundKind: TroveLibraryHandle.parseCompoundKind(from: detail),
            members: TroveLibraryHandle.parseMembers(from: detail),
            payload: TroveLibraryHandle.parsePayload(from: detail),
            domainMeta: TroveLibraryHandle.parseDomainMeta(from: detail),
            ext: ext,
            originalPath: safeOrigPath,
            legacyMediaKind: fastKind
        )
        if stageContext != refreshedCtx {
            stageContext = refreshedCtx
            let nextStage = InspectionStageRegistry.resolve(context: refreshedCtx)
            if nextStage != stageKind && !(stageKind == .animatedRaster && nextStage == .metal2DCanvas) {
                stageKind = nextStage
            }
        }
    }

    @MainActor
    private func loadItem() {
        loadTask?.cancel()
        preloadTask?.cancel()
        knnTask?.cancel()
        knnRecs = []
        imagePixelSize = nil
        isPrimaryPresented = false
        hasLoadedCurrentItem = false
        guard let lib = appState.libHandle else { return }

        let b = lib.itemBrief(itemIdx: itemIdx)
        brief = b
        if let iid = b?.id {
            rotationDegrees = Double(appState.rotationQuarters(for: iid) * 90)
        } else {
            rotationDegrees = 0
        }
        let origPath = lib.originalPath(itemIdx: itemIdx)
        let thumbPath = lib.thumbPath(itemIdx: itemIdx)
        originalPath = origPath
        cachedThumbPath = thumbPath
        let isOrigDataless: Bool = {
            guard let op = origPath, !op.isEmpty else { return false }
            return appState.cloudProvider.isDataless(path: op)
        }()
        cachedIsOriginalDataless = isOrigDataless
        cachedPositionText = stagePresentation.lightboxPositionText(for: itemIdx)
        let itemFlags = lib.itemPrivacyFlags(itemIdx: itemIdx)
        cachedItemAIPrivacy = itemFlags.noAI ? Int(ItemPrivacyFlags.noAI.rawValue) : 0
        cachedFolderAIAllowed = appState.isAIIndexingAllowed(itemIdx: itemIdx)
        rebuildFilmstripWindow()

        if isOrigDataless, let iid = b?.id, appState.cloudSyncPolicy.autoHydrateOnLightbox {
            Task { @MainActor in
                let ok = await appState.hydrateItem(id: iid)
                if ok && brief?.id == iid {
                    metalStageController.reloadPrimaryAfterHydration()
                    loadItem()
                }
            }
        }
        let safeOrigPath: String? = isOrigDataless ? nil : origPath

        let ext = b?.ext ?? ""
        let normExt = AssetTaxonomy.normalizeExt(ext)
        let fastKind = LightboxMediaKind.fastClassify(ext: ext, fallbackPath: origPath)
        let detail = resolvedItemDetail(lib: lib, brief: b)
        let apMeta = ApplePhotosItemMeta.parse(from: detail)
        applePhotosMeta = apMeta
        cachedAssetLinks = TroveLibraryHandle.parseLinks(from: detail)
        applePhotosVersion = .edited
        metalStageController.applePhotosVersion = .edited
        videoController.applePhotosVersion = .edited
        let ctx = AssetStageContext(
            itemIdx: itemIdx,
            itemId: b?.id ?? "",
            name: b?.name ?? "",
            domain: TroveLibraryHandle.parseDomain(from: detail, fallbackExt: ext),
            representation: TroveLibraryHandle.parseRepresentation(from: detail),
            traits: TroveLibraryHandle.parseTraits(from: detail),
            compoundKind: TroveLibraryHandle.parseCompoundKind(from: detail),
            members: TroveLibraryHandle.parseMembers(from: detail),
            payload: TroveLibraryHandle.parsePayload(from: detail),
            domainMeta: TroveLibraryHandle.parseDomainMeta(from: detail),
            ext: ext,
            originalPath: safeOrigPath,
            legacyMediaKind: fastKind
        )
        stageContext = ctx
        let resolvedStage = InspectionStageRegistry.resolve(context: ctx)

        if cachedFolderAIAllowed {
            scheduleDeferredKnnRecommendations(
                targetIdx: itemIdx,
                ownFolders: Set(detail?["folders"] as? [String] ?? b?.folders ?? []),
                ownTags: Set((detail?["tags"] as? [String] ?? b?.tags ?? []).map { $0.lowercased() }),
                lib: lib
            )
        }

        // Teardown inactive media controllers & prevent audio/video overlap
        if fastKind != .video && resolvedStage != .videoMotionStage { videoController.teardown() }
        if (fastKind == .video || resolvedStage == .videoMotionStage), AmbientAudioEngine.shared.isPlaying {
            AmbientAudioEngine.shared.pause()
        }
        if fastKind != .staticImage || !LightboxMediaKind.isDisguisedAnimatedCandidateExt(ext) {
            animatedController.teardown()
        }

        // Virtual inline assets (Prompt / Code / Swatch / Easing / Bookmark) render directly without disk decode
        if ctx.payload != nil,
           (resolvedStage == .typographicPromptStage || resolvedStage == .codeSnippetStage
               || resolvedStage == .designAtomStage || resolvedStage == .archiveBrowserStage)
        {
            stageKind = resolvedStage
            mediaKind = .staticImage
            hasLoadedCurrentItem = true
            isPrimaryPresented = true
            return
        }

        // Early animated image detection: route directly to `.animatedRaster` without spinning up & tearing down Metal stage.
        // Fast 64-byte magic sniff catches both real `.webp` and fake-extension animated WebP/GIF/APNG (e.g. `.jpg` / `.jfif`).
        let detailFrameCount = (detail?["frameCount"] as? Int) ?? 0
        let isKnownAnimated: Bool = {
            if resolvedStage == .animatedRaster || ctx.traits.contains(.animated) || detailFrameCount > 1 {
                return true
            }
            if let op = safeOrigPath,
               (normExt == "gif" || normExt == "apng" || normExt == "webp"
                   || (LightboxMediaKind.isDisguisedAnimatedCandidateExt(normExt)
                       && MediaImageDecoder.sniffAnimatedContainerUTI(atPath: op) != nil))
            {
                return MediaImageDecoder.imageFrameCount(atPath: op) > 1
            }
            return false
        }()
        if fastKind == .staticImage && isKnownAnimated {
            mediaKind = .animatedImage
            stageKind = .animatedRaster
            if let bw = b?.width, let bh = b?.height, bw > 0, bh > 0 {
                imagePixelSize = CGSize(width: CGFloat(bw), height: CGFloat(bh))
            }
            hasLoadedCurrentItem = true
            isPrimaryPresented = true
            preloadStaticNeighbors(lib: lib)
            return
        }

        stageKind = resolvedStage

        // Non-2D dedicated inspection stages route immediately without 2D Metal raster decode
        if fastKind != .staticImage || (resolvedStage != .metal2DCanvas && resolvedStage != .animatedRaster) {
            mediaKind = (fastKind == .staticImage) ? resolvedStage.legacyMediaKindEquivalent : fastKind
            hasLoadedCurrentItem = true
            isPrimaryPresented = true
            syncVideoWatchTrackingContext()
            if (fastKind == .video || resolvedStage == .videoMotionStage), let iid = b?.id, !appState.libraryPath.isEmpty {
                let libKey = TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
                let sqliteBM = appState.extendedMeta.loadVideoBookmarks(lib: lib, itemId: iid)
                let legacyBM = TrovePaths.loadVideoBookmarks(forLibraryKey: libKey, itemId: iid)
                let resolvedBM: [LightboxVideoBookmark]
                if sqliteBM.isEmpty && !legacyBM.isEmpty {
                    // Auto-migrate legacy STATE_DIR bookmarks into SQLite SSoT on first open
                    resolvedBM = legacyBM
                    if canMutateLibraryStore {
                        _ = appState.extendedMeta.saveVideoBookmarks(lib: lib, itemId: iid, bookmarks: legacyBM)
                    }
                } else if !sqliteBM.isEmpty && !legacyBM.isEmpty {
                    // Preserve extended range/note/color fields from rich mirror while keeping SQLite SSoT order
                    let richById = Dictionary(uniqueKeysWithValues: legacyBM.map { ($0.id, $0) })
                    resolvedBM = sqliteBM.map { bm in
                        guard let rich = richById[bm.id] else { return bm }
                        return LightboxVideoBookmark(
                            id: bm.id,
                            timestampSeconds: bm.timestampSeconds,
                            endTimestampSeconds: bm.endTimestampSeconds ?? rich.endTimestampSeconds,
                            label: bm.label,
                            note: bm.note.isEmpty ? rich.note : bm.note,
                            color: (bm.color == "blue" && rich.color != "blue") ? rich.color : bm.color
                        )
                    }
                } else {
                    resolvedBM = sqliteBM
                }
                videoController.loadBookmarks(resolvedBM)
                videoController.onBookmarksChanged = { [weak appState] updated in
                    guard let appState, appState.activeReadOnlyReason == nil else { return }
                    let saved = appState.extendedMeta.saveVideoBookmarks(lib: appState.libHandle, itemId: iid, bookmarks: updated)
                    if saved {
                        TrovePaths.saveVideoBookmarks(updated, forLibraryKey: libKey, itemId: iid)
                    }
                }
            }
            return
        }

        // Static 2D Metal Stage — single GPU decode pipeline (zero duplicate 4096px CPU decode).
        mediaKind = .staticImage
        selectedArtboardPath = nil
        svgRecolorMode = .original
        hasLoadedCurrentItem = true
        if let bw = b?.width, let bh = b?.height, bw > 0, bh > 0 {
            imagePixelSize = CGSize(width: CGFloat(bw), height: CGFloat(bh))
        }
        metalStageController.resetInspectModes(pixelArtHint: ctx.traits.contains(.pixelArt))
        syncMetalStagePreferences()

        if let stagePath = origPath ?? thumbPath {
            metalStageController.loadPrimary(
                path: stagePath,
                itemId: b?.id,
                mediaPipeline: appState.mediaPipeline,
                resetView: true
            )
            if isOrigDataless {
                isPrimaryPresented = true
            }
            if let rawPath = safeOrigPath,
               ctx.compoundKind == .rawJpgPair || metalStageController.isRAWAsset
            {
                let companion = ctx.members.first { m in
                    let role = m.role.lowercased()
                    let mExt = AssetTaxonomy.normalizeExt(m.ext)
                    guard let p = m.resolvedPath,
                          !p.isEmpty,
                          p != rawPath,
                          !ICloudPlatformService.isDataless(path: p)
                    else { return false }
                    return role.contains("jpg") || role.contains("jpeg") || role.contains("preview")
                        || role.contains("companion") || mExt == "jpg" || mExt == "jpeg" || mExt == "heic"
                }
                if let compPath = companion?.resolvedPath {
                    metalStageController.configureRAWCompanion(
                        rawPath: rawPath,
                        companionJpgPath: compPath,
                        itemId: b?.id,
                        mediaPipeline: appState.mediaPipeline
                    )
                }
            }
        } else {
            isPrimaryPresented = true
        }

        // Only check unindexed WebP / PNG / AVIF / HEICS (or fake-extension animated containers) off-main.
        if normExt != "gif" && normExt != "apng",
           LightboxMediaKind.isDisguisedAnimatedCandidateExt(ext),
           let op = safeOrigPath,
           (LightboxMediaKind.isAnimatedCandidateExt(ext) || MediaImageDecoder.sniffAnimatedContainerUTI(atPath: op) != nil)
        {
            let expectedIdx = itemIdx
            loadTask = Task.detached(priority: .utility) {
                guard MediaImageDecoder.imageFrameCount(atPath: op) > 1 else { return }
                let exactPx = MediaImageDecoder.probeOrientedPixelSize(atPath: op)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard stagePresentation.isCurrentLightboxItem(expectedIdx) else { return }
                    self.mediaKind = .animatedImage
                    self.stageKind = .animatedRaster
                    self.isPrimaryPresented = true
                    if let exactPx { self.imagePixelSize = exactPx }
                }
            }
        }
    }

    /// Defers lightweight smart recommendations behind a 500ms settle at `.utility` priority.
    /// Never fires synchronous Vision neural inference (`VNGenerateImageFeaturePrintRequest`) or
    /// full-library `lib.allItemIds()` scans during Spacebar open or arrow scrubbing.
    @MainActor
    private func scheduleDeferredKnnRecommendations(
        targetIdx: UInt32,
        ownFolders: Set<String>,
        ownTags: Set<String>,
        lib: TroveLibraryHandle
    ) {
        let folderNameMap = Dictionary(uniqueKeysWithValues: appState.flatFolders.map { ($0.id, $0.name) })
        let useSemanticIndex = appState.aiModels.isSemanticReady && appState.semanticEngine.indexedCount >= 3

        knnTask = Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard !Task.isCancelled else { return }

            let recs: [KNNRecommendation]
            if useSemanticIndex {
                recs = await appState.vision.knnRecommendations(for: targetIdx, appState: appState)
            } else {
                recs = await Task.detached(priority: .utility) {
                    let hits = lib.oklabSimilar(itemIdx: targetIdx, limit: 12)
                    guard !Task.isCancelled, !hits.isEmpty else { return [KNNRecommendation]() }
                    var folderScores: [String: Double] = [:]
                    var tagScores: [String: Double] = [:]
                    for h in hits where h.idx != targetIdx && h.idx != UInt32.max {
                        if Task.isCancelled { return [] }
                        let dist = sqrt(max(0.0, h.distSq))
                        let weight = 1.0 / (0.15 + dist)
                        guard let nb = lib.itemBrief(itemIdx: h.idx) else { continue }
                        for f in nb.folders where !ownFolders.contains(f) {
                            folderScores[f, default: 0] += weight
                        }
                        for t in nb.tags where !ownTags.contains(t.lowercased()) {
                            tagScores[t, default: 0] += weight
                        }
                    }
                    var out: [KNNRecommendation] = []
                    for (fid, sc) in folderScores.sorted(by: { $0.value > $1.value }).prefix(3) {
                        out.append(KNNRecommendation(id: "f:\(fid)", kind: "folder", value: fid, label: folderNameMap[fid] ?? fid, score: sc))
                    }
                    for (tag, sc) in tagScores.sorted(by: { $0.value > $1.value }).prefix(6) {
                        out.append(KNNRecommendation(id: "t:\(tag)", kind: "tag", value: tag, label: tag, score: sc))
                    }
                    return out
                }.value
            }

            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard stagePresentation.isCurrentLightboxItem(targetIdx) else { return }
                knnRecs = recs
            }
        }
    }

    /// Warms up to 2 neighbor static images directly into `MetalStageTextureCache` at viewport resolution
    /// after the active primary image has presented, cancelling immediately on rapid arrow navigation.
    @MainActor
    private func preloadStaticNeighbors(lib: TroveLibraryHandle) {
        preloadTask?.cancel()
        let neighbors = Array(appState.neighborItemIndices(around: itemIdx).prefix(2))
        guard !neighbors.isEmpty else { return }
        let skipCloudPreload = appState.cloudSyncPolicy.skipCloudOnlyInNeighborPreload
        let paths: [String] = neighbors.compactMap { nIdx in
            guard let nb = lib.itemBrief(itemIdx: nIdx) else { return nil }
            let orig = lib.originalPath(itemIdx: nIdx)
            if skipCloudPreload, let op = orig, appState.cloudProvider.isDataless(path: op) {
                return nil
            }
            guard LightboxMediaKind.fastClassify(ext: nb.ext, fallbackPath: orig) == .staticImage else {
                return nil
            }
            let normExt = AssetTaxonomy.normalizeExt(nb.ext)
            if normExt == "gif" || normExt == "apng" { return nil }
            guard let path = orig ?? lib.thumbPath(itemIdx: nIdx), !path.isEmpty else { return nil }
            if ICloudPlatformService.isDataless(path: path) { return nil }
            if MediaImageDecoder.sniffAnimatedContainerUTI(atPath: path) != nil { return nil }
            return path
        }
        guard !paths.isEmpty else { return }

        let vp = metalStageController.viewportSize
        let fallbackSide = max(NSScreen.main?.frame.width ?? 1440, NSScreen.main?.frame.height ?? 900) * 0.85
        let logicalMax = (vp.width > 10 && vp.height > 10) ? max(vp.width, vp.height) : fallbackSide
        let viewportMaxPx = min(4096, max(2048, Int((logicalMax * effectiveBackingScale).rounded())))
        let stage = metalStageController

        preloadTask = Task(priority: .utility) {
            try? await Task.sleep(nanoseconds: 80_000_000)
            guard !Task.isCancelled else { return }
            for path in paths {
                if Task.isCancelled { break }
                await MainActor.run {
                    stage.preloadStaticNeighbor(path: path, viewportMaxPx: viewportMaxPx)
                }
            }
        }
    }
}

// MARK: - Metal Stage HUD Reactive Controls & Unified 2D Inspect Strip (Zero-Macro Reactive Observers)

/// Isolated zoom cluster observing `MetalMediaStageController` directly so pinch/pan/1:1
/// never triggers rebuilds of root `LightboxOverlayView`, `topHUD`, `bottomTriageBar`, or `lightboxFilmstrip`.
private struct LightboxZoomControlsCluster: View {
    @ObservedObject var controller: MetalMediaStageController
    let isStaticImage: Bool
    let fallbackPixelSize: CGSize
    let animatedViewportSize: CGSize
    let rotationDegrees: Double
    let backingScale: CGFloat
    let animationsEnabled: Bool
    let reduceMotion: Bool
    @Binding var animatedZoomScale: CGFloat
    @Binding var animatedBaseZoomScale: CGFloat
    @Binding var animatedIsOneToOne: Bool
    let onToggleAnimatedOneToOne: () -> Void

    var body: some View {
        let px: CGSize = {
            if isStaticImage && controller.imagePixelSize.width > 0 && controller.imagePixelSize.height > 0 {
                return controller.imagePixelSize
            }
            return fallbackPixelSize
        }()
        let vp: CGSize = {
            if isStaticImage && controller.viewportSize.width > 0 && controller.viewportSize.height > 0 {
                return controller.viewportSize
            }
            return animatedViewportSize
        }()
        let rot = isStaticImage ? controller.rotationDegrees : rotationDegrees
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: px,
            viewportSize: vp,
            backingScaleFactor: backingScale,
            rotationDegrees: rot
        )
        let activeZoom = isStaticImage ? controller.zoomScale : animatedZoomScale
        let activeOneToOne = isStaticImage ? controller.isOneToOneMode : animatedIsOneToOne
        let actualRatio = metrics.fitToActualRatio * activeZoom
        let fitPct = max(1, Int((metrics.fitToActualRatio * 100.0).rounded()))
        let actualPct = max(1, Int((actualRatio * 100.0).rounded()))
        let showingOneToOne = activeOneToOne || (abs(actualRatio - 1.0) < 0.015 && abs(activeZoom - 1.0) > 0.015)
        let showingFit = !activeOneToOne && abs(activeZoom - 1.0) < 0.015
        let minZoom = min(0.25, max(0.08, metrics.oneToOneZoomScale * 0.5))
        let maxZoom = max(12.0, metrics.oneToOneZoomScale * 4.0)

        HStack(spacing: 4) {
            TroveGlassIconButton(
                systemImage: "minus.magnifyingglass",
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                darkStage: true
            ) {
                if isStaticImage {
                    controller.zoom(toScale: max(minZoom, controller.zoomScale / 1.25))
                } else {
                    troveWithAnimation(enabled: animationsEnabled, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                        animatedIsOneToOne = false
                        animatedZoomScale = max(minZoom, animatedZoomScale / 1.25)
                        animatedBaseZoomScale = animatedZoomScale
                    }
                }
            }
            .help(TroveL10n.t("lightbox.zoom.out", fallback: "缩小"))
            .accessibilityLabel(TroveL10n.t("lightbox.zoom.out", fallback: "缩小"))

            LightboxZoomPillButton(
                isDecoding: isStaticImage && controller.isDecodingFullRes,
                showingOneToOne: showingOneToOne,
                showingFit: showingFit,
                fitPct: fitPct,
                actualPct: actualPct,
                onToggle: {
                    if isStaticImage {
                        controller.toggleOneToOne()
                    } else {
                        onToggleAnimatedOneToOne()
                    }
                }
            )

            TroveGlassIconButton(
                systemImage: "plus.magnifyingglass",
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                darkStage: true
            ) {
                if isStaticImage {
                    controller.zoom(toScale: min(maxZoom, controller.zoomScale * 1.25))
                } else {
                    troveWithAnimation(enabled: animationsEnabled, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                        let next = min(maxZoom, animatedZoomScale * 1.25)
                        animatedZoomScale = next
                        animatedBaseZoomScale = next
                        animatedIsOneToOne = abs(next - metrics.oneToOneZoomScale) <= 0.02
                    }
                }
            }
            .help(TroveL10n.t("lightbox.zoom.in", fallback: "放大"))
            .accessibilityLabel(TroveL10n.t("lightbox.zoom.in", fallback: "放大"))
        }
    }
}

private struct LightboxStaticResolutionLabel: View {
    @ObservedObject var controller: MetalMediaStageController
    let fallbackWidth: Double?
    let fallbackHeight: Double?

    var body: some View {
        let text: String? = {
            if controller.imagePixelSize.width > 0 && controller.imagePixelSize.height > 0 {
                return "\(Int(controller.imagePixelSize.width.rounded())) × \(Int(controller.imagePixelSize.height.rounded()))"
            }
            if let w = fallbackWidth, let h = fallbackHeight, w > 0, h > 0 {
                return "\(Int(w.rounded())) × \(Int(h.rounded()))"
            }
            return nil
        }()
        if let text {
            Text(text)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
        }
    }
}

/// Filmstrip thumbnail cell with lower-priority `.utility` decoding (yielding to primary image decode)
/// and the Editorial Detached Gallery Keyline selection frame (`padding(2)` gap + concentric `r + 2` keyline).
private struct LightboxFilmstripThumbCell: View {
    let itemId: String
    let path: String?
    let isCurrent: Bool
    let deferUncachedDecode: Bool
    let colorSchemeContrast: ColorSchemeContrast

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var loadedImage: NSImage? = nil

    var body: some View {
        let isDark = (colorScheme == .dark)
        let isHighContrast = (colorSchemeContrast == .increased)
        let keylineWidth: CGFloat = isHighContrast ? 2.0 : 1.5
        let keylineColor: Color = isDark
            ? (isHighContrast ? Color.white : Color.white.opacity(0.92))
            : (isHighContrast ? Color.black : Color.black.opacity(0.84))
        let displayImage = loadedImage ?? AsyncThumbnailCache.shared.cachedImage(itemId: itemId, maxPixel: 120)

        Group {
            if let img = displayImage {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    Color.primary.opacity(0.08)
                    Image(systemName: "photo")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 44, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay {
            if !isCurrent {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.7)
            }
        }
        .padding(2)
        .overlay {
            if isCurrent {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(keylineColor, lineWidth: keylineWidth)
            }
        }
        .opacity(isCurrent ? 1.0 : 0.72)
        .task(id: "\(itemId)|\(path ?? "")|\(deferUncachedDecode ? 1 : 0)", priority: .utility) {
            if let hit = AsyncThumbnailCache.shared.cachedImage(itemId: itemId, maxPixel: 120) {
                loadedImage = hit
                return
            }
            guard let path, !path.isEmpty else {
                loadedImage = nil
                return
            }
            if deferUncachedDecode {
                try? await Task.sleep(nanoseconds: 60_000_000)
                if Task.isCancelled { return }
            }
            let img = await AsyncThumbnailCache.shared.loadThumbnail(itemId: itemId, path: path, maxPixel: 120)
            if !Task.isCancelled {
                loadedImage = img
            }
        }
    }
}

private struct LightboxZoomPillButton: View {
    let isDecoding: Bool
    let showingOneToOne: Bool
    let showingFit: Bool
    let fitPct: Int
    let actualPct: Int
    let onToggle: () -> Void

    var body: some View {
        let labelText: String = {
            if showingOneToOne {
                return TroveL10n.t("lightbox.zoom.one_to_one", fallback: "1:1 原像素")
            }
            if showingFit {
                return TroveL10n.f("lightbox.zoom.fit_fmt", fallback: "适应 %d%%", fitPct)
            }
            return "\(actualPct)%"
        }()

        Button(action: onToggle) {
            HStack(spacing: 4) {
                if isDecoding {
                    ProgressView()
                        .controlSize(.mini)
                }
                Text(labelText)
                    .font(.caption.monospacedDigit().weight(showingOneToOne ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .foregroundStyle(showingOneToOne ? Color.white : Color.primary)
            .padding(.horizontal, 10)
            .frame(minWidth: 80)
            .frame(height: 26)
            .background(
                showingOneToOne ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        showingOneToOne ? Color.white.opacity(0.24) : TroveGlassTokens.darkStageBorder,
                        lineWidth: 0.5
                    )
                    .allowsHitTesting(false)
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .fixedSize(horizontal: true, vertical: false)
        .help(
            showingOneToOne
                ? TroveL10n.t("lightbox.zoom.fit_help", fallback: "恢复适应窗口 (Z / ⌘0)")
                : TroveL10n.t("lightbox.zoom.one_to_one_help", fallback: "切换 1:1 原像素查看细节 (Z / ⌘1)")
        )
        .accessibilityLabel(labelText)
    }
}

private struct LightboxCircularMenuLabel: View, Equatable {
    let systemImage: String
    var isActive: Bool = false
    var isDisabled: Bool = false
    var activeTint: Color = .accentColor

    static func == (lhs: LightboxCircularMenuLabel, rhs: LightboxCircularMenuLabel) -> Bool {
        lhs.systemImage == rhs.systemImage
            && lhs.isActive == rhs.isActive
            && lhs.isDisabled == rhs.isDisabled
            && lhs.activeTint == rhs.activeTint
    }

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var isHovered: Bool = false

    private var useDarkStageInk: Bool {
        colorScheme == .dark
    }

    var body: some View {
        Image(systemName: systemImage)
            .font(.system(size: 12.5, weight: .medium))
            .foregroundStyle(foregroundColor)
            .frame(width: 28, height: 28)
            .background(Circle().fill(backgroundColor))
            .contentShape(Circle())
            .opacity(isDisabled ? 0.42 : 1.0)
            .onHover { hovering in
                isHovered = hovering
            }
            .troveMotion(TroveMotion.hover, value: isHovered)
    }

    private var foregroundColor: Color {
        if isActive { return activeTint }
        if useDarkStageInk { return isHovered ? Color.white : Color.white.opacity(0.82) }
        return isHovered ? Color.primary : Color.secondary
    }

    private var backgroundColor: Color {
        if isDisabled { return .clear }
        if isActive { return activeTint.opacity(isHovered ? 0.22 : 0.14) }
        if isHovered {
            return useDarkStageInk ? TroveGlassTokens.darkStageHoverFill : TroveGlassTokens.rowHoverFill
        }
        return .clear
    }
}

private struct LightboxInspectToggleButton: View {
    @ObservedObject var controller: MetalMediaStageController
    @Binding var isManuallyExpanded: Bool
    @Binding var userDismissedAuto: Bool
    let hasAutoContext: Bool

    private var isAutoContext: Bool {
        hasAutoContext || controller.isSVGAsset || controller.isRAWAsset || controller.companionPreviewPath != nil
    }

    private var isStripVisible: Bool {
        isManuallyExpanded || (isAutoContext && !userDismissedAuto)
    }

    private var hasActiveInspectModes: Bool {
        controller.channelMode != .rgb
            || controller.showHistogram
            || controller.showZebras
            || controller.showFocusPeaking
            || controller.pixelArtNearest
            || controller.tileMode3x3
            || controller.compareMode != .single
            || (controller.isRAWAsset && controller.rawDecodeMode == .linear16BitFull)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            TroveGlassIconButton(
                systemImage: "slider.horizontal.3",
                size: 28,
                iconSize: 12.5,
                isCircular: true,
                isActive: isStripVisible || hasActiveInspectModes,
                darkStage: true
            ) {
                if isStripVisible {
                    isManuallyExpanded = false
                    userDismissedAuto = true
                } else {
                    isManuallyExpanded = true
                    userDismissedAuto = false
                }
            }
            .help(TroveL10n.t("lightbox.inspect.toggle_help", fallback: "专业图像检视栏（通道 / 直方图 / 斑马纹 / 对焦峰值 / 像素 / 平铺）"))
            .accessibilityLabel(TroveL10n.t("lightbox.inspect.toggle_a11y", fallback: "显示或隐藏专业图像检视栏"))

            if hasActiveInspectModes && !isStripVisible {
                Circle()
                    .fill(Color.accentColor)
                    .frame(width: 6, height: 6)
                    .offset(x: -3, y: 3)
                    .allowsHitTesting(false)
            }
        }
    }
}

private struct LightboxHDRMicroBadge: View {
    @ObservedObject var controller: MetalMediaStageController

    var body: some View {
        if controller.isHDRAsset {
            Text("HDR")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.orange)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .background(Color.orange.opacity(0.16), in: Capsule())
        }
    }
}

private struct LightboxMetalFaceOverlayAnchor: View {
    @ObservedObject var appState: AppState
    @ObservedObject var stageController: MetalMediaStageController
    let itemId: String
    let fallbackPixelSize: CGSize
    let backingScale: CGFloat
    let rotationDegrees: Double
    let highlightedPersonId: String?
    @Binding var editingFaceOverlay: FaceOverlayInfo?
    @Binding var faceNameDraft: String

    var body: some View {
        let vp = stageController.viewportSize
        let px = (stageController.imagePixelSize.width > 0 && stageController.imagePixelSize.height > 0)
            ? stageController.imagePixelSize
            : fallbackPixelSize
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: px,
            viewportSize: vp,
            backingScaleFactor: backingScale,
            rotationDegrees: rotationDegrees
        )
        let drawW = max(1, metrics.unrotatedFittedPointSize.width * stageController.zoomScale)
        let drawH = max(1, metrics.unrotatedFittedPointSize.height * stageController.zoomScale)

        LightboxFaceOverlayLayer(
            appState: appState,
            faceEngine: appState.faceEngine,
            itemId: itemId,
            rotationDegrees: rotationDegrees,
            highlightedPersonId: highlightedPersonId,
            editingFaceOverlay: $editingFaceOverlay,
            faceNameDraft: $faceNameDraft
        )
        .frame(width: drawW, height: drawH)
        .rotationEffect(.degrees(rotationDegrees))
        .offset(stageController.panOffset)
    }
}

private struct LightboxCloudHydrationPill: View {
    @ObservedObject var appState: AppState
    @ObservedObject var hydration: ICloudHydrationManager
    @ObservedObject var metalStageController: MetalMediaStageController
    @ObservedObject var videoController: LightboxVideoController
    let itemId: String
    let onReloadAfterHydration: () -> Void

    var body: some View {
        let res = appState.cloudResidency(forItemId: itemId)
        let isDownloading = hydration.activeItemIds.contains(itemId) || res.isDownloading
        let isAwaiting = metalStageController.isAwaitingCloudHydration
            || videoController.isAwaitingCloudVideo
            || res.isCloudOnly
            || isDownloading

        if isAwaiting {
            HStack(spacing: 10) {
                if isDownloading {
                    let progress = hydration.progressByItemId[itemId] ?? res.downloadProgress ?? 0.1
                    ProgressView()
                        .controlSize(.mini)
                    Text("正在从 iCloud 下载原文件 · \(Int((progress * 100).rounded()))%")
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                        appState.cancelHydration(ids: [itemId])
                    }
                    .buttonStyle(.borderless)
                    .troveNoFocusRing()
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                } else {
                    Image(systemName: "icloud.and.arrow.down")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(res.label)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    TroveGlassPillButton(
                        title: TroveL10n.t("icloud.action.download_original", fallback: "下载原文件"),
                        style: .accent,
                        compact: true
                    ) {
                        Task { @MainActor in
                            let ok = await appState.hydrateItem(id: itemId)
                            if ok {
                                onReloadAfterHydration()
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 36)
            .troveDarkStageGlassPill(interactive: false)
        }
    }
}

// MARK: - Unified Contextual 2D Pro Inspection Strip (Content-Fitted via ViewThatFits, Zero Full-Width Bloat)

private struct Lightbox2DInspectStripHost: View {
    @ObservedObject var controller: MetalMediaStageController
    let itemId: String?
    let originalPath: String?
    let mediaPipeline: MediaDecodePipeline?
    @Binding var isManuallyExpanded: Bool
    @Binding var userDismissedAuto: Bool
    let hasAutoContext: Bool
    @Binding var svgRecolorMode: SVGRecolorMode
    @Binding var svgCustomHex: String
    @Binding var showCheckerboard: Bool
    @Binding var stageBackground: LightboxStageBackground
    let onToast: (String, ToastSeverity) -> Void

    @ViewState private var showHexPopover: Bool = false
    @ViewState private var extractedSVGPalette: [String] = []
    @ViewState private var rawEVDebounceTask: Task<Void, Never>? = nil

    private var isAutoContext: Bool {
        hasAutoContext || controller.isSVGAsset || controller.isRAWAsset || controller.companionPreviewPath != nil
    }

    private var shouldShow: Bool {
        isManuallyExpanded || (isAutoContext && !userDismissedAuto)
    }

    private var activeRecolorSwatchColor: Color? {
        guard let hex = svgRecolorMode.resolvedHexColor else { return nil }
        return TroveFormat.colorFromName(String(hex.prefix(7)))
    }

    private func applySVGRecolor(_ mode: SVGRecolorMode) {
        svgRecolorMode = mode
        controller.setSVGRecolorMode(mode)
    }

    private func scheduleRAWExposureReload(_ ev: Float) {
        controller.rawExposureEV = max(-3.0, min(3.0, ev))
        rawEVDebounceTask?.cancel()
        rawEVDebounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 120_000_000)
            if Task.isCancelled { return }
            controller.reloadPrimaryWithRAWSettings()
        }
    }

    private func refreshSVGPaletteIfNeeded() {
        guard controller.isSVGAsset,
              let path = originalPath,
              !path.isEmpty,
              !ICloudPlatformService.isDataless(path: path)
        else {
            extractedSVGPalette = []
            return
        }
        Task.detached(priority: .utility) {
            let colors = SVGOutboundExporter.extractColorPalette(fromPath: path, maxColors: 8)
            await MainActor.run {
                extractedSVGPalette = colors
            }
        }
    }

    var body: some View {
        Group {
            if shouldShow {
                ViewThatFits(in: .horizontal) {
                    stripContent
                    ScrollView(.horizontal, showsIndicators: false) {
                        stripContent
                    }
                }
                .frame(height: 36)
                .troveDarkStageGlassPill(interactive: false)
            }
        }
        .onAppear {
            refreshSVGPaletteIfNeeded()
        }
        .troveOnChange(of: originalPath) { _, _ in
            refreshSVGPaletteIfNeeded()
        }
        .troveOnChange(of: controller.isSVGAsset) { _, _ in
            refreshSVGPaletteIfNeeded()
        }
        .troveOnChange(of: svgRecolorMode) { _, next in
            controller.setSVGRecolorMode(next)
        }
        .onDisappear {
            rawEVDebounceTask?.cancel()
            rawEVDebounceTask = nil
        }
    }

    private var stripContent: some View {
        HStack(spacing: 8) {
            LightboxChannelAndScopesSectionView(controller: controller)
            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
            LightboxPixelAndTileSectionView(controller: controller)
            if controller.isRAWAsset || controller.companionPreviewPath != nil {
                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
                LightboxRawSectionView(
                    controller: controller,
                    itemId: itemId,
                    mediaPipeline: mediaPipeline,
                    onScheduleRAWExposureReload: scheduleRAWExposureReload
                )
            }
            if controller.isSVGAsset, let svgPath = originalPath, !svgPath.isEmpty {
                Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
                svgRecolorAndExportSection(svgPath: svgPath)
            }
            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)
            TroveGlassIconButton(
                systemImage: "xmark",
                size: 24,
                iconSize: 10,
                iconWeight: .semibold,
                isCircular: true,
                darkStage: true
            ) {
                isManuallyExpanded = false
                userDismissedAuto = true
            }
            .help(TroveL10n.t("lightbox.inspect.close_help", fallback: "收起专业图像检视栏"))
            .accessibilityLabel(TroveL10n.t("lightbox.inspect.close_help", fallback: "收起专业图像检视栏"))
        }
        .padding(.horizontal, 10)
    }

    private func svgRecolorAndExportSection(svgPath: String) -> some View {
        HStack(spacing: 4) {
            recolorPill(
                title: TroveL10n.t("stage.2d.svg_recolor_orig", fallback: "原色"),
                active: svgRecolorMode == .original
            ) {
                applySVGRecolor(.original)
            }
            recolorPill(
                title: TroveL10n.t("stage.2d.svg_recolor_white", fallback: "反白"),
                active: svgRecolorMode == .monochromeWhite
            ) {
                applySVGRecolor(.monochromeWhite)
            }
            recolorPill(
                title: TroveL10n.t("stage.2d.svg_recolor_black", fallback: "纯黑"),
                active: svgRecolorMode == .monochromeBlack
            ) {
                applySVGRecolor(.monochromeBlack)
            }
            Button {
                showHexPopover.toggle()
            } label: {
                let isHexActive: Bool = {
                    if case .tintHex = svgRecolorMode { return true }
                    return false
                }()
                HStack(spacing: 4) {
                    Circle()
                        .fill(activeRecolorSwatchColor ?? Color.accentColor)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.6))
                    Text(TroveL10n.t("stage.2d.svg_recolor_hex", fallback: "改色"))
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                }
                .foregroundStyle(isHexActive ? Color.white : Color.primary)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(
                    isHexActive ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                    in: Capsule()
                )
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .troveNoFocusRing()
            .popover(isPresented: $showHexPopover, arrowEdge: .top) {
                svgHexRecolorPopover
            }

            // Inline extracted SVG palette micro-swatches (click to copy hex)
            if !extractedSVGPalette.isEmpty {
                HStack(spacing: 3) {
                    ForEach(extractedSVGPalette.prefix(5), id: \.self) { hex in
                        Button {
                            TrovePasteboard.copy(hex)
                            onToast(TroveL10n.f("stage.2d.svg_hex_copied", fallback: "已复制色值 %@", hex), .info)
                        } label: {
                            Circle()
                                .fill(TroveFormat.colorFromName(hex) ?? Color.gray)
                                .frame(width: 11, height: 11)
                                .overlay(Circle().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.6))
                        }
                        .buttonStyle(.plain)
                        .help(TroveL10n.f("stage.2d.svg_copy_hex_help", fallback: "点击复制 %@", hex))
                    }
                }
                .padding(.horizontal, 5)
                .frame(height: 22)
                .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
            }

            // 1-Click SVG Backdrop Verification Toggle (Light / Dark / Checkerboard)
            svgBackdropTogglePills

            Divider().frame(height: 12).overlay(TroveGlassTokens.stageDivider)

            svgCopyButton(title: "SVG", path: svgPath, format: .svg)
            svgCopyButton(title: "React", path: svgPath, format: .reactJSX())
            svgCopyButton(title: "SwiftUI", path: svgPath, format: .swiftUI())
            svgCopyButton(title: "PNG", path: svgPath, format: .crispPNG(targetPixelSize: 1024))
        }
    }

    private var svgHexRecolorPopover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(TroveL10n.t("stage.2d.svg_recolor_title", fallback: "实时非破坏性改色 (HEX)"))
                .font(.caption.weight(.semibold))
            HStack(spacing: 6) {
                TroveGlassTextField(
                    placeholder: "#0A84FF",
                    text: $svgCustomHex,
                    font: .system(.caption, design: .monospaced),
                    paddingH: 8,
                    paddingV: 4,
                    accessibilityLabelText: "HEX 色值"
                )
                .frame(width: 112)
                TroveGlassPillButton(
                    title: TroveL10n.t("common.apply", fallback: "应用"),
                    style: .accent,
                    compact: true
                ) {
                    if let norm = SVGRecolorMode.normalizeHex(svgCustomHex) {
                        svgCustomHex = norm
                        applySVGRecolor(.tintHex(norm))
                        showHexPopover = false
                    }
                }
            }
            HStack(spacing: 6) {
                ForEach(["#0A84FF", "#FF3B30", "#34C759", "#FF9500", "#AF52DE", "#8E8E93"], id: \.self) { preset in
                    Button {
                        svgCustomHex = preset
                        applySVGRecolor(.tintHex(preset))
                        showHexPopover = false
                    } label: {
                        Circle()
                            .fill(TroveFormat.colorFromName(preset) ?? Color.accentColor)
                            .frame(width: 16, height: 16)
                            .overlay(Circle().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.7))
                    }
                    .buttonStyle(.plain)
                    .troveNoFocusRing()
                    .accessibilityLabel(preset)
                    .help(preset)
                }
            }
            if !extractedSVGPalette.isEmpty {
                Divider()
                VStack(alignment: .leading, spacing: 5) {
                    Text(TroveL10n.t("stage.2d.svg_palette_title", fallback: "原文件色板（点击应用 / 复制）"))
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                    HStack(spacing: 6) {
                        ForEach(extractedSVGPalette, id: \.self) { hex in
                            Button {
                                svgCustomHex = hex
                                applySVGRecolor(.tintHex(hex))
                                TrovePasteboard.copy(hex)
                                onToast(TroveL10n.f("stage.2d.svg_color_copied", fallback: "已应用并复制色值 %@", hex), .info)
                            } label: {
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(TroveFormat.colorFromName(hex) ?? Color.gray)
                                    .frame(width: 18, height: 18)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                                            .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.7)
                                    )
                            }
                            .buttonStyle(.plain)
                            .help(hex)
                        }
                    }
                }
            }
        }
        .padding(12)
    }

    private var svgBackdropTogglePills: some View {
        HStack(spacing: 2) {
            Button {
                showCheckerboard = false
                stageBackground = .lightGray
            } label: {
                Image(systemName: "sun.max.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(!showCheckerboard && stageBackground == .lightGray ? Color.white : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        !showCheckerboard && stageBackground == .lightGray ? Color.accentColor.opacity(0.88) : Color.clear,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("stage.2d.svg_bg_light", fallback: "浅色画布背景"))
            .help(TroveL10n.t("stage.2d.svg_bg_light", fallback: "浅色画布背景"))

            Button {
                showCheckerboard = false
                stageBackground = .black
            } label: {
                Image(systemName: "moon.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(!showCheckerboard && stageBackground == .black ? Color.white : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        !showCheckerboard && stageBackground == .black ? Color.accentColor.opacity(0.88) : Color.clear,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("stage.2d.svg_bg_dark", fallback: "深色画布背景"))
            .help(TroveL10n.t("stage.2d.svg_bg_dark", fallback: "深色画布背景"))

            Button {
                showCheckerboard.toggle()
            } label: {
                Image(systemName: "checkerboard.rectangle")
                    .font(.system(size: 10))
                    .foregroundStyle(showCheckerboard ? Color.white : Color.secondary)
                    .frame(width: 22, height: 22)
                    .background(
                        showCheckerboard ? Color.accentColor.opacity(0.88) : Color.clear,
                        in: Circle()
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(TroveL10n.t("stage.2d.svg_bg_checker", fallback: "透明棋盘格背景"))
            .help(TroveL10n.t("stage.2d.svg_bg_checker", fallback: "透明棋盘格背景"))
        }
        .padding(2)
        .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
    }

    @ViewBuilder
    private func recolorPill(title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.caption2.weight(active ? .semibold : .medium))
                .foregroundStyle(active ? Color.white : Color.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(active ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
    }

    @ViewBuilder
    private func svgCopyButton(title: String, path: String, format: SVGOutboundFormat) -> some View {
        Button {
            let ok = SVGOutboundExporter.copyToPasteboard(fromPath: path, format: format, recolor: svgRecolorMode)
            if ok {
                onToast(TroveL10n.f("stage.2d.svg_copied_fmt", fallback: "已复制 %@ 到剪贴板", title), .success)
            } else {
                onToast(TroveL10n.t("stage.2d.svg_copy_failed", fallback: "SVG 导出失败（文件可能已损坏或含不安全节点）"), .warning)
            }
        } label: {
            Text(title)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize(horizontal: true, vertical: false)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(TroveGlassTokens.darkStageHoverFill, in: Capsule())
                .overlay(Capsule().strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.5))
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
    }
}

private struct LightboxChannelAndScopesSectionView: View {
    @ObservedObject var controller: MetalMediaStageController

    private func compactChannelLabel(for mode: StageChannelMode) -> String {
        switch mode {
        case .rgb: return "RGB"
        case .red: return "R"
        case .green: return "G"
        case .blue: return "B"
        case .alpha: return TroveL10n.t("stage.2d.channel_alpha_short", fallback: "透明")
        case .luma: return TroveL10n.t("stage.2d.channel_luma_short", fallback: "亮度")
        }
    }

    private func channelTint(for mode: StageChannelMode) -> Color {
        switch mode {
        case .rgb: return Color.accentColor
        case .red: return .red
        case .green: return .green
        case .blue: return .blue
        case .alpha: return .purple
        case .luma: return .gray
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 2) {
                ForEach(StageChannelMode.allCases) { mode in
                    let active = (controller.channelMode == mode)
                    Button {
                        if mode == .rgb {
                            controller.channelMode = .rgb
                            controller.stageView?.syncFromController()
                        } else {
                            controller.toggleChannel(mode)
                        }
                    } label: {
                        Text(compactChannelLabel(for: mode))
                            .font(.caption2.monospaced().weight(active ? .bold : .medium))
                            .foregroundStyle(active ? Color.white : Color.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 6)
                            .frame(height: 22)
                            .background(
                                active ? channelTint(for: mode).opacity(0.88) : Color.clear,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .troveNoFocusRing()
                    .help(mode.shortcutHint.map { "\(mode.shortLabel) (\($0))" } ?? mode.shortLabel)
                    .accessibilityLabel(mode.shortLabel)
                }
            }
            .padding(2)
            .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())

            Divider().frame(height: 16).overlay(TroveGlassTokens.stageDivider)

            HStack(spacing: 2) {
                TroveGlassIconButton(
                    systemImage: "chart.bar.xaxis",
                    size: 26,
                    iconSize: 12,
                    isCircular: true,
                    isActive: controller.showHistogram,
                    darkStage: true
                ) {
                    controller.showHistogram.toggle()
                    if controller.showHistogram {
                        controller.requestHistogramUpdate()
                    }
                }
                .help(TroveL10n.t("lightbox.inspect.histogram_help", fallback: "切换实时 GPU RGB 直方图"))
                .accessibilityLabel(TroveL10n.t("lightbox.inspect.histogram_a11y", fallback: "RGB 直方图"))

                TroveGlassIconButton(
                    systemImage: "sun.max.trianglebadge.exclamationmark",
                    size: 26,
                    iconSize: 12,
                    isCircular: true,
                    isActive: controller.showZebras,
                    darkStage: true,
                    activeTint: .orange
                ) {
                    controller.showZebras.toggle()
                }
                .help(TroveL10n.t("lightbox.inspect.zebras_help", fallback: "切换高光 / 暗部溢出斑马纹"))
                .accessibilityLabel(TroveL10n.t("lightbox.inspect.zebras_a11y", fallback: "曝光溢出斑马纹"))

                TroveGlassIconButton(
                    systemImage: "camera.metering.matrix",
                    size: 26,
                    iconSize: 12,
                    isCircular: true,
                    isActive: controller.showFocusPeaking,
                    darkStage: true,
                    activeTint: .green
                ) {
                    controller.showFocusPeaking.toggle()
                }
                .help(TroveL10n.t("lightbox.inspect.peaking_help", fallback: "切换 Sobel 对焦峰值高亮"))
                .accessibilityLabel(TroveL10n.t("lightbox.inspect.peaking_a11y", fallback: "对焦峰值高亮"))
            }
        }
    }
}

private struct LightboxPixelAndTileSectionView: View {
    @ObservedObject var controller: MetalMediaStageController

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Button {
                    controller.togglePixelArtNearest()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.grid.3x3")
                            .font(.caption2)
                        Text(TroveL10n.t("stage.2d.pixel_nearest", fallback: "像素最近邻"))
                            .font(.caption2.weight(controller.pixelArtNearest ? .semibold : .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(controller.pixelArtNearest ? Color.white : Color.primary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        controller.pixelArtNearest ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .troveNoFocusRing()
                .help(TroveL10n.t("stage.2d.pixel_nearest_help", fallback: "切换最近邻无插值采样并吸附整数倍缩放"))

                if controller.pixelArtNearest {
                    Button {
                        controller.stepIntegerZoom(direction: -1)
                    } label: {
                        Image(systemName: "minus")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.primary)
                            .frame(width: 22, height: 22)
                            .background(TroveGlassTokens.darkStageHoverFill, in: Circle())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .troveNoFocusRing()
                    .accessibilityLabel(TroveL10n.t("stage.2d.pixel_zoom_out", fallback: "整数倍缩小"))
                    .help(TroveL10n.t("stage.2d.pixel_zoom_out", fallback: "整数倍缩小"))

                    Button {
                        controller.stepIntegerZoom(direction: 1)
                    } label: {
                        Image(systemName: "plus")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.primary)
                            .frame(width: 22, height: 22)
                            .background(TroveGlassTokens.darkStageHoverFill, in: Circle())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .troveNoFocusRing()
                    .accessibilityLabel(TroveL10n.t("stage.2d.pixel_zoom_in", fallback: "整数倍放大"))
                    .help(TroveL10n.t("stage.2d.pixel_zoom_in", fallback: "整数倍放大"))
                }
            }

            HStack(spacing: 4) {
                Button {
                    controller.toggleTileMode3x3()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "squareshape.split.3x3")
                            .font(.caption2)
                        Text(TroveL10n.t("stage.2d.tile_3x3_short", fallback: "3×3 平铺"))
                            .font(.caption2.weight(controller.tileMode3x3 ? .semibold : .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(controller.tileMode3x3 ? Color.white : Color.primary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        controller.tileMode3x3 ? Color.teal.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .troveNoFocusRing()
                .help(TroveL10n.t("stage.2d.tile_3x3_help", fallback: "3×3 无缝纹理平铺预览，拖动画布可实时平移接缝"))

                if controller.tileMode3x3 {
                    Button {
                        controller.showTileSeamCrosshair.toggle()
                        controller.stageView?.syncFromController()
                    } label: {
                        Text(TroveL10n.t("stage.2d.seam_guides", fallback: "接缝线"))
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(controller.showTileSeamCrosshair ? Color.primary : Color.secondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                            .padding(.horizontal, 8)
                            .frame(height: 24)
                            .background(
                                controller.showTileSeamCrosshair ? TroveGlassTokens.darkStageHoverFill : TroveGlassTokens.darkStageSurfaceFill,
                                in: Capsule()
                            )
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .troveNoFocusRing()
                }
            }
        }
    }
}

private struct LightboxRawSectionView: View {
    @ObservedObject var controller: MetalMediaStageController
    let itemId: String?
    let mediaPipeline: MediaDecodePipeline?
    let onScheduleRAWExposureReload: (Float) -> Void

    var body: some View {
        HStack(spacing: 4) {
            if controller.isRAWAsset {
                Button {
                    controller.rawDecodeMode = controller.rawDecodeMode == .embeddedPreview
                        ? .linear16BitFull
                        : .embeddedPreview
                    controller.reloadPrimaryWithRAWSettings()
                } label: {
                    let isLinear = controller.rawDecodeMode == .linear16BitFull
                    Text(isLinear ? "RAW 线性" : "RAW 预览")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isLinear ? Color.white : Color.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(
                            isLinear ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .troveNoFocusRing()
                .help(TroveL10n.t("stage.2d.raw_mode_help", fallback: "在 RAW 内嵌快速预览与 CIRAWFilter 16-bit 线性全解之间切换"))

                if controller.rawDecodeMode == .linear16BitFull {
                    HStack(spacing: 4) {
                        Text("EV")
                            .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                            .foregroundStyle(.secondary)
                        Slider(
                            value: Binding(
                                get: { Double(controller.rawExposureEV) },
                                set: { onScheduleRAWExposureReload(Float($0)) }
                            ),
                            in: -3.0...3.0,
                            step: 0.1
                        )
                        .controlSize(.mini)
                        .frame(width: 72)

                        Text(String(format: "%+.1f", controller.rawExposureEV))
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(abs(controller.rawExposureEV) > 0.05 ? Color.accentColor : Color.secondary)
                            .frame(width: 34, alignment: .trailing)
                            .onTapGesture(count: 2) {
                                onScheduleRAWExposureReload(0.0)
                            }
                    }
                    .padding(.horizontal, 7)
                    .frame(height: 24)
                    .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    .help(TroveL10n.t("stage.2d.raw_ev_help", fallback: "调整 RAW 曝光补偿 (-3.0 至 +3.0 EV，双击数值归零)"))
                }
            }

            if controller.companionPreviewPath != nil {
                Button {
                    controller.switchRAWCompanionSource(
                        showCompanion: false,
                        itemId: itemId,
                        mediaPipeline: mediaPipeline
                    )
                } label: {
                    let isRawActive = !controller.showingCompanionPreview && controller.compareMode != .splitWipe
                    Text("RAW")
                        .font(.caption2.weight(isRawActive ? .bold : .medium))
                        .foregroundStyle(isRawActive ? Color.white : Color.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(
                            isRawActive ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .troveNoFocusRing()

                Button {
                    controller.switchRAWCompanionSource(
                        showCompanion: true,
                        itemId: itemId,
                        mediaPipeline: mediaPipeline
                    )
                } label: {
                    let isJpgActive = controller.showingCompanionPreview && controller.compareMode != .splitWipe
                    Text(TroveL10n.t("stage.2d.raw_companion_jpg", fallback: "伴生 JPG"))
                        .font(.caption2.weight(isJpgActive ? .bold : .medium))
                        .foregroundStyle(isJpgActive ? Color.white : Color.primary)
                        .lineLimit(1)
                        .fixedSize(horizontal: true, vertical: false)
                        .padding(.horizontal, 8)
                        .frame(height: 24)
                        .background(
                            isJpgActive ? Color.accentColor.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .troveNoFocusRing()

                Button {
                    controller.toggleCompanionSplitCompare(
                        itemId: itemId,
                        mediaPipeline: mediaPipeline
                    )
                } label: {
                    let isSplitActive = controller.compareMode == .splitWipe
                    HStack(spacing: 4) {
                        Image(systemName: "rectangle.lefthalf.inset.filled.arrow.left")
                            .font(.caption2)
                        Text(TroveL10n.t("stage.2d.raw_split_compare", fallback: "卷帘对照"))
                            .font(.caption2.weight(isSplitActive ? .bold : .medium))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .foregroundStyle(isSplitActive ? Color.white : Color.primary)
                    .padding(.horizontal, 8)
                    .frame(height: 24)
                    .background(
                        isSplitActive ? Color.indigo.opacity(0.88) : TroveGlassTokens.darkStageSurfaceFill,
                        in: Capsule()
                    )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .troveNoFocusRing()
            }
        }
    }
}

// MARK: - P0-3 Disk Web Bookmark (.webloc / .url) Native Preview Card

private struct LightboxWebBookmarkCardView: View {
    let title: String
    let filePath: String
    let onCopyText: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ViewState private var resolvedURLString: String? = nil
    @ViewState private var isLoading: Bool = true
    @ViewState private var parseError: String? = nil

    private var parsedURL: URL? {
        guard let raw = resolvedURLString?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else { return nil }
        return url
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "link.circle.fill")
                    .font(.system(size: 30))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title.isEmpty ? URL(fileURLWithPath: filePath).deletingPathExtension().lastPathComponent : title)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    if let host = parsedURL?.host, !host.isEmpty {
                        Text(host)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    } else {
                        Text(URL(fileURLWithPath: filePath).pathExtension.uppercased())
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }

            Divider().overlay(TroveGlassTokens.stageDivider)

            if isLoading {
                ProgressView()
                    .controlSize(.regular)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else if let raw = resolvedURLString, !raw.isEmpty {
                VStack(alignment: .leading, spacing: 12) {
                    Text(raw)
                        .font(.system(.callout, design: .monospaced))
                        .foregroundStyle(Color.accentColor)
                        .textSelection(.enabled)
                        .lineLimit(5)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            colorScheme == .dark ? Color.black.opacity(0.28) : Color.primary.opacity(0.05),
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )

                    HStack(spacing: 10) {
                        if let url = parsedURL {
                            Button {
                                NSWorkspace.shared.open(url)
                            } label: {
                                Label(TroveL10n.t("stage.action.open_link", fallback: "在浏览器打开"), systemImage: "safari")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                        }

                        Button {
                            onCopyText(raw)
                        } label: {
                            Label(TroveL10n.t("stage.bookmark.copy_url", fallback: "复制链接"), systemImage: "doc.on.doc")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)

                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: filePath)])
                        } label: {
                            Label(TroveL10n.t("video.outbound.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.regular)
                    }
                }
            } else {
                Text(parseError ?? TroveL10n.t("stage.bookmark.unreadable", fallback: "未能从书签文件中解析出有效的 HTTP/HTTPS 链接。"))
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(24)
        .frame(maxWidth: 620)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(nsColor: .windowBackgroundColor).opacity(colorScheme == .dark ? 0.92 : 0.96))
                .overlay(
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 1)
                )
        )
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.45 : 0.14), radius: 24, y: 10)
        .onAppear { loadBookmarkURL() }
        .troveOnChange(of: filePath) { _, _ in loadBookmarkURL() }
    }

    private func loadBookmarkURL() {
        let path = filePath
        isLoading = true
        parseError = nil
        resolvedURLString = nil
        Task.detached(priority: .userInitiated) {
            let parsed = Self.parseBookmarkFile(path: path)
            await MainActor.run {
                self.resolvedURLString = parsed
                self.isLoading = false
                if parsed == nil {
                    self.parseError = TroveL10n.t("stage.bookmark.unreadable", fallback: "未能从书签文件中解析出有效的 HTTP/HTTPS 链接。")
                }
            }
        }
    }

    private nonisolated static func parseBookmarkFile(path: String) -> String? {
        guard !ICloudPlatformService.isDataless(path: path),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe),
              data.count <= 256 * 1024
        else { return nil }

        // 1. macOS .webloc (XML or binary property list with `"URL"` key)
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
           let urlStr = plist["URL"] as? String
        {
            let trimmed = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { return trimmed }
        }

        // 2. Windows / cross-platform .url INI format (`URL=https://...`)
        if let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) {
            for rawLine in text.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.lowercased().hasPrefix("url=") {
                    let val = String(line.dropFirst(4)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !val.isEmpty { return val }
                }
            }
        }
        return nil
    }
}
