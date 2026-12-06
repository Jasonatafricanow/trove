import AppKit
import SwiftUI

struct CompareOverlayView: View {
    @ObservedObject var appState: AppState
    let itemIndices: [UInt32]
    var presentationMode: StagePresentationMode = .inline

    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.openWindow) private var openWindow

    @ViewState private var viewMode: CompareViewMode = .sideBySide
    @ViewState private var isSwapped: Bool = false
    @ViewState private var syncLocked: Bool = true
    @ViewState private var lockLeftSelect: Bool = false
    @ViewState private var rightCandidateOverride: UInt32? = nil
    @ViewState private var activePaneIndex: Int = 0
    @ViewState private var splitWipePosition: CGFloat = 0.5
    @ViewState private var onionOpacity: Double = 0.5
    @ViewState private var isOneToOneMode: Bool = false
    @ViewState private var isLoadingFullRes: Bool = false
    @ViewState private var stageSize: CGSize = CGSize(width: 600, height: 500)

    @ViewState private var paneZooms: [CGFloat] = [1.0, 1.0, 1.0, 1.0]
    @ViewState private var paneZoomBases: [CGFloat] = [1.0, 1.0, 1.0, 1.0]
    @ViewState private var panePans: [CGSize] = [.zero, .zero, .zero, .zero]
    @ViewState private var panePanBases: [CGSize] = [.zero, .zero, .zero, .zero]

    private static let maxCachedCompareImages = 12
    @ViewState private var loadedImages: [UInt32: NSImage] = [:]
    @ViewState private var loadedImageLRUOrder: [UInt32] = []
    @ViewState private var failedImageIds: Set<UInt32> = []
    @ViewState private var fullResLoadedIds: Set<UInt32> = []
    @ViewState private var briefs: [UInt32: ItemBrief] = [:]
    @ViewState private var exifs: [UInt32: ItemExifInfo] = [:]
    @ViewState private var aiMetas: [UInt32: ItemAIMetaInfo] = [:]
    @ViewState private var detailDicts: [UInt32: [String: Any]] = [:]
    @ViewState private var audioCardMetas: [UInt32: WallCardMeta] = [:]
    @ViewState private var forceStandardVisualCompare: Bool = false

    private enum SpecializedCompareModality: Equatable {
        case dualLUT
        case audioAB
        case fontPairing
        case dual3DModel

        var badgeTitle: String {
            switch self {
            case .dualLUT: return TroveL10n.t("compare.modality.lut", fallback: "双 LUT 分屏调色")
            case .audioAB: return TroveL10n.t("compare.modality.audio", fallback: "等响度音频 A/B")
            case .fontPairing: return TroveL10n.t("compare.modality.font", fallback: "双字体配对试排")
            case .dual3DModel: return TroveL10n.t("compare.modality.model3d", fallback: "双 3D 同步比稿")
            }
        }
    }
    private struct PendingVideoUpgradeMerge: Identifiable, Equatable {
        let id = UUID()
        let keepId: String
        let dropId: String
        let keepName: String
        let dropName: String
        let keepIsLeft: Bool
    }

    @ViewState private var openOffsetPopoverIdx: UInt32? = nil
    @ViewState private var pendingUpgradeMerge: PendingVideoUpgradeMerge? = nil
    @ViewState private var isMergingUpgrade: Bool = false
    @ViewState private var loadTask: Task<Void, Never>?
    @ViewState private var fullResTask: Task<Void, Never>?
    @StateObject private var cmdKeyMonitor = TroveLocalKeyMonitor()
    @StateObject private var hostWindowRef = StageHostWindowRef()
    @StateObject private var compareStageController = MetalMediaStageController()
    @StateObject private var videoCompare = SyncedVideoCompareController()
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

    private func resolvedExt(for idx: UInt32) -> String {
        if let b = briefs[idx] {
            let ext = AssetTaxonomy.normalizeExt(b.ext)
            if !ext.isEmpty { return ext }
        }
        if let p = appState.libHandle?.originalPath(itemIdx: idx) {
            return AssetTaxonomy.normalizeExt(URL(fileURLWithPath: p).pathExtension)
        }
        return ""
    }

    private func isVideoItem(_ idx: UInt32) -> Bool {
        AssetTaxonomy.videoExts.contains(resolvedExt(for: idx))
    }

    private var detectedSpecializedModality: SpecializedCompareModality? {
        guard viewMode != .quad,
              let l = leftIdx,
              let r = rightIdx,
              l != r
        else { return nil }
        let extL = resolvedExt(for: l)
        let extR = resolvedExt(for: r)
        guard !extL.isEmpty && !extR.isEmpty else { return nil }
        let lutExts: Set<String> = ["cube", "3dl", "look"]
        if lutExts.contains(extL) && lutExts.contains(extR) {
            return .dualLUT
        }
        if AssetTaxonomy.audioExts.contains(extL) && AssetTaxonomy.audioExts.contains(extR) {
            return .audioAB
        }
        if AssetTaxonomy.fontExts.contains(extL) && AssetTaxonomy.fontExts.contains(extR) {
            return .fontPairing
        }
        if LightboxMediaKind.isInteractiveModel3DExt(extL) && LightboxMediaKind.isInteractiveModel3DExt(extR) {
            return .dual3DModel
        }
        return nil
    }

    private var activeSpecializedModality: SpecializedCompareModality? {
        guard !forceStandardVisualCompare else { return nil }
        return detectedSpecializedModality
    }

    private var quadSlots: [UInt32] {
        var arr = effectiveIndices
        if arr.count < 4, let last = arr.last, let qh = appState.queryHandle, let pos = qh.pos(for: last) {
            var offset = 1
            while arr.count < 4 && pos + offset < qh.total {
                if let nxt = qh.itemIdx(at: pos + offset), !arr.contains(nxt) {
                    arr.append(nxt)
                }
                offset += 1
            }
        }
        return Array(arr.prefix(4))
    }

    private var visiblePaneIndices: [UInt32] {
        if viewMode == .quad { return quadSlots }
        var out: [UInt32] = []
        if let l = leftIdx { out.append(l) }
        if let r = rightIdx, r != leftIdx { out.append(r) }
        return out
    }

    private var isDualVideoCompositeActive: Bool {
        guard isDualMetalStageMode else { return false }
        let lVid = leftIdx.map(isVideoItem) ?? false
        let rVid = rightIdx.map(isVideoItem) ?? false
        return lVid || rVid
    }

    private var dualVideoUpgradePair: (left: UInt32, right: UInt32)? {
        guard viewMode != .quad,
              effectiveIndices.count == 2,
              let l = leftIdx,
              let r = rightIdx,
              l != r,
              isVideoItem(l),
              isVideoItem(r)
        else { return nil }
        return (l, r)
    }

    private func syncVideoCompareStreams() {
        guard let lib = appState.libHandle else {
            videoCompare.teardown()
            return
        }
        let specs: [VideoComparePaneSpec] = visiblePaneIndices.map { idx in
            let p = lib.originalPath(itemIdx: idx) ?? ""
            return VideoComparePaneSpec(itemIdx: idx, path: p, isVideo: isVideoItem(idx))
        }
        videoCompare.configure(panes: specs)
    }

    private var effectiveStageColorScheme: ColorScheme {
        appState.lightboxStageBackground.resolvedColorScheme(for: systemColorScheme)
    }

    private var stageBackgroundColor: Color {
        appState.lightboxStageBackground.resolvedBackdropColor(for: systemColorScheme)
    }

    private var isDualMetalStageMode: Bool {
        viewMode == .splitWipe || viewMode == .onionSkin
    }

    private func syncDualMetalStageAssets(resetView: Bool = false) {
        guard let lib = appState.libHandle else { return }
        compareStageController.hdrDisplayMode = appState.displayOptions.hdrDisplayMode
        compareStageController.backdropStyle = appState.lightboxStageBackground.resolvedMetalBackdropStyle(
            for: systemColorScheme,
            checkerboard: false
        )
        compareStageController.showLoupe = true
        compareStageController.splitPosition = Float(splitWipePosition)
        compareStageController.onionOpacity = Float(onionOpacity)
        if viewMode == .splitWipe {
            compareStageController.compareMode = .splitWipe
        } else if viewMode == .onionSkin {
            compareStageController.compareMode = .onionSkin
        } else {
            compareStageController.compareMode = .single
        }
        let resolveSafePath: (UInt32) -> String? = { idx in
            if let op = lib.originalPath(itemIdx: idx), !op.isEmpty, !ICloudPlatformService.isDataless(path: op) {
                return op
            }
            if let tp = lib.thumbPath(itemIdx: idx), !tp.isEmpty, !ICloudPlatformService.isDataless(path: tp) {
                return tp
            }
            return nil
        }
        if let l = leftIdx, let lp = resolveSafePath(l) {
            let lId = briefs[l]?.id ?? lib.itemId(itemIdx: l)
            compareStageController.loadPrimary(
                path: lp,
                itemId: lId,
                mediaPipeline: appState.mediaPipeline,
                resetView: resetView
            )
        }
        if let r = rightIdx, let rp = resolveSafePath(r) {
            let rId = briefs[r]?.id ?? lib.itemId(itemIdx: r)
            compareStageController.loadSecondary(
                path: rp,
                itemId: rId,
                mediaPipeline: appState.mediaPipeline
            )
        } else {
            compareStageController.loadSecondary(path: nil)
        }
    }

    private var effectiveIndices: [UInt32] {
        var list = itemIndices
        if let rightCand = rightCandidateOverride {
            if list.count >= 2 {
                if isSwapped {
                    list[0] = rightCand
                } else {
                    list[1] = rightCand
                }
            } else if list.count == 1 {
                list.append(rightCand)
            }
        }
        return list
    }

    private var leftIdx: UInt32? {
        let arr = effectiveIndices
        if isSwapped && arr.count > 1 { return arr[1] }
        return arr.first
    }

    private var rightIdx: UInt32? {
        let arr = effectiveIndices
        if isSwapped && arr.count > 1 { return arr[0] }
        return arr.count > 1 ? arr[1] : arr.first
    }

    private var focusedItemIdx: UInt32? {
        if viewMode == .quad {
            let slots = quadSlots
            guard !slots.isEmpty else { return leftIdx }
            let clamped = max(0, min(slots.count - 1, activePaneIndex))
            return slots[clamped]
        }
        if effectiveIndices.count < 2 { return leftIdx }
        return activePaneIndex == 0 ? leftIdx : (rightIdx ?? leftIdx)
    }

    private func zoomForPane(_ paneIndex: Int) -> CGFloat {
        let idx = syncLocked ? 0 : max(0, min(3, paneIndex))
        return paneZooms[idx]
    }

    private func zoomBaseForPane(_ paneIndex: Int) -> CGFloat {
        let idx = syncLocked ? 0 : max(0, min(3, paneIndex))
        return paneZoomBases[idx]
    }

    private func panForPane(_ paneIndex: Int) -> CGSize {
        let idx = syncLocked ? 0 : max(0, min(3, paneIndex))
        return panePans[idx]
    }

    private func panBaseForPane(_ paneIndex: Int) -> CGSize {
        let idx = syncLocked ? 0 : max(0, min(3, paneIndex))
        return panePanBases[idx]
    }

    private func setAllPaneZooms(_ value: CGFloat, updateBase: Bool = false) {
        paneZooms = [value, value, value, value]
        if updateBase {
            paneZoomBases = [value, value, value, value]
        }
    }

    private func setAllPanePans(_ value: CGSize, updateBase: Bool = false) {
        panePans = [value, value, value, value]
        if updateBase {
            panePanBases = [value, value, value, value]
        }
    }

    private var effectiveBackingScale: CGFloat {
        let winScale = hostWindowRef.window?.backingScaleFactor
            ?? NSApp?.keyWindow?.backingScaleFactor
            ?? NSScreen.main?.backingScaleFactor
            ?? displayScale
        return max(1.0, winScale > 0 ? winScale : max(1.0, displayScale))
    }

    var body: some View {
        compareKeyboardBoundRoot
            .background(
                StageHostWindowAccessor(ref: hostWindowRef) { win in
                    if case .detached(let windowId) = presentationMode {
                        WorkspaceWindowManager.shared.attachDetachedStageWindow(win, id: windowId)
                    }
                }
                .allowsHitTesting(false)
            )
            .onReceive(NotificationCenter.default.publisher(for: .trovePauseActiveVideo)) { _ in
                videoCompare.pause()
            }
            .alert(
                TroveL10n.t("compare.upgrade.confirm_title", fallback: "确认视频洗版升级？"),
                isPresented: Binding(
                    get: { pendingUpgradeMerge != nil },
                    set: { if !$0 { pendingUpgradeMerge = nil } }
                ),
                presenting: pendingUpgradeMerge
            ) { plan in
                Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                    pendingUpgradeMerge = nil
                }
                Button(TroveL10n.t("compare.upgrade.confirm_action", fallback: "确认洗版合并"), role: .destructive) {
                    executeVideoUpgradeMerge(plan)
                }
            } message: { plan in
                let dropDest = appState.libraryKind == .inPlaceFolder
                    ? TroveL10n.t("term.hidden_assets", fallback: "已隐藏")
                    : TroveL10n.t("term.trash", fallback: "废纸篓")
                Text(
                    TroveL10n.f(
                        "compare.upgrade.confirm_message",
                        fallback: "将保留「%@」并自动继承「%@」的标签、文件夹、最高评分、精选状态、笔记与视频镜头标记；被替换视频将移至%@（支持 ⌘Z 撤销）。",
                        plan.keepName,
                        plan.dropName,
                        dropDest
                    )
                )
            }
    }

    private var compareMainStageView: some View {
        ZStack {
            stageBackgroundColor.ignoresSafeArea()

            VStack(spacing: 8) {
                topBar

                if let modality = activeSpecializedModality, let l = leftIdx, let r = rightIdx {
                    specializedCompareStage(modality: modality, left: l, right: r)
                        .padding(.horizontal, 16)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Group {
                        switch viewMode {
                        case .sideBySide:
                            HStack(spacing: 12) {
                                if let l = leftIdx {
                                    comparePane(
                                        itemIdx: l,
                                        sideTitle: lockLeftSelect
                                            ? TroveL10n.t("compare.s2.pane.a_locked", fallback: "A · 主选已锁定")
                                            : TroveL10n.t("compare.s2.pane.a_left", fallback: "A · 左侧"),
                                        paneIndex: 0
                                    )
                                }
                                if let r = rightIdx {
                                    comparePane(
                                        itemIdx: r,
                                        sideTitle: lockLeftSelect
                                            ? TroveL10n.t("compare.s2.pane.b_candidate", fallback: "B · 候选")
                                            : TroveL10n.t("compare.s2.pane.b_right", fallback: "B · 右侧"),
                                        paneIndex: 1
                                    )
                                }
                            }
                        case .splitWipe:
                            splitWipeStage
                        case .onionSkin:
                            onionSkinStage
                        case .quad:
                            quadStage
                        }
                    }
                    .padding(.horizontal, 16)

                    // Synchronized Multi-Video Master Transport Bar (auto-engaged whenever videos are compared)
                    if videoCompare.isActive {
                        videoMasterTransportBar
                            .padding(.horizontal, 16)
                    }

                    // EXIF / Video Technical & AI Prompt Diff Strip (A vs B)
                    if let l = leftIdx, let r = rightIdx, l != r {
                        metadataDiffBar(left: l, right: r)
                            .padding(.horizontal, 16)
                    }
                }

                HStack(spacing: 12) {
                    if videoCompare.isActive {
                        Text(TroveL10n.t("compare.video.shortcuts", fallback: "Space 同步播放/暂停 · , / . 逐帧 · L 循环 · ⌘1–⌘4 模式 · Z 1:1 · F 适应 · S 同步 · P 精选 · X 淘汰 · 0–5 评分"))
                    } else {
                        Text(TroveL10n.t("compare.s2.shortcuts.image", fallback: "⌘1–⌘4 切换模式 · Z 真 1:1 像素 · F 适应 · S 同步 · P 精选 · X 淘汰 · 0–5 评分"))
                    }
                    if lockLeftSelect {
                        Text(TroveL10n.t("compare.s2.shortcuts.candidate_cycle", fallback: "· [ / ] 切换右侧候选"))
                            .foregroundStyle(Color.accentColor)
                    }
                }
                .font(.caption2)
                .foregroundStyle(.secondary)
                .padding(.bottom, 10)
            }
            .padding(.top, 12)
        }
        .environment(\.colorScheme, effectiveStageColorScheme)
    }

    private var compareLifecycleBoundRoot: some View {
        compareMainStageView
            .troveOnChange(of: systemColorScheme) { _, _ in
                compareStageController.backdropStyle = appState.lightboxStageBackground.resolvedMetalBackdropStyle(
                    for: systemColorScheme,
                    checkerboard: false
                )
                compareStageController.stageView?.syncFromController()
            }
            .troveOnChange(of: appState.lightboxStageBackground) { _, _ in
                compareStageController.backdropStyle = appState.lightboxStageBackground.resolvedMetalBackdropStyle(
                    for: systemColorScheme,
                    checkerboard: false
                )
                compareStageController.stageView?.syncFromController()
            }
            .focusable()
            .focused($isFocused)
            .troveFocusEffectDisabled()
            .onAppear {
                isFocused = true
                compareStageController.onMetricsChanged = { vp, _, z, pan, oneToOne in
                    if vp.width > 0 && vp.height > 0 { stageSize = vp }
                    isOneToOneMode = oneToOne
                    setAllPaneZooms(z, updateBase: true)
                    setAllPanePans(pan, updateBase: true)
                }
                if itemIndices.count >= 3 {
                    viewMode = .quad
                }
                installCompareCommandMonitor()
                refreshBriefs()
                loadAllImages(fullRes: false)
                syncDualMetalStageAssets(resetView: true)
                syncVideoCompareStreams()
            }
            .troveOnChange(of: itemIndices) { _, next in
                activePaneIndex = 0
                rightCandidateOverride = nil
                failedImageIds.removeAll()
                if next.count >= 3 && viewMode == .sideBySide {
                    viewMode = .quad
                }
                refreshBriefs()
                loadAllImages(fullRes: isOneToOneMode)
                syncDualMetalStageAssets(resetView: true)
                syncVideoCompareStreams()
            }
            .troveOnChange(of: rightCandidateOverride) { _, _ in
                refreshBriefs()
                loadAllImages(fullRes: isOneToOneMode)
                syncDualMetalStageAssets(resetView: false)
                syncVideoCompareStreams()
            }
            .troveOnChange(of: isSwapped) { _, _ in
                syncDualMetalStageAssets(resetView: false)
                syncVideoCompareStreams()
            }
            .troveOnChange(of: viewMode) { _, nextMode in
                if nextMode != .quad && activePaneIndex > 1 {
                    activePaneIndex = 0
                }
                refreshBriefs()
                loadAllImages(fullRes: isOneToOneMode)
                syncDualMetalStageAssets(resetView: false)
                syncVideoCompareStreams()
            }
            .troveOnChange(of: splitWipePosition) { _, next in
                compareStageController.splitPosition = Float(next)
            }
            .troveOnChange(of: onionOpacity) { _, next in
                compareStageController.onionOpacity = Float(next)
            }
            .troveOnChange(of: appState.displayOptions.hdrDisplayMode) { _, next in
                compareStageController.hdrDisplayMode = next
            }
            .troveOnChange(of: appState.layoutRevision) { _, _ in
                refreshBriefs()
            }
            .onDisappear {
                removeCompareCommandMonitor()
                loadTask?.cancel()
                loadTask = nil
                fullResTask?.cancel()
                fullResTask = nil
                videoCompare.teardown()
            }
    }

    private var compareKeyboardBoundRoot: some View {
        compareLifecycleBoundRoot
            .troveOnKeyPress(.escape) {
                if pendingUpgradeMerge != nil {
                    pendingUpgradeMerge = nil
                    return .handled
                }
                videoCompare.teardown()
                stagePresentation.closeCompare()
                return .handled
            }
            .troveOnKeyPress(.space) {
                guard pendingUpgradeMerge == nil else { return .ignored }
                if activeSpecializedModality == .audioAB {
                    NotificationCenter.default.post(name: .troveAudioABTogglePlay, object: nil)
                    return .handled
                }
                guard videoCompare.isActive else { return .ignored }
                videoCompare.togglePlayPause()
                return .handled
            }
            .troveOnKeyPress(.leftArrow) {
                if viewMode == .quad {
                    let count = quadSlots.count
                    if count > 0 {
                        activePaneIndex = max(0, min(count - 1, activePaneIndex) - 1)
                    }
                } else {
                    activePaneIndex = 0
                }
                return .handled
            }
            .troveOnKeyPress(.rightArrow) {
                if viewMode == .quad {
                    let count = quadSlots.count
                    if count > 0 {
                        activePaneIndex = min(count - 1, max(0, activePaneIndex) + 1)
                    }
                } else if effectiveIndices.count >= 2 {
                    activePaneIndex = 1
                }
                return .handled
            }
            .troveOnKeyPress(.upArrow) {
                if viewMode == .quad {
                    let count = quadSlots.count
                    if count > 0 {
                        let cur = max(0, min(count - 1, activePaneIndex))
                        if cur >= 2 { activePaneIndex = cur - 2 }
                    }
                    return .handled
                }
                return .ignored
            }
            .troveOnKeyPress(.downArrow) {
                if viewMode == .quad {
                    let count = quadSlots.count
                    if count > 0 {
                        let cur = max(0, min(count - 1, activePaneIndex))
                        if cur + 2 < count { activePaneIndex = cur + 2 }
                    }
                    return .handled
                }
                return .ignored
            }
            .troveOnKeyPress(.tab) {
                if activeSpecializedModality == .audioAB {
                    NotificationCenter.default.post(name: .troveAudioABToggleDeck, object: nil)
                    return .handled
                }
                if viewMode == .quad {
                    let count = max(1, quadSlots.count)
                    activePaneIndex = (activePaneIndex + 1) % count
                } else if effectiveIndices.count >= 2 {
                    activePaneIndex = (activePaneIndex == 0) ? 1 : 0
                }
                return .handled
            }
            .troveOnKeyPress(characters: CharacterSet(charactersIn: "sSwWpPxXuUzZfF012345[],.lL")) { press in
                handleCompareKeyPress(press)
            }
    }

    @MainActor
    private func installCompareCommandMonitor() {
        cmdKeyMonitor.detach()
        cmdKeyMonitor.attach { event in
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            guard flags == .command, let ch = event.charactersIgnoringModifiers else { return event }
            guard ch == "1" || ch == "2" || ch == "3" || ch == "4" else { return event }
            let handled: Bool = MainActor.assumeIsolated {
                guard !PrivacyVaultController.shared.isPrivacyShieldActive,
                      (stagePresentation.isDetached || appState.lightboxItemIdx == nil),
                      pendingUpgradeMerge == nil,
                      !appState.showQuickJump,
                      appState.activeBatchSheet == nil,
                      !ClipboardService.isTextInputFirstResponder(),
                      let win = event.window,
                      stagePresentation.ownsKeyEventWindow(win)
                else { return false }
                switch ch {
                case "1": viewMode = .sideBySide; return true
                case "2": viewMode = .splitWipe; return true
                case "3": viewMode = .onionSkin; return true
                case "4": viewMode = .quad; return true
                default: return false
                }
            }
            return handled ? nil : event
        }
    }

    @MainActor
    private func removeCompareCommandMonitor() {
        cmdKeyMonitor.detach()
    }

    private func handleCompareKeyPress(_ press: TroveKeyPressEvent) -> TroveKeyPressResult {
        guard pendingUpgradeMerge == nil else { return .ignored }
        let ch = press.characters.lowercased()
        let mods = press.modifiers.intersection([.command, .control, .option])
        if mods == .command {
            switch ch {
            case "1": viewMode = .sideBySide; return .handled
            case "2": viewMode = .splitWipe; return .handled
            case "3": viewMode = .onionSkin; return .handled
            case "4": viewMode = .quad; return .handled
            default: return .ignored
            }
        }
        guard mods.isEmpty else { return .ignored }
        if ch == "," && videoCompare.isActive {
            videoCompare.stepFrames(delta: -1)
            return .handled
        }
        if ch == "." && videoCompare.isActive {
            videoCompare.stepFrames(delta: 1)
            return .handled
        }
        if ch == "l" && videoCompare.isActive {
            videoCompare.isLooping.toggle()
            return .handled
        }
        if ch == "[" {
            stepRightCandidate(delta: -1)
            return .handled
        }
        if ch == "]" {
            stepRightCandidate(delta: 1)
            return .handled
        }
        if ch == "s" || ch == "w" {
            syncLocked.toggle()
            return .handled
        }
        if ch == "f" {
            troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, TroveMotion.selection) {
                resetTransforms()
            }
            return .handled
        }
        if ch == "z" {
            toggleTrueOneToOne()
            return .handled
        }
        guard let targetIdx = focusedItemIdx,
              let iid = briefs[targetIdx]?.id ?? appState.libHandle?.itemId(itemIdx: targetIdx)
        else { return .ignored }

        if let digit = Int(ch), (0...5).contains(digit) {
            if appState.isWritable {
                appState.updateItems(ids: [iid], spec: ["star": digit])
            } else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            }
            return .handled
        }
        switch ch {
        case "p":
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return .handled
            }
            appState.setTriage(.pick, forItemIds: [iid])
            return .handled
        case "x":
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return .handled
            }
            appState.setTriage(.reject, forItemIds: [iid])
            return .handled
        case "u":
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return .handled
            }
            appState.setTriage(.none, forItemIds: [iid])
            return .handled
        default:
            return .ignored
        }
    }

    // MARK: - Top Bar (Dark-Stage Liquid Glass)

    private var topBar: some View {
        let animOn = appState.displayOptions.enableAnimations

        return HStack(spacing: 8) {
            TroveGlassContainer(spacing: 8) {
                HStack(spacing: 6) {
                    TroveGlassIconButton(
                        systemImage: "xmark",
                        size: 26,
                        iconSize: 12,
                        iconWeight: .semibold,
                        isCircular: true,
                        darkStage: true
                    ) {
                        videoCompare.teardown()
                        stagePresentation.closeCompare()
                    }
                    .help(TroveL10n.t("compare.s2.exit.help", fallback: "退出对比 (Esc)"))
                    .accessibilityLabel(TroveL10n.t("compare.s2.exit.a11y", fallback: "退出对比视图"))

                    TroveGlassSegmentedControl(
                        options: CompareViewMode.allCases,
                        selection: $viewMode,
                        title: { $0.label },
                        symbol: { $0.sfSymbol },
                        compact: true,
                        darkStage: true,
                        animationsEnabled: animOn
                    )
                    .fixedSize()
                    .accessibilityLabel(TroveL10n.t("compare.s2.mode.a11y", fallback: "对比显示模式"))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .troveDarkStageGlassPill(interactive: false)
            }

            Spacer(minLength: 8)

            TroveGlassContainer(spacing: 8) {
                HStack(spacing: 5) {
                    // Select vs Candidate (Lock Left + Cycle Right)
                    TroveGlassPillButton(
                        title: TroveL10n.t("compare.lock_select", fallback: "锁定左主选"),
                        systemImage: lockLeftSelect ? "lock.fill" : "lock.open",
                        style: .darkStage,
                        isActive: lockLeftSelect,
                        compact: true
                    ) {
                        lockLeftSelect.toggle()
                    }
                    .help(TroveL10n.t("compare.s2.lock_select.help", fallback: "锁定左侧主选图 A，用 [ / ] 或按钮切换右侧候选图 B"))
                    .accessibilityLabel(TroveL10n.t("compare.s2.lock_select.a11y", fallback: "锁定左侧主选"))

                    if lockLeftSelect {
                        HStack(spacing: 2) {
                            TroveGlassIconButton(
                                systemImage: "chevron.left",
                                size: 24,
                                iconSize: 11,
                                isCircular: true,
                                darkStage: true
                            ) {
                                stepRightCandidate(delta: -1)
                            }
                            .help(TroveL10n.t("compare.s2.prev_candidate.help", fallback: "上一张候选图 ([)"))
                            .accessibilityLabel(TroveL10n.t("compare.s2.prev_candidate.a11y", fallback: "上一张候选图"))

                            TroveGlassIconButton(
                                systemImage: "chevron.right",
                                size: 24,
                                iconSize: 11,
                                isCircular: true,
                                darkStage: true
                            ) {
                                stepRightCandidate(delta: 1)
                            }
                            .help(TroveL10n.t("compare.s2.next_candidate.help", fallback: "下一张候选图 (])"))
                            .accessibilityLabel(TroveL10n.t("compare.s2.next_candidate.a11y", fallback: "下一张候选图"))
                        }
                    }

                    TroveGlassPillButton(
                        title: TroveL10n.t("compare.s2.sync.title", fallback: "同步"),
                        systemImage: syncLocked ? "link" : "link.badge.plus",
                        style: .darkStage,
                        isActive: syncLocked,
                        compact: true
                    ) {
                        syncLocked.toggle()
                    }
                    .help(TroveL10n.t("compare.s2.sync.help", fallback: "同步缩放与平移 (S)"))
                    .accessibilityLabel(TroveL10n.t("compare.s2.sync.a11y", fallback: "同步缩放与平移"))

                    TroveGlassIconButton(
                        systemImage: "arrow.left.arrow.right",
                        size: 26,
                        iconSize: 11.5,
                        isCircular: true,
                        isDisabled: effectiveIndices.count < 2,
                        darkStage: true
                    ) {
                        if effectiveIndices.count >= 2 {
                            isSwapped.toggle()
                        }
                    }
                    .help(TroveL10n.t("compare.s2.swap.help", fallback: "左右互换 A / B"))
                    .accessibilityLabel(TroveL10n.t("compare.s2.swap.a11y", fallback: "左右互换"))

                    Divider()
                        .frame(height: 14)
                        .overlay(TroveGlassTokens.stageDivider)

                    Button {
                        toggleTrueOneToOne()
                    } label: {
                        HStack(spacing: 4) {
                            if isLoadingFullRes {
                                ProgressView().controlSize(.mini)
                            }
                            Text(isOneToOneMode ? TroveL10n.t("compare.s2.one_to_one.active", fallback: "1:1 原像素") : "1:1")
                                .font(.system(size: 11.5, weight: isOneToOneMode ? .semibold : .medium).monospacedDigit())
                        }
                        .foregroundStyle(isOneToOneMode ? Color.white : Color.primary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(
                            isOneToOneMode ? Color.accentColor.opacity(0.84) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    isOneToOneMode ? Color.white.opacity(0.28) : TroveGlassTokens.darkStageBorder,
                                    lineWidth: 0.6
                                )
                                .allowsHitTesting(false)
                        )
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle())
                    .troveNoFocusRing()
                    .help(TroveL10n.t("compare.s2.one_to_one.help", fallback: "切换真原图 1:1 像素缩放 (Z)"))
                    .accessibilityLabel(TroveL10n.t("compare.s2.one_to_one.a11y", fallback: "切换真 1 比 1 原像素"))

                    TroveGlassPillButton(
                        title: TroveL10n.t("compare.s2.fit.title", fallback: "适应"),
                        style: .darkStage,
                        compact: true
                    ) {
                        troveWithAnimation(enabled: animOn, reduceMotion: reduceMotion, TroveMotion.selection) {
                            resetTransforms()
                        }
                    }
                    .help(TroveL10n.t("compare.s2.fit.help", fallback: "恢复适应窗口缩放 (F)"))
                    .accessibilityLabel(TroveL10n.t("compare.s2.fit.a11y", fallback: "恢复适应窗口缩放"))

                    if let detected = detectedSpecializedModality {
                        Divider()
                            .frame(height: 14)
                            .overlay(TroveGlassTokens.stageDivider)

                        TroveGlassPillButton(
                            title: forceStandardVisualCompare
                                ? detected.badgeTitle
                                : TroveL10n.t("compare.modality.visual_fallback", fallback: "常规视觉对比"),
                            systemImage: forceStandardVisualCompare ? "sparkles" : "rectangle.split.2x1",
                            style: .darkStage,
                            isActive: !forceStandardVisualCompare,
                            compact: true
                        ) {
                            forceStandardVisualCompare.toggle()
                        }
                    }

                    if let pair = dualVideoUpgradePair {
                        Divider()
                            .frame(height: 14)
                            .overlay(TroveGlassTokens.stageDivider)

                        videoUpgradeMenu(leftIdx: pair.left, rightIdx: pair.right)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .troveDarkStageGlassPill(interactive: false)
            }
        }
        .padding(.horizontal, 16)
    }

    private func videoUpgradeMenu(leftIdx: UInt32, rightIdx: UInt32) -> some View {
        Menu {
            Button {
                requestVideoUpgradeMerge(keepIdx: leftIdx, dropIdx: rightIdx, keepIsLeft: true)
            } label: {
                Label(
                    TroveL10n.t("compare.upgrade.keep_left", fallback: "保留左侧并继承右侧标签/评分/标记"),
                    systemImage: "arrow.left.to.line"
                )
            }

            Button {
                requestVideoUpgradeMerge(keepIdx: rightIdx, dropIdx: leftIdx, keepIsLeft: false)
            } label: {
                Label(
                    TroveL10n.t("compare.upgrade.keep_right", fallback: "保留右侧并继承左侧标签/评分/标记"),
                    systemImage: "arrow.right.to.line"
                )
            }
        } label: {
            HStack(spacing: 4) {
                if isMergingUpgrade {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "arrow.up.circle")
                        .font(.system(size: 11, weight: .semibold))
                }
                Text(TroveL10n.t("compare.upgrade.menu", fallback: "洗版升级"))
                    .font(.system(size: 11.5, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .bold))
                    .opacity(0.65)
            }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.6)
                    .allowsHitTesting(false)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!appState.isWritable || isMergingUpgrade)
        .opacity(appState.isWritable ? 1.0 : 0.45)
        .help(
            appState.isWritable
                ? TroveL10n.t("compare.upgrade.help", fallback: "洗版升级：保留画质更佳的一侧，并无损继承另一侧的标签、评分、笔记与镜头标记")
                : appState.readOnlyReasonMessage
        )
        .accessibilityLabel(TroveL10n.t("compare.upgrade.menu", fallback: "洗版升级"))
    }

    private func requestVideoUpgradeMerge(keepIdx: UInt32, dropIdx: UInt32, keepIsLeft: Bool) {
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard !isMergingUpgrade else { return }
        guard let keepId = briefs[keepIdx]?.id ?? appState.libHandle?.itemId(itemIdx: keepIdx),
              let dropId = briefs[dropIdx]?.id ?? appState.libHandle?.itemId(itemIdx: dropIdx),
              !keepId.isEmpty,
              !dropId.isEmpty,
              keepId != dropId
        else { return }
        let keepName = briefs[keepIdx]?.name.isEmpty == false ? briefs[keepIdx]!.name : keepId
        let dropName = briefs[dropIdx]?.name.isEmpty == false ? briefs[dropIdx]!.name : dropId
        pendingUpgradeMerge = PendingVideoUpgradeMerge(
            keepId: keepId,
            dropId: dropId,
            keepName: keepName,
            dropName: dropName,
            keepIsLeft: keepIsLeft
        )
    }

    private func executeVideoUpgradeMerge(_ plan: PendingVideoUpgradeMerge) {
        guard appState.isWritable else {
            pendingUpgradeMerge = nil
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return
        }
        guard !isMergingUpgrade else { return }
        pendingUpgradeMerge = nil
        isMergingUpgrade = true
        videoCompare.pause()
        Task { @MainActor in
            let ok = await appState.mergeDuplicateGroup(
                keepId: plan.keepId,
                dropIds: [plan.dropId],
                mergeTags: true,
                mergeFolders: true,
                mergeAnnotationsAndRating: true,
                mergeVideoBookmarks: true
            )
            isMergingUpgrade = false
            if ok {
                videoCompare.teardown()
                stagePresentation.closeCompare()
            }
        }
    }

    // MARK: - Split Wipe Stage (Unified GPU MetalMediaStageView Dual Pipeline)

    @ViewBuilder
    private var splitWipeStage: some View {
        let lIdx = leftIdx
        let rIdx = rightIdx
        GeometryReader { geo in
            let w = max(1, geo.size.width)
            let h = max(1, geo.size.height)

            ZStack {
                if isDualVideoCompositeActive {
                    DualVideoMetalCompareView(
                        outputA: lIdx.flatMap { videoCompare.videoOutput(for: $0) },
                        outputB: rIdx.flatMap { videoCompare.videoOutput(for: $0) },
                        fallbackImageA: lIdx.flatMap { loadedImages[$0] },
                        fallbackImageB: rIdx.flatMap { loadedImages[$0] },
                        rotDegA: lIdx.map { videoCompare.rotationDegrees(for: $0) } ?? 0,
                        rotDegB: rIdx.map { videoCompare.rotationDegrees(for: $0) } ?? 0,
                        isOnionSkin: false,
                        splitPosition: splitWipePosition,
                        onionOpacity: onionOpacity,
                        zoomScale: paneZooms[0],
                        panOffset: panePans[0],
                        isPlaying: videoCompare.isPlaying,
                        framePulse: videoCompare.framePulse
                    )
                    .frame(width: w, height: h)
                    .troveMagnifyGesture(onChanged: handleSharedMagnifyChanged, onEnded: handleSharedMagnifyEnded)
                    .simultaneousGesture(sharedPanGesture)
                } else {
                    MetalMediaStageView(
                        controller: compareStageController,
                        loupeThumbnail: lIdx.flatMap { loadedImages[$0] }
                    )
                    .frame(width: w, height: h)
                }

                CompareSplitDividerHandle(
                    controller: compareStageController,
                    width: w,
                    height: h,
                    splitWipePosition: $splitWipePosition
                )

                // Corner A / B labels
                VStack {
                    HStack {
                        if let lIdx {
                            Text("A · \(briefs[lIdx]?.name ?? "")")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4.5)
                                .troveDarkStageGlassPill(interactive: false)
                        }
                        Spacer()
                        if let rIdx {
                            Text("B · \(briefs[rIdx]?.name ?? "")")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4.5)
                                .troveDarkStageGlassPill(interactive: false)
                        }
                    }
                    .padding(12)
                    Spacer()
                }
                .allowsHitTesting(false)
            }
            .onAppear {
                stageSize = geo.size
                syncDualMetalStageAssets(resetView: false)
            }
            .troveOnChange(of: geo.size) { _, s in stageSize = s }
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.8)
        )
    }

    // MARK: - Onion Skin Stage (Unified GPU MetalMediaStageView Dual Pipeline)

    @ViewBuilder
    private var onionSkinStage: some View {
        let lIdx = leftIdx
        let rIdx = rightIdx
        VStack(spacing: 8) {
            GeometryReader { geo in
                Group {
                    if isDualVideoCompositeActive {
                        DualVideoMetalCompareView(
                            outputA: lIdx.flatMap { videoCompare.videoOutput(for: $0) },
                            outputB: rIdx.flatMap { videoCompare.videoOutput(for: $0) },
                            fallbackImageA: lIdx.flatMap { loadedImages[$0] },
                            fallbackImageB: rIdx.flatMap { loadedImages[$0] },
                            rotDegA: lIdx.map { videoCompare.rotationDegrees(for: $0) } ?? 0,
                            rotDegB: rIdx.map { videoCompare.rotationDegrees(for: $0) } ?? 0,
                            isOnionSkin: true,
                            splitPosition: splitWipePosition,
                            onionOpacity: onionOpacity,
                            zoomScale: paneZooms[0],
                            panOffset: panePans[0],
                            isPlaying: videoCompare.isPlaying,
                            framePulse: videoCompare.framePulse
                        )
                        .troveMagnifyGesture(onChanged: handleSharedMagnifyChanged, onEnded: handleSharedMagnifyEnded)
                        .simultaneousGesture(sharedPanGesture)
                    } else {
                        MetalMediaStageView(
                            controller: compareStageController,
                            loupeThumbnail: lIdx.flatMap { loadedImages[$0] }
                        )
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
                .onAppear {
                    stageSize = geo.size
                    syncDualMetalStageAssets(resetView: false)
                }
                .troveOnChange(of: geo.size) { _, s in stageSize = s }
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.8)
            )

            HStack(spacing: 10) {
                Text("A (100%)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                Slider(value: $onionOpacity, in: 0...1)
                    .frame(maxWidth: 320)
                    .troveNoFocusRing()
                    .accessibilityLabel(TroveL10n.t("compare.s2.onion_opacity.a11y", fallback: "洋葱皮叠透透明度"))
                    .accessibilityValue("\(Int(onionOpacity * 100))%")
                Text("B (\(Int(onionOpacity * 100))%)")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .troveDarkStageGlassPill(interactive: false)
        }
    }

    // MARK: - 4-Up Quad Stage (Synchronized Zoom & Pan)

    @ViewBuilder
    private var quadStage: some View {
        let slots = quadSlots
        let labels = ["A", "B", "C", "D"]
        let cols = [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)]

        LazyVGrid(columns: cols, spacing: 10) {
            ForEach(Array(slots.enumerated()), id: \.element) { i, idx in
                comparePane(
                    itemIdx: idx,
                    sideTitle: "\(labels[min(i, 3)]) · #\(i + 1)",
                    paneIndex: i
                )
                .frame(minHeight: 240)
            }
        }
    }

    private func handleSharedMagnifyChanged(_ magnification: CGFloat) {
        let next = min(12.0, max(0.5, paneZoomBases[0] * magnification))
        setAllPaneZooms(next, updateBase: false)
        isOneToOneMode = false
    }

    private func handleSharedMagnifyEnded(_ magnification: CGFloat) {
        setAllPaneZooms(paneZooms[0], updateBase: true)
    }

    private var sharedPanGesture: some Gesture {
        DragGesture()
            .onChanged { val in
                guard paneZooms[0] > 1.01 else { return }
                let next = CGSize(
                    width: panePanBases[0].width + val.translation.width,
                    height: panePanBases[0].height + val.translation.height
                )
                setAllPanePans(next, updateBase: false)
            }
            .onEnded { _ in
                setAllPanePans(panePans[0], updateBase: true)
            }
    }

    // MARK: - Synchronized Multi-Video Master Transport Bar

    private var videoMasterTransportBar: some View {
        VideoCompareMasterTransportBar(videoCompare: videoCompare)
    }

    private func formatCompareTime(_ seconds: Double) -> String {
        TroveViewFormatters.preciseTime(seconds)
    }

    // MARK: - EXIF / Video Technical & AI Prompt Diff Bar

    private func resolvedVideoSpec(for idx: UInt32) -> (
        duration: String,
        fps: String,
        codec: String,
        bitrate: String,
        colorHDR: String,
        audio: String
    ) {
        let live = videoCompare.paneSpecs[idx]
        let det = detailDicts[idx]
        let dm = det?["domainMeta"] as? [String: Any]
        let metaDict: [String: Any]? = {
            if let s = dm?["metaJson"] as? String, let d = s.data(using: .utf8) {
                return (try? JSONSerialization.jsonObject(with: d)) as? [String: Any]
            }
            return nil
        }()

        let durSec = (live?.durationSeconds ?? 0) > 0
            ? live!.durationSeconds
            : ((det?["durationSec"] as? NSNumber)?.doubleValue ?? (briefs[idx]?.duration ?? 0))
        let durStr = durSec > 0 ? formatCompareTime(durSec) : "—"

        let fpsVal = (live?.fps ?? 0) > 0
            ? live!.fps
            : ((det?["fps"] as? NSNumber)?.doubleValue ?? (metaDict?["fps"] as? NSNumber)?.doubleValue ?? 0)
        let fpsStr = fpsVal > 0 ? String(format: "%.2g fps", fpsVal) : "—"

        let codecVal = (live?.codec.isEmpty == false ? live!.codec : nil)
            ?? (det?["videoCodec"] as? String)
            ?? (metaDict?["videoCodec"] as? String)
        let codecStr = (codecVal?.isEmpty == false) ? codecVal! : "—"

        let brKbps = (live?.bitrateKbps ?? 0) > 0
            ? live!.bitrateKbps
            : ((det?["videoBitrateKbps"] as? NSNumber)?.intValue ?? (metaDict?["videoBitrateKbps"] as? NSNumber)?.intValue ?? 0)
        let brStr: String = {
            if brKbps >= 1000 { return String(format: "%.1f Mbps", Double(brKbps) / 1000.0) }
            if brKbps > 0 { return "\(brKbps) kbps" }
            return "—"
        }()

        let logProf = (metaDict?["logProfile"] as? String) ?? (det?["logProfile"] as? String)
        let colorStr: String = {
            if let logProf, !logProf.isEmpty { return logProf }
            if let live, !live.colorLabel.isEmpty { return live.colorLabel }
            if let cp = det?["colorProfile"] as? String, !cp.isEmpty { return cp }
            return (live?.isHDR == true) ? "HDR" : "—"
        }()

        let audioStr: String = {
            if let live {
                if !live.hasAudio { return TroveL10n.t("compare.video.silent", fallback: "静音") }
                var parts: [String] = []
                if live.audioChannels > 0 { parts.append("\(live.audioChannels)ch") }
                if live.audioSampleRate > 0 { parts.append("\(live.audioSampleRate / 1000)kHz") }
                return parts.isEmpty ? TroveL10n.t("compare.video.has_audio", fallback: "有声") : parts.joined(separator: "·")
            }
            if let hasAud = det?["hasAudio"] as? Bool {
                return hasAud ? TroveL10n.t("compare.video.has_audio", fallback: "有声") : TroveL10n.t("compare.video.silent", fallback: "静音")
            }
            return "—"
        }()

        return (durStr, fpsStr, codecStr, brStr, colorStr, audioStr)
    }

    @ViewBuilder
    private func metadataDiffBar(left: UInt32, right: UInt32) -> some View {
        let bL = briefs[left]
        let bR = briefs[right]
        let eL = exifs[left]
        let eR = exifs[right]
        let aL = aiMetas[left]
        let aR = aiMetas[right]
        let comparingVideo = isVideoItem(left) || isVideoItem(right)

        let fields: [(label: String, left: String, right: String)] = {
            var rows: [(String, String, String)] = []
            let dimL: String = {
                if let lv = videoCompare.paneSpecs[left], lv.width > 0, lv.height > 0 { return "\(lv.width)×\(lv.height)" }
                return bL.flatMap { ($0.width ?? 0) > 0 ? "\(Int($0.width!))×\(Int($0.height ?? 0))" : nil } ?? "—"
            }()
            let dimR: String = {
                if let rv = videoCompare.paneSpecs[right], rv.width > 0, rv.height > 0 { return "\(rv.width)×\(rv.height)" }
                return bR.flatMap { ($0.width ?? 0) > 0 ? "\(Int($0.width!))×\(Int($0.height ?? 0))" : nil } ?? "—"
            }()
            rows.append((TroveL10n.t("compare.diff.resolution", fallback: "分辨率"), dimL, dimR))

            if comparingVideo {
                let vL = resolvedVideoSpec(for: left)
                let vR = resolvedVideoSpec(for: right)
                rows.append((TroveL10n.t("compare.diff.duration", fallback: "时长"), vL.duration, vR.duration))
                rows.append(("FPS", vL.fps, vR.fps))
                rows.append(("Codec", vL.codec, vR.codec))
                rows.append((TroveL10n.t("compare.diff.bitrate", fallback: "码率"), vL.bitrate, vR.bitrate))
                rows.append(("HDR / Log", vL.colorHDR, vR.colorHDR))
                rows.append((TroveL10n.t("compare.diff.audio", fallback: "音频"), vL.audio, vR.audio))
            }

            let szL = bL?.size.map { TroveFormat.bytes($0) } ?? "—"
            let szR = bR?.size.map { TroveFormat.bytes($0) } ?? "—"
            rows.append((TroveL10n.t("compare.diff.size", fallback: "体积"), szL, szR))

            if !comparingVideo && (eL != nil || eR != nil) {
                rows.append((TroveL10n.t("compare.s2.diff.camera", fallback: "相机"), eL?.camera ?? "—", eR?.camera ?? "—"))
                let fL = eL?.focalLength.map { String(format: "%.0fmm", $0) } ?? "—"
                let fR = eR?.focalLength.map { String(format: "%.0fmm", $0) } ?? "—"
                rows.append((TroveL10n.t("compare.s2.diff.focal_length", fallback: "焦段"), fL, fR))
                let apL = eL?.aperture.map { String(format: "f/%.1f", $0) } ?? "—"
                let apR = eR?.aperture.map { String(format: "f/%.1f", $0) } ?? "—"
                rows.append((TroveL10n.t("compare.s2.diff.aperture", fallback: "光圈"), apL, apR))
                let isoL = eL?.iso.map { "ISO \(Int($0))" } ?? "—"
                let isoR = eR?.iso.map { "ISO \(Int($0))" } ?? "—"
                rows.append(("ISO", isoL, isoR))
            }

            if aL != nil || aR != nil {
                rows.append((TroveL10n.t("compare.diff.ai_model", fallback: "AI 模型"), aL?.modelName ?? aL?.generator ?? "—", aR?.modelName ?? aR?.generator ?? "—"))
                rows.append(("Seed", aL?.seed ?? "—", aR?.seed ?? "—"))
                if !(aL?.prompt.isEmpty ?? true) || !(aR?.prompt.isEmpty ?? true) {
                    let pL = String((aL?.prompt ?? "—").prefix(36))
                    let pR = String((aR?.prompt ?? "—").prefix(36))
                    rows.append(("Prompt", pL, pR))
                }
            }
            return rows
        }()

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(fields, id: \.label) { f in
                    let differs = f.left != f.right
                    let chipShape = RoundedRectangle(cornerRadius: 7, style: .continuous)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(f.label)
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(differs ? Color.orange : Color.secondary)
                        HStack(spacing: 4) {
                            Text("A: \(f.left)")
                            Text("vs").foregroundStyle(.tertiary)
                            Text("B: \(f.right)")
                        }
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(differs ? Color.primary : Color.secondary)
                        .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4.5)
                    .background(
                        differs ? Color.orange.opacity(0.16) : TroveGlassTokens.darkStageSurfaceFill,
                        in: chipShape
                    )
                    .overlay(
                        chipShape
                            .strokeBorder(
                                differs ? Color.orange.opacity(0.38) : TroveGlassTokens.darkStageBorder,
                                lineWidth: 0.6
                            )
                            .allowsHitTesting(false)
                    )
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 5)
        }
        .troveDarkStageGlassCard(cornerRadius: 11, interactive: false)
        .accessibilityLabel(TroveL10n.t("compare.s2.diff.bar_a11y", fallback: "EXIF 与 AI 参数对比条"))
    }

    // MARK: - Helpers & Transforms

    private func resetTransforms() {
        if isDualMetalStageMode && !isDualVideoCompositeActive {
            compareStageController.zoomToFit()
        }
        isOneToOneMode = false
        setAllPaneZooms(1.0, updateBase: true)
        setAllPanePans(.zero, updateBase: true)
    }

    private func toggleTrueOneToOne() {
        if isDualMetalStageMode && !isDualVideoCompositeActive {
            compareStageController.toggleOneToOne()
            return
        }
        if isOneToOneMode {
            troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.2)) {
                resetTransforms()
            }
            return
        }
        // Compute true 1:1 native pixel zoom ratio for the focused image or video
        let refIdx = focusedItemIdx ?? leftIdx
        let pxSize: CGSize = {
            if let idx = refIdx, let spec = videoCompare.paneSpecs[idx], spec.width > 0, spec.height > 0 {
                return CGSize(width: CGFloat(spec.width), height: CGFloat(spec.height))
            }
            if let idx = refIdx, let b = briefs[idx], let w = b.width, let h = b.height, w > 0, h > 0 {
                return CGSize(width: CGFloat(w), height: CGFloat(h))
            }
            if let idx = refIdx, let img = loadedImages[idx] {
                return MediaImageDecoder.pixelSize(of: img)
            }
            return CGSize(width: 2400, height: 1600)
        }()
        let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
            imagePixelSize: pxSize,
            viewportSize: CGSize(width: max(300, stageSize.width), height: max(240, stageSize.height)),
            backingScaleFactor: effectiveBackingScale,
            rotationDegrees: 0
        )
        let target = max(1.0, min(12.0, metrics.oneToOneZoomScale))
        troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .spring(duration: 0.22)) {
            isOneToOneMode = true
            if syncLocked || isDualVideoCompositeActive {
                setAllPaneZooms(target, updateBase: true)
            } else {
                let pIdx = max(0, min(3, activePaneIndex))
                paneZooms[pIdx] = target
                paneZoomBases[pIdx] = target
            }
        }
        upgradeAllToFullResolution()
    }

    private func stepRightCandidate(delta: Int) {
        guard let qh = appState.queryHandle, qh.total > 1 else { return }
        let curRight = rightIdx ?? leftIdx ?? 0
        guard let curPos = qh.pos(for: curRight) else { return }
        var pos = curPos + delta
        while pos >= 0 && pos < qh.total {
            if let cand = qh.itemIdx(at: pos), cand != leftIdx {
                rightCandidateOverride = cand
                return
            }
            pos += delta
        }
    }

    @ViewBuilder
    private func comparePane(itemIdx: UInt32, sideTitle: String, paneIndex: Int) -> some View {
        let clampedPane = max(0, min(3, paneIndex))
        let brief = briefs[itemIdx]
        let iid = brief?.id
        let triage = iid.map { appState.extendedMeta.triageFlag(for: $0) } ?? .none
        let paneZoom = zoomForPane(clampedPane)
        let panePan = panForPane(clampedPane)
        let paneCount = (viewMode == .quad) ? quadSlots.count : effectiveIndices.count
        let isActive = (paneCount < 2) ? (clampedPane == 0) : (activePaneIndex == clampedPane)

        VStack(spacing: 6) {
            HStack(spacing: 6) {
                Text(sideTitle)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                if isActive && paneCount >= 2 {
                    Text(TroveL10n.t("compare.s2.pane.focus_badge", fallback: "焦点"))
                        .font(.system(size: 10, weight: .semibold))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.accentColor.opacity(0.28), in: Capsule())
                        .foregroundStyle(Color.accentColor)
                }
                Text(brief?.name ?? TroveL10n.t("compare.s2.pane.untitled", fallback: "未命名"))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                if isVideoItem(itemIdx) {
                    let isSolo = videoCompare.soloAudioItemIdx == itemIdx
                    let offsetSec = videoCompare.offsetSeconds(for: itemIdx)
                    // Per-Pane Offset Nudge Popover (-1f / +1f / -0.1s / +0.1s / Set Sync Point Here)
                    Button {
                        openOffsetPopoverIdx = (openOffsetPopoverIdx == itemIdx) ? nil : itemIdx
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "clock.arrow.2.circlepath")
                                .font(.system(size: 10, weight: .semibold))
                            Text(abs(offsetSec) > 0.001 ? String(format: "%+.2fs", offsetSec) : TroveL10n.t("compare.video.offset_btn", fallback: "偏移"))
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                        }
                        .foregroundStyle(abs(offsetSec) > 0.001 ? Color.orange : Color.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(
                            abs(offsetSec) > 0.001 ? Color.orange.opacity(0.18) : Color.white.opacity(0.08),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .help(TroveL10n.t("compare.video.offset_help", fallback: "微调此画面的时间偏移以对齐不同起点视频"))
                    .popover(isPresented: Binding(
                        get: { openOffsetPopoverIdx == itemIdx },
                        set: { if !$0 && openOffsetPopoverIdx == itemIdx { openOffsetPopoverIdx = nil } }
                    ), arrowEdge: .bottom) {
                        paneOffsetPopover(itemIdx: itemIdx)
                    }

                    // Single-Track Solo Audio Toggle (strictly <= 1 audible pane!)
                    Button {
                        videoCompare.toggleSoloAudio(for: itemIdx)
                    } label: {
                        Image(systemName: isSolo ? "speaker.wave.2.fill" : "speaker.slash.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(isSolo ? Color.green : Color.secondary)
                            .frame(width: 22, height: 20)
                            .background(
                                isSolo ? Color.green.opacity(0.20) : Color.white.opacity(0.08),
                                in: Circle()
                            )
                    }
                    .buttonStyle(.plain)
                    .help(isSolo
                        ? TroveL10n.t("compare.video.solo_mute", fallback: "当前独奏出声（点按静音）")
                        : TroveL10n.t("compare.video.solo_enable", fallback: "独奏此视频声音（自动静音其余画面）"))
                    .accessibilityLabel(
                        isSolo
                            ? TroveL10n.t("compare.s2.video.mute_a11y", fallback: "静音此视频")
                            : TroveL10n.t("compare.s2.video.solo_a11y", fallback: "独奏此视频声音")
                    )
                }
                if let w = brief?.width, let h = brief?.height, w > 0, h > 0 {
                    Text("\(Int(w))×\(Int(h))")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                if triage != .none {
                    Text(triage.shortBadge)
                        .font(.caption2.weight(.bold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(triage == .pick ? Color.green : Color.red, in: Capsule())
                        .foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(
                isActive ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill,
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(
                        isActive ? Color.accentColor.opacity(0.55) : TroveGlassTokens.darkStageBorder,
                        lineWidth: 0.7
                    )
                    .allowsHitTesting(false)
            )
            .contentShape(Rectangle())
            .simultaneousGesture(
                TapGesture().onEnded {
                    activePaneIndex = clampedPane
                    isFocused = true
                }
            )

            GeometryReader { geo in
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(TroveGlassTokens.stageWellFill)
                    if isVideoItem(itemIdx) {
                        if videoCompare.paneDataless.contains(itemIdx) {
                            VStack(spacing: 8) {
                                Image(systemName: "icloud.and.arrow.down")
                                    .font(.title2)
                                    .foregroundStyle(.cyan)
                                Text(TroveL10n.t("compare.video.dataless", fallback: "视频位于 iCloud 云端，尚未下载到本地"))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(12)
                        } else if let err = videoCompare.paneErrors[itemIdx] {
                            VStack(spacing: 8) {
                                if let img = loadedImages[itemIdx] {
                                    Image(nsImage: img)
                                        .resizable()
                                        .aspectRatio(contentMode: .fit)
                                        .opacity(0.45)
                                }
                                Text(err)
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .multilineTextAlignment(.center)
                                    .padding(.horizontal, 12)
                            }
                        } else if let player = videoCompare.player(for: itemIdx) {
                            SyncedVideoPlayerSurfaceView(player: player)
                                .scaleEffect(paneZoom)
                                .offset(panePan)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                        } else if let img = loadedImages[itemIdx] {
                            Image(nsImage: img)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: geo.size.width, height: geo.size.height)
                        } else {
                            ProgressView()
                        }
                    } else if let img = loadedImages[itemIdx] {
                        Image(nsImage: img)
                            .resizable()
                            .interpolation(isOneToOneMode ? .none : .high)
                            .aspectRatio(contentMode: .fit)
                            .scaleEffect(paneZoom)
                            .offset(panePan)
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                    } else if failedImageIds.contains(itemIdx) {
                        VStack(spacing: 8) {
                            Image(systemName: TroveFormat.sfSymbol(forExt: brief?.ext ?? ""))
                                .font(.system(size: 36))
                                .foregroundStyle(.secondary)
                            Text(brief?.ext.uppercased() ?? TroveL10n.t("compare.s2.preview_unavailable", fallback: "无法预览"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        ProgressView()
                    }
                }
                .contentShape(Rectangle())
                .onAppear { stageSize = geo.size }
                .troveOnChange(of: geo.size) { _, s in stageSize = s }
                .troveMagnifyGesture(
                    onChanged: { mag in
                        let base = zoomBaseForPane(clampedPane)
                        let next = min(12.0, max(0.5, base * mag))
                        isOneToOneMode = false
                        if syncLocked {
                            setAllPaneZooms(next, updateBase: false)
                        } else {
                            paneZooms[clampedPane] = next
                        }
                        if next > 1.8 {
                            upgradeAllToFullResolution()
                        }
                    },
                    onEnded: { _ in
                        if syncLocked {
                            setAllPaneZooms(paneZooms[0], updateBase: true)
                        } else {
                            paneZoomBases[clampedPane] = paneZooms[clampedPane]
                        }
                    }
                )
                .simultaneousGesture(
                    DragGesture()
                        .onChanged { val in
                            let curZoom = zoomForPane(clampedPane)
                            guard curZoom > 1.01 else { return }
                            let base = panBaseForPane(clampedPane)
                            let next = CGSize(
                                width: base.width + val.translation.width,
                                height: base.height + val.translation.height
                            )
                            if syncLocked {
                                setAllPanePans(next, updateBase: false)
                            } else {
                                panePans[clampedPane] = next
                            }
                        }
                        .onEnded { _ in
                            if syncLocked {
                                setAllPanePans(panePans[0], updateBase: true)
                            } else {
                                panePanBases[clampedPane] = panePans[clampedPane]
                            }
                        }
                )
                .onTapGesture(count: 2) {
                    activePaneIndex = clampedPane
                    isFocused = true
                    toggleTrueOneToOne()
                }
                .simultaneousGesture(
                    TapGesture(count: 1).onEnded {
                        activePaneIndex = clampedPane
                        isFocused = true
                    }
                )
            }
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(
                        isActive
                            ? Color.accentColor.opacity(0.85)
                            : (triage == .pick ? Color.green.opacity(0.65) : TroveGlassTokens.darkStageBorder),
                        lineWidth: isActive ? 2.0 : 0.9
                    )
            )

            // Quick judge bar per pane (Dark-Stage Liquid Glass)
            HStack(spacing: 6) {
                Button {
                    activePaneIndex = clampedPane
                    isFocused = true
                    guard appState.isWritable else {
                        appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                        return
                    }
                    if let iid { appState.setTriage(.pick, forItemIds: [iid]) }
                } label: {
                    Label(TroveL10n.t("compare.s2.triage.pick_btn", fallback: "精选 P"), systemImage: "checkmark.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(triage == .pick ? Color.white : Color.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            triage == .pick ? Color.green.opacity(0.84) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    triage == .pick ? Color.green.opacity(0.95) : TroveGlassTokens.darkStageBorder,
                                    lineWidth: 0.6
                                )
                        )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle())
                .troveNoFocusRing()
                .disabled(!appState.isWritable)
                .opacity(appState.isWritable ? 1.0 : 0.45)
                .help(appState.isWritable ? TroveL10n.t("compare.s2.triage.pick_help", fallback: "标记为精选 (P)") : appState.readOnlyReasonMessage)

                Button {
                    activePaneIndex = clampedPane
                    isFocused = true
                    guard appState.isWritable else {
                        appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                        return
                    }
                    if let iid { appState.setTriage(.reject, forItemIds: [iid]) }
                } label: {
                    Label(TroveL10n.t("compare.s2.triage.reject_btn", fallback: "淘汰 X"), systemImage: "xmark.circle.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(triage == .reject ? Color.white : Color.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            triage == .reject ? Color.red.opacity(0.84) : TroveGlassTokens.darkStageSurfaceFill,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    triage == .reject ? Color.red.opacity(0.95) : TroveGlassTokens.darkStageBorder,
                                    lineWidth: 0.6
                                )
                        )
                }
                .buttonStyle(TroveRestrainedPressButtonStyle())
                .troveNoFocusRing()
                .disabled(!appState.isWritable)
                .opacity(appState.isWritable ? 1.0 : 0.45)
                .help(appState.isWritable ? TroveL10n.t("compare.s2.triage.reject_help", fallback: "标记为淘汰 (X)") : appState.readOnlyReasonMessage)

                if triage != .none {
                    TroveGlassPillButton(
                        title: TroveL10n.t("compare.s2.triage.clear_btn", fallback: "清除 U"),
                        style: .darkStage,
                        isDisabled: !appState.isWritable,
                        compact: true
                    ) {
                        activePaneIndex = clampedPane
                        isFocused = true
                        guard appState.isWritable else {
                            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                            return
                        }
                        if let iid { appState.setTriage(.none, forItemIds: [iid]) }
                    }
                    .help(appState.isWritable ? TroveL10n.t("compare.s2.triage.clear_help", fallback: "清除审片标记 (U)") : appState.readOnlyReasonMessage)
                }

                Spacer(minLength: 4)

                let st = brief?.star ?? 0
                HStack(spacing: 2) {
                    ForEach(1...5, id: \.self) { n in
                        Button {
                            activePaneIndex = clampedPane
                            isFocused = true
                            if let iid {
                                appState.updateItems(ids: [iid], spec: ["star": st == n ? 0 : n])
                            }
                        } label: {
                            Label(TroveL10n.f("compare.s2.star.set_label", fallback: "设为 %lld 星", n), systemImage: n <= st ? "star.fill" : "star")
                                .labelStyle(.iconOnly)
                                .font(.caption)
                                .foregroundStyle(n <= st ? Color.yellow : Color.secondary.opacity(0.55))
                                .frame(width: 18, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(TroveRestrainedPressButtonStyle())
                        .troveNoFocusRing()
                        .disabled(!appState.isWritable)
                        .accessibilityLabel(TroveL10n.f("compare.s2.star.set_label", fallback: "设为 %lld 星", n))
                        .help(appState.isWritable ? TroveL10n.f("compare.s2.star.set_help", fallback: "设为 %lld 星 (%lld)", n, n) : appState.readOnlyReasonMessage)
                    }
                }
                .opacity(appState.isWritable ? 1.0 : 0.45)

                TroveGlassPillButton(title: TroveL10n.t("compare.s2.btn.lightbox", fallback: "大图"), style: .darkStage, compact: true) {
                    videoCompare.pause()
                    stagePresentation.openLightboxFromCompare(itemIdx: itemIdx)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4.5)
            .troveDarkStageGlassPill(interactive: false)
        }
        .onHover { hovering in
            if hovering {
                activePaneIndex = clampedPane
            }
        }
    }

    @ViewBuilder
    private func paneOffsetPopover(itemIdx: UInt32) -> some View {
        let offset = videoCompare.offsetSeconds(for: itemIdx)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(TroveL10n.t("compare.video.offset_title", fallback: "单画面同步偏移"))
                    .font(.caption.weight(.semibold))
                Spacer()
                Text(String(format: "%+.3fs", offset))
                    .font(.caption.monospacedDigit().weight(.bold))
                    .foregroundStyle(abs(offset) > 0.001 ? .orange : .secondary)
            }

            HStack(spacing: 6) {
                Button("-0.1s") { videoCompare.nudgeOffset(for: itemIdx, deltaSeconds: -0.1) }
                Button("-1f") { videoCompare.nudgeFrames(for: itemIdx, deltaFrames: -1) }
                Button("+1f") { videoCompare.nudgeFrames(for: itemIdx, deltaFrames: 1) }
                Button("+0.1s") { videoCompare.nudgeOffset(for: itemIdx, deltaSeconds: 0.1) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            HStack(spacing: 8) {
                Button(TroveL10n.t("compare.video.set_sync_point", fallback: "设为当前同步点")) {
                    videoCompare.setSyncPointHere(for: itemIdx)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button(TroveL10n.t("compare.video.reset_offset", fallback: "归零")) {
                    videoCompare.resetOffset(for: itemIdx)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(abs(offset) < 0.001)
            }
        }
        .padding(12)
        .frame(width: 248)
    }

    @ViewBuilder
    private func specializedCompareStage(
        modality: SpecializedCompareModality,
        left: UInt32,
        right: UInt32
    ) -> some View {
        let lib = appState.libHandle
        let pathL = lib?.originalPath(itemIdx: left) ?? ""
        let pathR = lib?.originalPath(itemIdx: right) ?? ""
        let urlL = URL(fileURLWithPath: pathL)
        let urlR = URL(fileURLWithPath: pathR)
        let idL = briefs[left]?.id ?? lib?.itemId(itemIdx: left) ?? ""
        let idR = briefs[right]?.id ?? lib?.itemId(itemIdx: right) ?? ""
        let titleL = briefs[left]?.name.isEmpty == false ? briefs[left]!.name : urlL.deletingPathExtension().lastPathComponent
        let titleR = briefs[right]?.name.isEmpty == false ? briefs[right]!.name : urlR.deletingPathExtension().lastPathComponent
        let vaultFilter = StageVaultFilter.from(appState)

        switch modality {
        case .dualLUT:
            DualLUTCompareStageView(
                lutAId: idL,
                lutAURL: urlL,
                lutATitle: titleL,
                lutBId: idR,
                lutBURL: urlR,
                lutBTitle: titleR,
                libHandle: lib,
                sharedRenderer: appState.lutLensState.existingRenderer,
                isWritable: appState.isWritable,
                readOnlyReason: appState.readOnlyReasonMessage,
                journalDir: appState.journalDir,
                writeQueue: appState.writeQueue,
                vaultFilter: vaultFilter,
                onToast: { msg, sev in appState.showToast(msg, severity: sev) }
            )

        case .audioAB:
            let metaL = audioCardMetas[left]
            let metaR = audioCardMetas[right]
            AudioABCompareStageView(
                trackA: AudioABCompareStageView.AudioTrackSpec(
                    itemIdx: left,
                    itemId: idL,
                    title: titleL,
                    url: urlL,
                    bpm: metaL?.audioBpm,
                    key: metaL?.audioKey,
                    lufs: metaL?.audioLufs,
                    ucs: metaL?.audioUcs
                ),
                trackB: AudioABCompareStageView.AudioTrackSpec(
                    itemIdx: right,
                    itemId: idR,
                    title: titleR,
                    url: urlR,
                    bpm: metaR?.audioBpm,
                    key: metaR?.audioKey,
                    lufs: metaR?.audioLufs,
                    ucs: metaR?.audioUcs
                ),
                libHandle: lib,
                vaultFilter: vaultFilter,
                onSwapTracks: { isSwapped.toggle() },
                onReplaceTrackB: { match in
                    rightCandidateOverride = match.itemIdx
                }
            )

        case .fontPairing:
            DualFontPairingStageView(
                headingURL: urlL,
                headingTitle: titleL,
                bodyURL: urlR,
                bodyTitle: titleR,
                onSwapFonts: { isSwapped.toggle() },
                onToast: { msg, sev in appState.showToast(msg, severity: sev) }
            )

        case .dual3DModel:
            Dual3DModelCompareStageView(
                modelAURL: urlL,
                modelATitle: titleL,
                modelBURL: urlR,
                modelBTitle: titleR,
                libHandle: lib,
                vaultFilter: vaultFilter,
                onSwapModels: { isSwapped.toggle() },
                onToast: { msg, sev in appState.showToast(msg, severity: sev) }
            )
        }
    }

    private func refreshBriefs() {
        guard let lib = appState.libHandle else { return }
        var map: [UInt32: ItemBrief] = [:]
        var eMap: [UInt32: ItemExifInfo] = [:]
        var aMap: [UInt32: ItemAIMetaInfo] = [:]
        var dMap: [UInt32: [String: Any]] = [:]
        var audioMap: [UInt32: WallCardMeta] = [:]
        let allToLoad = Array(Set(effectiveIndices + visiblePaneIndices))
        for idx in allToLoad {
            if let b = lib.itemBrief(itemIdx: idx) { map[idx] = b }
            if let ex = lib.itemExif(itemIdx: idx) { eMap[idx] = ex }
            if let ai = lib.itemAIMeta(itemIdx: idx) { aMap[idx] = ai }
            if let det = lib.itemDetailDict(itemIdx: idx) { dMap[idx] = det }
        }
        let slabMetas = lib.itemsCardMetaSlab(itemIndices: allToLoad, fieldsMask: CardMetaSlabMask.audioSummary)
        for (offset, idx) in allToLoad.enumerated() where offset < slabMetas.count {
            if let meta = slabMetas[offset] {
                audioMap[idx] = meta
            }
        }
        briefs = map
        exifs = eMap
        aiMetas = aMap
        detailDicts = dMap
        audioCardMetas = audioMap
    }

    private nonisolated static func decodeCompareImage(origPath: String?, thumbPath: String?, fullRes: Bool) -> NSImage? {
        if let op = origPath, !op.isEmpty, !ICloudPlatformService.isDataless(path: op) {
            if let img = fullRes
                ? MediaImageDecoder.decodeFullResolutionNSImage(path: op)
                : MediaImageDecoder.loadNSImage(atPath: op, maxPixelSize: 3200)
            {
                return img
            }
        }
        if let tp = thumbPath, !tp.isEmpty, !ICloudPlatformService.isDataless(path: tp) {
            if let img = MediaImageDecoder.loadNSImage(atPath: tp, maxPixelSize: 3200) {
                return img
            }
        }
        if let op = origPath, !op.isEmpty, !ICloudPlatformService.isDataless(path: op) {
            return MediaImageDecoder.decodeQuickLookNSImage(atPath: op, maxPixelSize: 1600)
        }
        return nil
    }

    private func storeLoadedCompareImage(_ img: NSImage, for idx: UInt32, isFullRes: Bool) {
        loadedImages[idx] = img
        failedImageIds.remove(idx)
        if isFullRes {
            fullResLoadedIds.insert(idx)
        }
        loadedImageLRUOrder.removeAll { $0 == idx }
        loadedImageLRUOrder.append(idx)
        pruneLoadedCompareImages()
    }

    private func pruneLoadedCompareImages() {
        let pinned = Set(effectiveIndices + visiblePaneIndices)
        let cap = max(Self.maxCachedCompareImages, pinned.count)
        guard loadedImages.count > cap else { return }
        var remainingOrder: [UInt32] = []
        remainingOrder.reserveCapacity(loadedImageLRUOrder.count)
        for idx in loadedImageLRUOrder {
            if loadedImages.count > cap && !pinned.contains(idx) {
                loadedImages.removeValue(forKey: idx)
                fullResLoadedIds.remove(idx)
            } else if loadedImages[idx] != nil {
                remainingOrder.append(idx)
            }
        }
        loadedImageLRUOrder = remainingOrder
    }

    private func loadAllImages(fullRes: Bool) {
        loadTask?.cancel()
        guard let lib = appState.libHandle else { return }
        pruneLoadedCompareImages()

        let allToLoad = Array(Set(effectiveIndices + visiblePaneIndices))
        var specs: [(idx: UInt32, orig: String?, thumb: String?)] = []
        for idx in allToLoad {
            if loadedImages[idx] == nil,
               let iid = briefs[idx]?.id ?? lib.itemId(itemIdx: idx),
               let cached = AsyncThumbnailCache.shared.cachedImage(itemId: iid, maxPixel: 256)
                   ?? AsyncThumbnailCache.shared.cachedImage(itemId: iid, maxPixel: 128)
            {
                storeLoadedCompareImage(cached, for: idx, isFullRes: false)
            }
            let op = lib.originalPath(itemIdx: idx)
            let tp = lib.thumbPath(itemIdx: idx)
            if op != nil || tp != nil {
                specs.append((idx, op, tp))
            } else {
                failedImageIds.insert(idx)
            }
        }
        guard !specs.isEmpty else { return }

        loadTask = Task.detached(priority: .userInitiated) {
            for spec in specs {
                if Task.isCancelled { break }
                let img = Self.decodeCompareImage(origPath: spec.orig, thumbPath: spec.thumb, fullRes: fullRes)
                guard !Task.isCancelled else { break }
                await MainActor.run {
                    if let img {
                        storeLoadedCompareImage(img, for: spec.idx, isFullRes: fullRes)
                    } else if loadedImages[spec.idx] == nil {
                        failedImageIds.insert(spec.idx)
                    }
                }
            }
        }
    }

    private func upgradeAllToFullResolution() {
        guard let lib = appState.libHandle else { return }
        let targets = Array(Set(effectiveIndices + visiblePaneIndices)).filter { !fullResLoadedIds.contains($0) }
        guard !targets.isEmpty else { return }
        var specs: [(idx: UInt32, orig: String?, thumb: String?)] = []
        for idx in targets {
            let op = lib.originalPath(itemIdx: idx)
            let tp = lib.thumbPath(itemIdx: idx)
            if op != nil || tp != nil {
                specs.append((idx, op, tp))
            }
        }
        guard !specs.isEmpty else { return }
        fullResTask?.cancel()
        isLoadingFullRes = true
        fullResTask = Task.detached(priority: .userInitiated) {
            for spec in specs {
                if Task.isCancelled { break }
                if let fullImg = Self.decodeCompareImage(origPath: spec.orig, thumbPath: spec.thumb, fullRes: true) {
                    guard !Task.isCancelled else { break }
                    await MainActor.run {
                        storeLoadedCompareImage(fullImg, for: spec.idx, isFullRes: true)
                    }
                }
            }
            await MainActor.run {
                isLoadingFullRes = false
            }
        }
    }
}

// MARK: - Isolated Master Video Transport Bar Leaf Views (30Hz Clock Isolation)

private struct VideoCompareMasterTransportBar: View {
    @ObservedObject var videoCompare: SyncedVideoCompareController

    var body: some View {
        HStack(spacing: 8) {
            // Play / Pause (Space)
            Button {
                videoCompare.togglePlayPause()
            } label: {
                Image(systemName: videoCompare.isPlaying ? "pause.fill" : "play.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 28, height: 24)
                    .background(Color.accentColor, in: Circle())
            }
            .buttonStyle(TroveRestrainedPressButtonStyle())
            .troveNoFocusRing()
            .help(TroveL10n.t("compare.video.play_pause", fallback: "全部视频同步播放 / 暂停 (Space)"))
            .accessibilityLabel(
                videoCompare.isPlaying
                    ? TroveL10n.t("compare.s2.video.pause_a11y", fallback: "暂停同步播放")
                    : TroveL10n.t("compare.s2.video.play_a11y", fallback: "同步播放")
            )

            // Frame-Step Back (,) & Forward (.)
            HStack(spacing: 3) {
                Button {
                    videoCompare.stepFrames(delta: -1)
                } label: {
                    Image(systemName: "backward.frame.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 24, height: 22)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Circle())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle())
                .troveNoFocusRing()
                .help(TroveL10n.t("compare.video.step_back", fallback: "全部同步后退 1 帧 (,)"))
                .accessibilityLabel(TroveL10n.t("compare.s2.video.step_back_a11y", fallback: "后退 1 帧"))

                Button {
                    videoCompare.stepFrames(delta: 1)
                } label: {
                    Image(systemName: "forward.frame.fill")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 24, height: 22)
                        .background(TroveGlassTokens.darkStageSurfaceFill, in: Circle())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle())
                .troveNoFocusRing()
                .help(TroveL10n.t("compare.video.step_forward", fallback: "全部同步前进 1 帧 (.)"))
                .accessibilityLabel(TroveL10n.t("compare.s2.video.step_forward_a11y", fallback: "前进 1 帧"))
            }

            // 30Hz timeline scrubber + timecode isolated inside its own leaf view
            VideoCompareClockScrubberView(
                clock: videoCompare.clock,
                masterDurationSeconds: videoCompare.masterDurationSeconds,
                syncMode: videoCompare.syncMode,
                onSeek: { nextSec in
                    videoCompare.seekMaster(toSeconds: nextSec, exact: false)
                },
                onBeginScrub: {
                    videoCompare.beginScrub()
                },
                onEndScrub: { sec in
                    videoCompare.endScrub(atSeconds: sec)
                }
            )

            Divider().frame(height: 14).overlay(TroveGlassTokens.stageDivider)

            // Speed Presets (0.25x / 0.5x / 1x / 2x)
            HStack(spacing: 3) {
                ForEach(SyncedVideoCompareController.speedPresets, id: \.self) { spd in
                    let active = abs(videoCompare.playbackSpeed - spd) < 0.01
                    Button {
                        videoCompare.setPlaybackSpeed(spd)
                    } label: {
                        Text(spd == 1.0 ? "1×" : (spd == 0.25 ? "0.25×" : String(format: "%.1f×", spd)))
                            .font(.system(size: 10, weight: active ? .bold : .medium, design: .monospaced))
                            .foregroundStyle(active ? .white : .secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 3)
                            .background(active ? Color.accentColor.opacity(0.85) : TroveGlassTokens.darkStageSurfaceFill, in: Capsule())
                    }
                    .buttonStyle(.plain)
                }
            }

            // Loop Toggle (L)
            Button {
                videoCompare.isLooping.toggle()
            } label: {
                Image(systemName: "repeat")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(videoCompare.isLooping ? Color.accentColor : Color.secondary)
                    .frame(width: 24, height: 22)
                    .background(videoCompare.isLooping ? Color.accentColor.opacity(0.20) : TroveGlassTokens.darkStageSurfaceFill, in: Circle())
            }
            .buttonStyle(.plain)
            .help(TroveL10n.t("compare.video.loop_toggle", fallback: "循环播放 (L)"))
            .accessibilityLabel(TroveL10n.t("compare.s2.video.loop_a11y", fallback: "切换循环播放"))

            // Sync Mode Toggle (Absolute Time vs Normalized Progress %)
            Picker("", selection: Binding(
                get: { videoCompare.syncMode },
                set: { videoCompare.setSyncMode($0) }
            )) {
                ForEach(VideoCompareSyncMode.allCases) { mode in
                    Text(mode.label).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 148)
            .help(TroveL10n.t("compare.video.sync_mode_help", fallback: "绝对时间对齐 vs 归一化进度 % 对齐（适合不同长度 AI 视频 Take 对比）"))
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .troveDarkStageGlassCard(cornerRadius: 11, interactive: false)
    }
}

private struct VideoCompareClockScrubberView: View {
    @ObservedObject var clock: SyncedVideoClockState
    let masterDurationSeconds: Double
    let syncMode: VideoCompareSyncMode
    let onSeek: (Double) -> Void
    let onBeginScrub: () -> Void
    let onEndScrub: (Double) -> Void

    var body: some View {
        let dur = max(0.01, masterDurationSeconds)
        HStack(spacing: 8) {
            Slider(
                value: Binding(
                    get: { min(dur, max(0, clock.masterTimeSeconds)) },
                    set: { nextSec in
                        onSeek(nextSec)
                    }
                ),
                in: 0...dur,
                onEditingChanged: { editing in
                    if editing {
                        onBeginScrub()
                    } else {
                        onEndScrub(clock.masterTimeSeconds)
                    }
                }
            )
            .controlSize(.small)
            .frame(minWidth: 140)
            .troveNoFocusRing()

            Text(
                syncMode == .normalizedProgress
                    ? String(
                        format: "%3d%% · %@ / %@",
                        Int((clock.masterProgress * 100.0).rounded()),
                        TroveViewFormatters.preciseTime(clock.masterTimeSeconds),
                        TroveViewFormatters.preciseTime(masterDurationSeconds)
                    )
                    : "\(TroveViewFormatters.preciseTime(clock.masterTimeSeconds)) / \(TroveViewFormatters.preciseTime(masterDurationSeconds))"
            )
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.secondary)
            .frame(minWidth: 112, alignment: .trailing)
        }
    }
}

// MARK: - Focused Survey Overlay (Preserves Candidate Queue on Lightbox, Pick/Reject Filter & One-Click Stack)

struct SurveyOverlayView: View {
    @ObservedObject var appState: AppState
    let itemIndices: [UInt32]

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.appearsActive) private var appearsActive

    private var effectiveStageColorScheme: ColorScheme {
        appState.lightboxStageBackground.resolvedColorScheme(for: systemColorScheme)
    }

    private var stageBackgroundColor: Color {
        appState.lightboxStageBackground.resolvedBackdropColor(for: systemColorScheme)
    }

    private enum SurveyFilterMode: String, CaseIterable, Identifiable {
        case all
        case pick
        case unflagged
        case reject

        var id: String { rawValue }

        var label: String {
            switch self {
            case .all: return TroveL10n.t("compare.s2.survey.filter_all", fallback: "全部")
            case .pick: return TroveL10n.t("compare.s2.survey.filter_pick", fallback: "仅精选")
            case .unflagged: return TroveL10n.t("compare.s2.survey.filter_unflagged", fallback: "未标记")
            case .reject: return TroveL10n.t("compare.s2.survey.filter_reject", fallback: "仅淘汰")
            }
        }
    }

    @ViewState private var visibleIndices: [UInt32] = []
    @ViewState private var filterMode: SurveyFilterMode = .all
    @ViewState private var activeIdx: UInt32?
    @ViewState private var thumbs: [UInt32: NSImage] = [:]
    @ViewState private var failedThumbIds: Set<UInt32> = []
    @ViewState private var briefs: [UInt32: ItemBrief] = [:]
    @ViewState private var loadTask: Task<Void, Never>?
    @FocusState private var isFocused: Bool

    private var filteredShown: [UInt32] {
        let base = visibleIndices.isEmpty ? itemIndices : visibleIndices
        guard filterMode != .all else { return base }
        return base.filter { idx in
            let iid = briefs[idx]?.id ?? appState.libHandle?.itemId(itemIdx: idx) ?? ""
            let flag = appState.extendedMeta.triageFlag(for: iid)
            switch filterMode {
            case .all: return true
            case .pick: return flag == .pick
            case .unflagged: return flag == .none
            case .reject: return flag == .reject
            }
        }
    }

    var body: some View {
        let shown = filteredShown
        let cols = shown.count <= 2 ? 2 : (shown.count <= 4 ? 2 : 3)

        ZStack {
            stageBackgroundColor.ignoresSafeArea()

            VStack(spacing: 12) {
                HStack(spacing: 10) {
                    TroveGlassContainer(spacing: 8) {
                        HStack(spacing: 10) {
                            TroveGlassIconButton(
                                systemImage: "xmark",
                                size: 26,
                                iconSize: 12,
                                iconWeight: .semibold,
                                isCircular: true,
                                darkStage: true
                            ) {
                                appState.surveyItemIndices = nil
                            }
                            .help(TroveL10n.f("compare.s2.survey.close_help", fallback: "关闭%@ (Esc)", TroveL10n.termSurvey))
                            .accessibilityLabel(TroveL10n.t("compare.s2.survey.close_a11y", fallback: "关闭集中审视"))

                            Text(TroveL10n.f("compare.s2.survey.header_count", fallback: "%@（%lld 项）", TroveL10n.termSurvey, shown.count))
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)

                            TroveGlassSegmentedControl(
                                options: SurveyFilterMode.allCases,
                                selection: $filterMode,
                                title: { $0.label },
                                compact: true,
                                darkStage: true,
                                animationsEnabled: appState.displayOptions.enableAnimations
                            )
                            .fixedSize()
                            .accessibilityLabel(TroveL10n.t("compare.s2.survey.filter_a11y", fallback: "按审片状态筛选候选集"))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .troveDarkStageGlassPill(interactive: true)
                    }

                    Spacer()

                    TroveGlassContainer(spacing: 8) {
                        HStack(spacing: 6) {
                            TroveGlassPillButton(
                                title: TroveL10n.t("compare.s2.survey.stack_btn", fallback: "转为叠放组"),
                                systemImage: "square.stack.3d.up",
                                style: .darkStage,
                                isDisabled: shown.count < 2 || !appState.isWritable,
                                compact: true
                            ) {
                                guard appState.isWritable else {
                                    appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                                    return
                                }
                                let memberIds = shown.compactMap { idx in
                                    briefs[idx]?.id ?? appState.libHandle?.itemId(itemIdx: idx)
                                }
                                guard memberIds.count >= 2 else {
                                    appState.showToast(TroveL10n.t("compare.s2.survey.stack_min2", fallback: "至少需要 2 项才可创建叠放组"))
                                    return
                                }
                                if let stk = appState.extendedMeta.createStack(memberIds: memberIds, leadItemId: memberIds.first) {
                                    appState.recomputeLayoutOnly()
                                    appState.showToast(TroveL10n.f("compare.s2.survey.stack_created", fallback: "已将当前 %1$lld 项转为叠放组「%2$@」", memberIds.count, stk.name))
                                }
                            }
                            .help(appState.isWritable ? TroveL10n.t("compare.s2.survey.stack_help", fallback: "将当前审视项一键转为叠放组") : appState.readOnlyReasonMessage)
                            .accessibilityLabel(TroveL10n.t("compare.s2.survey.stack_help", fallback: "将当前审视项一键转为叠放组"))

                            TroveGlassPillButton(
                                title: "\(TroveL10n.termCompare) (C)",
                                systemImage: "rectangle.split.2x1",
                                style: .darkStage,
                                isDisabled: shown.count < 2,
                                compact: true
                            ) {
                                let targets = Array(shown.prefix(4))
                                appState.compareItemIndices = targets
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .troveDarkStageGlassPill(interactive: true)
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                if shown.isEmpty {
                    VStack(spacing: 10) {
                        Spacer()
                        Text(TroveL10n.t("compare.s2.survey.empty_filtered", fallback: "当前筛选条件下暂无候选素材"))
                            .foregroundStyle(.secondary)
                        TroveGlassPillButton(title: TroveL10n.t("compare.s2.survey.show_all_btn", fallback: "显示全部候选"), style: .darkStage) {
                            filterMode = .all
                        }
                        Spacer()
                    }
                } else {
                    ScrollViewReader { proxy in
                        ScrollView {
                            LazyVGrid(
                                columns: Array(repeating: GridItem(.flexible(), spacing: 14), count: cols),
                                spacing: 14
                            ) {
                                ForEach(shown, id: \.self) { idx in
                                    surveyCell(idx)
                                        .id(idx)
                                }
                            }
                            .padding(.top, 6)
                            .padding(.horizontal, 20)
                            .padding(.bottom, 16)
                        }
                        .troveOnChange(of: activeIdx) { _, next in
                            if let next {
                                troveWithAnimation(enabled: appState.displayOptions.enableAnimations, reduceMotion: reduceMotion, .easeOut(duration: 0.14)) {
                                    proxy.scrollTo(next, anchor: .center)
                                }
                            }
                        }
                    }
                }

                Text(TroveL10n.t("compare.s2.survey.shortcuts", fallback: "双击 / Return / Space 看大图（返回保留队列）· 方向键切换 · P 精选 · X 淘汰 · U 清除 · 0–5 评分 · Del 移出审视"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 10)
            }
        }
        .environment(\.colorScheme, effectiveStageColorScheme)
        .focusable()
        .focused($isFocused)
        .troveFocusEffectDisabled()
        .onAppear {
            isFocused = true
            if visibleIndices.isEmpty { visibleIndices = itemIndices }
            if activeIdx == nil || !shown.contains(activeIdx!) { activeIdx = shown.first }
            refreshBriefs()
            loadThumbs()
        }
        .troveOnChange(of: filterMode) { _, _ in
            let nextShown = filteredShown
            if activeIdx == nil || !nextShown.contains(activeIdx!) {
                activeIdx = nextShown.first
            }
        }
        .troveOnChange(of: visibleIndices) { _, _ in
            let nextShown = filteredShown
            if activeIdx == nil || !nextShown.contains(activeIdx!) {
                activeIdx = nextShown.first
            }
        }
        .troveOnChange(of: appState.layoutRevision) { _, _ in
            refreshBriefs()
        }
        .onDisappear {
            loadTask?.cancel()
            loadTask = nil
        }
        .troveOnKeyPress(.escape) {
            appState.surveyItemIndices = nil
            return .handled
        }
        .troveOnKeyPress(.return) {
            if let cur = activeIdx ?? shown.first {
                appState.openLightbox(itemIdx: cur)
                return .handled
            }
            return .ignored
        }
        .troveOnKeyPress(.space) {
            if let cur = activeIdx ?? shown.first {
                appState.openLightbox(itemIdx: cur)
                return .handled
            }
            return .ignored
        }
        .troveOnKeyPress(.leftArrow) {
            moveSurveyFocus(dx: -1, dy: 0, in: shown, cols: cols)
            return .handled
        }
        .troveOnKeyPress(.rightArrow) {
            moveSurveyFocus(dx: 1, dy: 0, in: shown, cols: cols)
            return .handled
        }
        .troveOnKeyPress(.upArrow) {
            moveSurveyFocus(dx: 0, dy: -1, in: shown, cols: cols)
            return .handled
        }
        .troveOnKeyPress(.downArrow) {
            moveSurveyFocus(dx: 0, dy: 1, in: shown, cols: cols)
            return .handled
        }
        .troveOnKeyPress(.delete) {
            if let cur = activeIdx {
                if visibleIndices.isEmpty { visibleIndices = itemIndices }
                let oldPos = visibleIndices.firstIndex(of: cur) ?? 0
                visibleIndices.removeAll { $0 == cur }
                if visibleIndices.isEmpty {
                    activeIdx = nil
                    appState.surveyItemIndices = nil
                } else {
                    activeIdx = visibleIndices[min(oldPos, visibleIndices.count - 1)]
                }
            }
            return .handled
        }
        .troveOnKeyPress(characters: CharacterSet(charactersIn: "012345pPxXuUcC")) { press in
            let ch = press.characters.lowercased()
            if ch == "c" {
                if shown.count >= 2 {
                    appState.compareItemIndices = Array(shown.prefix(4))
                }
                return .handled
            }
            guard let cur = activeIdx,
                  let iid = briefs[cur]?.id ?? appState.libHandle?.itemId(itemIdx: cur) else { return .ignored }
            if let d = Int(ch), (0...5).contains(d) {
                if appState.isWritable {
                    appState.updateItems(ids: [iid], spec: ["star": d])
                } else {
                    appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                }
                return .handled
            }
            switch ch {
            case "p":
                guard appState.isWritable else {
                    appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                    return .handled
                }
                let prevPos = shown.firstIndex(of: cur) ?? 0
                appState.setTriage(.pick, forItemIds: [iid])
                reanchorSurveyActiveIfFilteredOut(previousPos: prevPos)
                return .handled
            case "x":
                guard appState.isWritable else {
                    appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                    return .handled
                }
                let prevPos = shown.firstIndex(of: cur) ?? 0
                appState.setTriage(.reject, forItemIds: [iid])
                reanchorSurveyActiveIfFilteredOut(previousPos: prevPos)
                return .handled
            case "u":
                guard appState.isWritable else {
                    appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                    return .handled
                }
                let prevPos = shown.firstIndex(of: cur) ?? 0
                appState.setTriage(.none, forItemIds: [iid])
                reanchorSurveyActiveIfFilteredOut(previousPos: prevPos)
                return .handled
            default: return .ignored
            }
        }
    }

    private func reanchorSurveyActiveIfFilteredOut(previousPos: Int) {
        let nextShown = filteredShown
        if let cur = activeIdx, nextShown.contains(cur) { return }
        if nextShown.isEmpty {
            activeIdx = nil
        } else {
            activeIdx = nextShown[min(previousPos, nextShown.count - 1)]
        }
    }

    private func moveSurveyFocus(dx: Int, dy: Int, in shown: [UInt32], cols: Int) {
        guard !shown.isEmpty else { return }
        let curPos = activeIdx.flatMap { shown.firstIndex(of: $0) } ?? 0
        let nextPos: Int
        if dx != 0 {
            nextPos = max(0, min(shown.count - 1, curPos + dx))
        } else if dy < 0 {
            let cand = curPos - cols
            nextPos = cand >= 0 ? cand : curPos
        } else if dy > 0 {
            let cand = curPos + cols
            if cand < shown.count {
                nextPos = cand
            } else {
                let curRow = curPos / cols
                let lastRow = (shown.count - 1) / cols
                nextPos = curRow < lastRow ? (shown.count - 1) : curPos
            }
        } else {
            nextPos = curPos
        }
        activeIdx = shown[nextPos]
    }

    @ViewBuilder
    private func surveyCell(_ idx: UInt32) -> some View {
        let brief = briefs[idx]
        let iid = brief?.id
        let triage = iid.map { appState.extendedMeta.triageFlag(for: $0) } ?? .none
        let isActive = activeIdx == idx

        VStack(spacing: 6) {
            ZStack(alignment: .topTrailing) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(TroveGlassTokens.stageWellFill)

                if let img = thumbs[idx] {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .opacity(triage == .reject ? 0.45 : 1.0)
                        .padding(6)
                } else if failedThumbIds.contains(idx) {
                    VStack(spacing: 6) {
                        Image(systemName: TroveFormat.sfSymbol(forExt: brief?.ext ?? ""))
                            .font(.system(size: 32))
                            .foregroundStyle(.secondary)
                        Text(brief?.ext.uppercased() ?? TroveL10n.t("compare.s2.preview_unavailable", fallback: "无法预览"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView()
                }

                if triage != .none {
                    Text(triage.shortBadge)
                        .font(.caption.weight(.bold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(triage == .pick ? Color.green : Color.red, in: Capsule())
                        .foregroundStyle(.white)
                        .padding(8)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 160, maxHeight: 340)
            .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .strokeBorder(TroveGlassTokens.darkStageBorder, lineWidth: 0.8)
            )
            .overlay {
                if isActive {
                    let isHighContrast = colorSchemeContrast == .increased
                    let lw: CGFloat = isHighContrast ? 2.0 : 1.5
                    let gap: CGFloat = 2.0
                    let keylineColor: Color = {
                        if !appearsActive {
                            return effectiveStageColorScheme == .dark
                                ? Color.white.opacity(0.38)
                                : Color.black.opacity(0.38)
                        }
                        if isHighContrast {
                            return effectiveStageColorScheme == .dark ? Color.white : Color.black
                        }
                        return effectiveStageColorScheme == .dark
                            ? Color.white.opacity(0.92)
                            : Color.black.opacity(0.84)
                    }()
                    RoundedRectangle(cornerRadius: 13, style: .continuous)
                        .strokeBorder(keylineColor, lineWidth: lw)
                        .padding(-(gap + lw))
                        .allowsHitTesting(false)
                }
            }
            .onTapGesture(count: 2) {
                // Preserve `surveyItemIndices` queue so pressing Esc in Lightbox returns seamlessly to Survey!
                appState.openLightbox(itemIdx: idx)
            }
            .simultaneousGesture(
                TapGesture(count: 1).onEnded {
                    activeIdx = idx
                    isFocused = true
                }
            )

            HStack {
                Text(brief?.name ?? "")
                    .font(.caption)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer()
                if let st = brief?.star, st > 0 {
                    Text(String(repeating: "★", count: st))
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                }
            }
        }
    }

    private func refreshBriefs() {
        guard let lib = appState.libHandle else { return }
        var map: [UInt32: ItemBrief] = [:]
        map.reserveCapacity(itemIndices.count)
        for idx in itemIndices {
            if let b = lib.itemBrief(itemIdx: idx) {
                map[idx] = b
            }
        }
        briefs = map
    }

    private nonisolated static func decodeSurveyThumb(origPath: String?, thumbPath: String?) -> NSImage? {
        if let op = origPath, !op.isEmpty, !ICloudPlatformService.isDataless(path: op) {
            if let img = MediaImageDecoder.loadNSImage(atPath: op, maxPixelSize: 1600) {
                return img
            }
        }
        if let tp = thumbPath, !tp.isEmpty, !ICloudPlatformService.isDataless(path: tp) {
            if let img = MediaImageDecoder.loadNSImage(atPath: tp, maxPixelSize: 1600) {
                return img
            }
        }
        if let op = origPath, !op.isEmpty, !ICloudPlatformService.isDataless(path: op) {
            return MediaImageDecoder.decodeQuickLookNSImage(atPath: op, maxPixelSize: 1200)
        }
        return nil
    }

    private func loadThumbs() {
        loadTask?.cancel()
        guard let lib = appState.libHandle else { return }

        var specs: [(idx: UInt32, orig: String?, thumb: String?)] = []
        for idx in itemIndices {
            if let iid = briefs[idx]?.id ?? lib.itemId(itemIdx: idx),
               let cached = AsyncThumbnailCache.shared.cachedImage(itemId: iid, maxPixel: 256)
                   ?? AsyncThumbnailCache.shared.cachedImage(itemId: iid, maxPixel: 128)
            {
                thumbs[idx] = cached
            }
            let op = lib.originalPath(itemIdx: idx)
            let tp = lib.thumbPath(itemIdx: idx)
            if op != nil || tp != nil {
                specs.append((idx, op, tp))
            } else {
                failedThumbIds.insert(idx)
            }
        }
        guard !specs.isEmpty else { return }

        loadTask = Task.detached(priority: .userInitiated) {
            for spec in specs {
                if Task.isCancelled { break }
                let img = Self.decodeSurveyThumb(origPath: spec.orig, thumbPath: spec.thumb)
                guard !Task.isCancelled else { break }
                await MainActor.run {
                    if let img {
                        thumbs[spec.idx] = img
                        failedThumbIds.remove(spec.idx)
                    } else if thumbs[spec.idx] == nil {
                        failedThumbIds.insert(spec.idx)
                    }
                }
            }
        }
    }
}

private struct CompareSplitDividerHandle: View {
    @ObservedObject var controller: MetalMediaStageController
    let width: CGFloat
    let height: CGFloat
    @Binding var splitWipePosition: CGFloat

    var body: some View {
        let pos = CGFloat(max(0.02, min(0.98, controller.splitPosition)))
        let dividerX = width * pos
        ZStack {
            Rectangle()
                .fill(Color.white.opacity(0.9))
                .frame(width: 2, height: height)
                .shadow(color: .black.opacity(0.7), radius: 3)

            Image(systemName: "arrow.left.and.right")
                .font(.caption2.weight(.bold))
                .foregroundStyle(.primary)
                .frame(width: 30, height: 30)
                .troveDarkStageGlassPill(interactive: true)
                .shadow(color: .black.opacity(0.28), radius: 5, y: 2)
        }
        .frame(width: 36, height: height)
        .contentShape(Rectangle())
        .position(x: dividerX, y: height * 0.5)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { val in
                    let frac = min(0.98, max(0.02, val.location.x / max(1, width)))
                    splitWipePosition = frac
                    controller.splitPosition = Float(frac)
                }
        )
        .accessibilityLabel(TroveL10n.t("compare.s2.split_slider.a11y", fallback: "分屏卷帘滑块"))
        .accessibilityValue("\(Int(pos * 100))%")
    }
}
