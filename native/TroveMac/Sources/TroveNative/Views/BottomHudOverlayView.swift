import SwiftUI

// MARK: - Decoupled Bottom HUD (Isolates SwiftUI Invalidations from AppState)

struct BottomFloatingHudView: View {
    let appState: AppState
    @ObservedObject var hudState: WallHudState
    let layoutMode: WallLayoutMode
    var showZoomSlider: Bool? = nil
    let scope: SidebarScope
    let flatFolders: [FlatFolderItem]
    let gapX: Double
    let isWritable: Bool
    let hudNamespace: Namespace.ID
    var availableWidth: CGFloat? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var showQuickTagPopover = false
    @ViewState private var quickTagDraft = ""
    @ViewState private var measuredBatchWidth: CGFloat = 800.0

    var body: some View {
        let hasBatchSelection = hudState.hasBatchSelection
        let showZoom = showZoomSlider
            ?? (appState.effectiveLayoutModeRaw != WallLayoutMode.list.rawValue && appState.lensState.resolvedLens != .audioStrip)

        if !hasBatchSelection {
            // Fast path when no batch selection is active: zero geometry observers, zero resize invalidation.
            TroveGlassContainer(spacing: 10) {
                HStack(spacing: 10) {
                    Spacer(minLength: 8)
                    if showZoom {
                        zoomHudView
                    }
                }
                .frame(maxWidth: .infinity)
            }
        } else {
            let safeW = max(320.0, availableWidth ?? measuredBatchWidth)
            let stackVertically = showZoom && safeW < 600.0
            let batchMaxWidth: CGFloat = (showZoom && !stackVertically)
                ? max(200.0, safeW - 248.0)
                : safeW

            TroveGlassContainer(spacing: 10) {
                if stackVertically {
                    VStack(alignment: .trailing, spacing: 8) {
                        batchCapsuleContainer(
                            hasBatchSelection: true,
                            maxWidth: safeW
                        )
                        .frame(maxWidth: safeW, alignment: .leading)

                        zoomHudView
                    }
                    .frame(maxWidth: .infinity)
                } else {
                    HStack(spacing: 10) {
                        batchCapsuleContainer(
                            hasBatchSelection: true,
                            maxWidth: batchMaxWidth
                        )

                        Spacer(minLength: 8)

                        if showZoom {
                            zoomHudView
                        }
                    }
                    .frame(maxWidth: .infinity)
                }
            }
            .background {
                if availableWidth == nil {
                    Color.clear
                        .allowsHitTesting(false)
                        .onGeometryChange(for: CGFloat.self) { proxy in
                            let w = proxy.size.width
                            guard w > 10 else { return 800.0 }
                            return floor(w / 24.0) * 24.0
                        } action: { nextW in
                            if measuredBatchWidth != nextW {
                                measuredBatchWidth = nextW
                            }
                        }
                }
            }
        }
    }

    private var zoomHudView: some View {
        ZoomSliderHUD(
            wallView: appState.wallView,
            layoutCols: hudState.layoutCols,
            layoutRevision: hudState.layoutRevision,
            viewportWidth: hudState.viewportWidth,
            liveZoomCols: hudState.liveZoomCols,
            liveZoomNorm: hudState.liveZoomNorm,
            gapX: gapX,
            hudNamespace: hudNamespace
        )
    }

    @ViewBuilder
    private func batchCapsuleContainer(hasBatchSelection: Bool, maxWidth: CGFloat) -> some View {
        ZStack {
            if hasBatchSelection {
                let needsInnerScroll = maxWidth < 560.0
                Group {
                    if needsInnerScroll {
                        ScrollView(.horizontal, showsIndicators: false) {
                            batchActionsRow
                        }
                        .frame(maxWidth: maxWidth)
                    } else {
                        batchActionsRow
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .frame(maxWidth: maxWidth)
                .troveGlassCapsule(interactive: true)
                .troveGlassID("hud.batch", in: hudNamespace)
                .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
        }
        .troveAnimation(
            TroveMotion.panelReveal,
            value: hasBatchSelection,
            enabled: appState.displayOptions.enableAnimations,
            reduceMotion: reduceMotion
        )
    }

    private var batchActionsRow: some View {
        let writableFolders = appState.writableFolders
        let roReason = appState.readOnlyReasonMessage

        return HStack(spacing: 6) {
            Text(TroveL10n.f("hud.batch.selected", fallback: "已选 %d 项", hudState.selectedCount))
                .font(.caption.weight(.semibold).monospacedDigit())
                .lineLimit(1)
                .padding(.horizontal, 3)
                .accessibilityLabel(TroveL10n.f("hud.batch.selected_a11y", fallback: "已选中 %d 项素材", hudState.selectedCount))

            hudDivider

            // 0..5 star ratings (including 0-star clear)
            HStack(spacing: 1) {
                HudIconButton(
                    systemImage: "star.slash",
                    size: 20,
                    iconSize: 10.5,
                    tint: isWritable ? .secondary : .secondary.opacity(0.35),
                    isDisabled: !isWritable,
                    helpText: isWritable ? TroveL10n.t("hud.batch.clear_star_help", fallback: "清除星级 (0)") : roReason,
                    a11yLabel: TroveL10n.t("inspector.rating.clear", fallback: "清除评分")
                ) {
                    appState.updateSelectedItems(spec: ["star": 0])
                }

                ForEach(1...5, id: \.self) { n in
                    HudIconButton(
                        systemImage: "star.fill",
                        size: 19,
                        iconSize: 10.5,
                        tint: isWritable ? .yellow : .secondary.opacity(0.4),
                        isDisabled: !isWritable,
                        helpText: isWritable ? TroveL10n.f("hud.batch.set_star_help", fallback: "全部设为 %d 星", n) : roReason,
                        a11yLabel: TroveL10n.f("hud.batch.set_star_a11y", fallback: "设为 %d 星", n)
                    ) {
                        appState.updateSelectedItems(spec: ["star": n])
                    }
                }
            }

            hudDivider

            // Triage P / X / U
            HStack(spacing: 2) {
                HudIconButton(
                    systemImage: "checkmark.circle.fill",
                    size: 22,
                    iconSize: 12,
                    tint: isWritable ? .green : .secondary.opacity(0.4),
                    isDisabled: !isWritable,
                    helpText: isWritable ? TroveL10n.t("hud.batch.pick_help", fallback: "精选 (P)") : roReason,
                    a11yLabel: TroveL10n.t("hud.batch.pick_a11y", fallback: "标记为精选")
                ) {
                    appState.setTriageForSelection(.pick)
                }

                HudIconButton(
                    systemImage: "xmark.circle.fill",
                    size: 22,
                    iconSize: 12,
                    tint: isWritable ? .red : .secondary.opacity(0.4),
                    isDisabled: !isWritable,
                    helpText: isWritable ? TroveL10n.t("hud.batch.reject_help", fallback: "淘汰 (X)") : roReason,
                    a11yLabel: TroveL10n.t("hud.batch.reject_a11y", fallback: "标记为淘汰")
                ) {
                    appState.setTriageForSelection(.reject)
                }

                HudIconButton(
                    systemImage: "minus.circle",
                    size: 22,
                    iconSize: 12,
                    tint: isWritable ? .secondary : .secondary.opacity(0.35),
                    isDisabled: !isWritable,
                    helpText: isWritable ? TroveL10n.t("hud.batch.unflag_help", fallback: "清除审片标记 (U)") : roReason,
                    a11yLabel: TroveL10n.t("hud.batch.unflag_a11y", fallback: "清除审片标记")
                ) {
                    appState.setTriageForSelection(.none)
                }
            }

            hudDivider

            // Quick Tag Popover with autocomplete
            HudIconButton(
                systemImage: "tag",
                size: 22,
                iconSize: 11.5,
                tint: isWritable ? .primary : .secondary.opacity(0.45),
                isDisabled: !isWritable,
                helpText: isWritable ? TroveL10n.t("hud.batch.tag_help", fallback: "批量快捷打标") : roReason,
                a11yLabel: TroveL10n.t("hud.batch.tag_a11y", fallback: "批量打标")
            ) {
                quickTagDraft = ""
                showQuickTagPopover.toggle()
            }
            .popover(isPresented: $showQuickTagPopover, arrowEdge: .top) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(TroveL10n.f("hud.batch.tag_title", fallback: "为已选 %d 项添加标签", hudState.selectedCount))
                        .font(.caption.weight(.semibold))
                    TroveGlassTextField(
                        placeholder: TroveL10n.t("lightbox.tag.placeholder", fallback: "输入标签（逗号分隔）"),
                        text: $quickTagDraft,
                        leadingIcon: "tag",
                        font: .caption,
                        showsClearButton: true,
                        autoFocusOnAppear: true,
                        onSubmit: { commitBatchQuickTag() }
                    )
                    TagAutocompleteSuggestionBar(
                        query: quickTagDraft,
                        allTags: appState.tags
                    ) { picked in
                        appendTagSuggestion(picked)
                    }
                    HStack {
                        Spacer()
                        TroveGlassPillButton(
                            title: TroveL10n.t("common.apply", fallback: "应用"),
                            style: .accent,
                            isDisabled: quickTagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            compact: true
                        ) {
                            commitBatchQuickTag()
                        }
                    }
                }
                .padding(12)
                .frame(width: 276)
                .troveGlassPanel(edge: .floating)
            }

            if !writableFolders.isEmpty {
                FolderPickerMenu(
                    folders: writableFolders,
                    arrowEdge: .top,
                    isDisabled: !isWritable
                ) { f in
                    appState.addSelectedToFolder(folderId: f.id)
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.badge.plus")
                            .font(.system(size: 11.5, weight: .medium))
                        Text(TroveL10n.t("hud.batch.file", fallback: "归档"))
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isWritable ? Color.primary : Color.secondary.opacity(0.45))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .contentShape(Capsule())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .troveNoFocusRing()
                .fixedSize()
                .help(isWritable
                    ? (appState.isInPlaceLibrary
                        ? TroveL10n.t("hud.batch.file_virtual_help", fallback: "归档到虚拟合集")
                        : TroveL10n.t("hud.batch.file_folder_help", fallback: "归档到文件夹"))
                    : roReason)
                .accessibilityLabel(TroveL10n.t("hud.batch.file_a11y", fallback: "归档所选素材"))
            }

            // Workflow shortcuts: Stack (⌘G), Compare (C), Survey (N), Shelf (B)
            HStack(spacing: 2) {
                HudIconButton(
                    systemImage: "square.stack.3d.up",
                    size: 22,
                    iconSize: 11.5,
                    tint: isWritable ? .primary : .secondary.opacity(0.45),
                    isDisabled: !isWritable,
                    helpText: isWritable ? TroveL10n.t("hud.batch.stack_help", fallback: "创建叠放组 (⌘G)") : roReason,
                    a11yLabel: TroveL10n.t("hud.batch.stack_a11y", fallback: "创建叠放组")
                ) {
                    appState.createStackFromSelection()
                }

                HudIconButton(
                    systemImage: "rectangle.split.2x1",
                    size: 22,
                    iconSize: 11.5,
                    helpText: "\(TroveL10n.termCompare) (C)",
                    a11yLabel: TroveL10n.termCompare
                ) {
                    appState.openCompare()
                }

                HudIconButton(
                    systemImage: "square.grid.3x2",
                    size: 22,
                    iconSize: 11.5,
                    helpText: "\(TroveL10n.termSurvey) (N)",
                    a11yLabel: TroveL10n.termSurvey
                ) {
                    appState.openSurvey()
                }

                HudIconButton(
                    systemImage: "tray.and.arrow.down",
                    size: 22,
                    iconSize: 11.5,
                    helpText: TroveL10n.t("hud.batch.shelf_help", fallback: "加入暂存架 (B)"),
                    a11yLabel: TroveL10n.t("hud.batch.shelf_a11y", fallback: "加入暂存架")
                ) {
                    appState.toggleShelfForSelection()
                }
            }

            hudDivider

            HStack(spacing: 2) {
                HudIconButton(
                    systemImage: "pencil.and.list.clipboard",
                    size: 22,
                    iconSize: 11.5,
                    tint: isWritable ? .primary : .secondary.opacity(0.45),
                    isDisabled: !isWritable,
                    helpText: isWritable ? TroveL10n.t("hud.batch.rename_help", fallback: "批量重命名所选素材… (⇧⌘B)") : roReason,
                    a11yLabel: TroveL10n.t("hud.batch.rename_a11y", fallback: "批量重命名")
                ) {
                    appState.openBatchSheet(.batchRename)
                }

                HudIconButton(
                    systemImage: "square.and.arrow.up",
                    size: 22,
                    iconSize: 11.5,
                    tint: appState.isInPlaceOfflineReadOnly ? .secondary.opacity(0.45) : .primary,
                    isDisabled: appState.isInPlaceOfflineReadOnly,
                    helpText: appState.isInPlaceOfflineReadOnly
                        ? appState.readOnlyReasonMessage
                        : TroveL10n.t("hud.batch.export_help", fallback: "导出选中素材… (⇧⌘E)"),
                    a11yLabel: TroveL10n.t("hud.batch.export_a11y", fallback: "导出选中素材")
                ) {
                    appState.openExportSheet()
                }

                if appState.isICloudLibrary {
                    BottomBatchICloudDownloadButton(
                        appState: appState,
                        selectionState: appState.selectionState
                    )
                }

                if scope == .trash {
                    HudIconButton(
                        systemImage: "arrow.uturn.backward.circle",
                        size: 22,
                        iconSize: 12,
                        tint: isWritable ? .primary : .secondary.opacity(0.45),
                        isDisabled: !isWritable,
                        helpText: isWritable ? appState.restoreFromTrashActionTitle : roReason,
                        a11yLabel: appState.restoreFromTrashActionTitle
                    ) {
                        appState.restoreSelectedFromTrash()
                    }
                } else {
                    HudIconButton(
                        systemImage: appState.isInPlaceLibrary ? "eye.slash" : "trash",
                        size: 22,
                        iconSize: 11.5,
                        tint: isWritable ? .red : .secondary.opacity(0.45),
                        isDisabled: !isWritable,
                        helpText: isWritable ? appState.moveToTrashActionTitle : roReason,
                        a11yLabel: appState.moveToTrashActionTitle
                    ) {
                        appState.moveSelectedToTrash()
                    }
                }

                HudIconButton(
                    systemImage: "xmark.circle.fill",
                    size: 22,
                    iconSize: 12,
                    tint: .secondary,
                    helpText: TroveL10n.t("hud.batch.deselect", fallback: "取消选择"),
                    a11yLabel: TroveL10n.t("hud.batch.deselect", fallback: "取消选择")
                ) {
                    appState.clearSelection()
                }
            }
        }
    }

    private var hudDivider: some View {
        Rectangle()
            .fill(TroveGlassTokens.hairlineDivider)
            .frame(width: 1, height: 14)
            .accessibilityHidden(true)
    }

    private func appendTagSuggestion(_ tag: String) {
        var parts = quickTagDraft.split(whereSeparator: { $0 == "," || $0 == "，" }).map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
        if !parts.isEmpty && !quickTagDraft.hasSuffix(",") && !quickTagDraft.hasSuffix("，") {
            parts.removeLast()
        }
        parts.append(tag)
        quickTagDraft = parts.joined(separator: ", ") + ", "
    }

    private func commitBatchQuickTag() {
        let parsed = TroveFormat.parseTags(quickTagDraft)
        guard !parsed.isEmpty else { return }
        let ids = appState.selectedItemIds()
        appState.appendTags(parsed, toItemIds: ids)
        quickTagDraft = ""
        showQuickTagPopover = false
    }
}

private struct BottomBatchICloudDownloadButton: View {
    let appState: AppState
    @ObservedObject var selectionState: SelectionState
    @ViewState private var cloudOnlyIds: [String] = []

    var body: some View {
        let taskKey = "\(selectionState.selectionVersion)|\(appState.cloudOnlyCount)|\(appState.cloudItemResidencyById.count)"
        Group {
            if !cloudOnlyIds.isEmpty {
                HudIconButton(
                    systemImage: "icloud.and.arrow.down",
                    size: 22,
                    iconSize: 11.5,
                    tint: Color.accentColor,
                    helpText: TroveL10n.f("hud.batch.icloud_dl_help", fallback: "从 iCloud 下载选中的 %d 项仅云端素材", cloudOnlyIds.count),
                    a11yLabel: TroveL10n.t("hud.batch.icloud_dl_a11y", fallback: "下载选中的仅云端素材")
                ) {
                    let ids = cloudOnlyIds
                    Task { @MainActor in
                        _ = await appState.hydrateItems(ids: ids)
                    }
                }
            }
        }
        .task(id: taskKey) {
            let indices = selectionState.selectedItemIndices
            guard let lib = appState.libHandle, !indices.isEmpty else {
                if !cloudOnlyIds.isEmpty { cloudOnlyIds = [] }
                return
            }
            let residencyMap = appState.cloudItemResidencyById
            guard !residencyMap.isEmpty else {
                if !cloudOnlyIds.isEmpty { cloudOnlyIds = [] }
                return
            }
            let computed = await Task.detached(priority: .userInitiated) { () -> [String] in
                var out: [String] = []
                for idx in indices {
                    if Task.isCancelled { return [] }
                    if let iid = lib.itemId(itemIdx: idx), !iid.isEmpty,
                       residencyMap[iid]?.isCloudOnly == true
                    {
                        out.append(iid)
                    }
                }
                return out
            }.value
            guard !Task.isCancelled else { return }
            if cloudOnlyIds != computed {
                cloudOnlyIds = computed
            }
        }
    }
}

private struct HudIconButton: View {
    let systemImage: String
    var size: CGFloat = 22
    var iconSize: CGFloat = 11.5
    var tint: Color = .primary
    var isDisabled: Bool = false
    let helpText: String
    let a11yLabel: String
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: iconSize, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: size, height: size)
                .background(
                    (isHovered && !isDisabled) ? TroveGlassTokens.rowHoverFill : Color.clear,
                    in: Circle()
                )
                .contentShape(Circle())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle())
        .troveNoFocusRing()
        .disabled(isDisabled)
        .help(helpText)
        .accessibilityLabel(a11yLabel)
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }
}

// MARK: - Isolated Zoom HUD Slider

private struct ZoomSliderHUD: View {
    weak var wallView: MetalWallHostView?
    let layoutCols: Int
    let layoutRevision: UInt64
    let viewportWidth: Float
    let liveZoomCols: Int?
    let liveZoomNorm: Double?
    let gapX: Double
    let hudNamespace: Namespace.ID

    @ViewState private var sliderZoomNorm: Double = 0.5
    @ViewState private var isDragging = false

    private var colRange: ClosedRange<Int> {
        MetalWallHostView.columnRange(
            forViewportWidth: max(240.0, viewportWidth),
            gapX: Float(gapX)
        )
    }

    private var displayCols: Int {
        let range = colRange
        if isDragging {
            let fc = MetalWallHostView.floatCols(forNormalized: Float(sliderZoomNorm), range: range)
            return MetalWallHostView.nearestZoomRung(for: fc, in: range)
        }
        return liveZoomCols ?? min(range.upperBound, max(range.lowerBound, layoutCols))
    }

    private func syncSliderFromExternalState() {
        guard !isDragging else { return }
        let target = liveZoomNorm ?? MetalWallHostView.normalizedZoom(forCols: layoutCols, range: colRange)
        if abs(sliderZoomNorm - target) > 1e-4 {
            sliderZoomNorm = target
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            TroveGlassIconButton(
                systemImage: "minus",
                size: 20,
                iconSize: 10,
                iconWeight: .semibold,
                isCircular: true
            ) {
                wallView?.stepZoomColumns(1)
            }
            .help(TroveL10n.t("hud.zoom.out_help", fallback: "缩小卡片 / 增加列数 (⌘-)"))
            .accessibilityLabel(TroveL10n.t("hud.zoom.out_a11y", fallback: "缩小卡片"))

            Slider(
                value: $sliderZoomNorm,
                in: 0.0...1.0,
                onEditingChanged: { editing in
                    isDragging = editing
                    wallView?.setLiveZoomNormalized(Float(sliderZoomNorm), isEnded: !editing)
                }
            )
            .troveOnChange(of: sliderZoomNorm) { _, next in
                if isDragging {
                    wallView?.setLiveZoomNormalized(Float(next), isEnded: false)
                }
            }
            .troveOnChange(of: liveZoomNorm) { _, _ in
                syncSliderFromExternalState()
            }
            .troveOnChange(of: viewportWidth) { _, _ in
                syncSliderFromExternalState()
            }
            .troveOnChange(of: layoutCols) { _, _ in
                syncSliderFromExternalState()
            }
            .troveOnChange(of: layoutRevision) { _, _ in
                syncSliderFromExternalState()
            }
            .onAppear {
                syncSliderFromExternalState()
            }
            .controlSize(.small)
            .frame(width: 96)
            .troveNoFocusRing()
            .help(TroveL10n.t("hud.zoom.slider_help", fallback: "平滑缩放列数与卡片尺寸（双击列数复位默认）"))

            TroveGlassIconButton(
                systemImage: "plus",
                size: 20,
                iconSize: 10,
                iconWeight: .semibold,
                isCircular: true
            ) {
                wallView?.stepZoomColumns(-1)
            }
            .help(TroveL10n.t("hud.zoom.in_help", fallback: "放大卡片 / 减少列数 (⌘=)"))
            .accessibilityLabel(TroveL10n.t("hud.zoom.in_a11y", fallback: "放大卡片"))

            Text(TroveL10n.f("hud.zoom.cols", fallback: "%d 列", displayCols))
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 38, alignment: .trailing)
                .onTapGesture(count: 2) {
                    wallView?.resetZoomToDefault()
                }
                .help(TroveL10n.t("hud.zoom.cols_help", fallback: "当前每行列数（双击复位默认）"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .troveGlassCapsule(interactive: true)
        .troveGlassID("hud.zoom", in: hudNamespace)
    }
}

// MARK: - Semantic Search Floating Status Pill

struct SemanticSearchFloatingBar: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var models: AIModelManager
    @ObservedObject private var semantic: SemanticSearchEngine
    var availableWidth: CGFloat = 760

    @ViewState private var showExcludePopover = false
    @ViewState private var excludeDraft = ""
    @ViewState private var isExcludeHovered = false
    @ViewState private var isSensitivityHovered = false

    init(appState: AppState, availableWidth: CGFloat = 760) {
        self.appState = appState
        self.availableWidth = availableWidth
        self._models = ObservedObject(wrappedValue: appState.aiModels)
        self._semantic = ObservedObject(wrappedValue: appState.semanticEngine)
    }

    var body: some View {
        let canUseProminent = appState.matchedTotal > 0
        let maxBarWidth = max(240.0, availableWidth)

        return HStack(spacing: 6) {
            HStack(spacing: 5) {
                if appState.isSemanticSearching {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Color.accentColor)
                }
                Text(TroveL10n.t("hud.sem.title", fallback: "语义搜图"))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
            }
            .padding(.leading, 4)

            stripDivider

            if !models.isSemanticReady {
                if models.downloadProgress.isActive {
                    let p = models.downloadProgress
                    let pctText: String? = {
                        if p.totalBytes > 0 && !p.isOptimizingStage {
                            let pct = "\(Int((p.fraction * 100).rounded()))%"
                            if let q = p.queueStatusText {
                                return "\(pct) · \(q)"
                            }
                            return pct
                        }
                        return p.queueStatusText
                    }()

                    Text(p.friendlyPhaseTitle)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .layoutPriority(-1)

                    if p.totalBytes > 0 && !p.isOptimizingStage {
                        ProgressView(value: p.fraction)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                            .frame(width: 64)
                    } else {
                        ProgressView()
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                            .frame(width: 64)
                    }

                    if let pctText {
                        Text(pctText)
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Button(TroveL10n.t("action.cancel", fallback: "取消")) {
                        models.cancelDownload()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .troveNoFocusRing()
                    .help(TroveL10n.t("hud.sem.cancel_dl_help", fallback: "取消当前模型下载"))
                } else {
                    Text(TroveL10n.t("hud.sem.need_model", fallback: "需要本地语义模型"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(-1)

                    TroveGlassPillButton(
                        title: TroveL10n.t("hud.sem.install_model", fallback: "安装模型…"),
                        style: canUseProminent ? .accent : .subtle,
                        compact: true
                    ) {
                        appState.openAIStudio(tab: .models)
                    }
                }
            } else if semantic.indexedCount == 0 {
                if semantic.isBuilding {
                    let total = max(semantic.totalCandidates, semantic.indexedCount)
                    ProgressView(value: semantic.buildProgress)
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .frame(width: 64)
                    Text(total > 0
                        ? TroveL10n.f("hud.sem.indexing_n", fallback: "索引 %d/%d", semantic.indexedCount, total)
                        : TroveL10n.t("hud.sem.indexing", fallback: "正在建立索引…"))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(-1)
                    Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                        semantic.cancelBuild()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .troveNoFocusRing()
                    .help(TroveL10n.t("hud.sem.pause_build_help", fallback: "暂停分析并自动保留已完成进度"))
                } else {
                    Text(TroveL10n.t("hud.sem.not_indexed", fallback: "尚未建立语义索引"))
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .layoutPriority(-1)
                    TroveGlassPillButton(
                        title: TroveL10n.t("hud.sem.start_index", fallback: "开始分析"),
                        style: canUseProminent ? .accent : .subtle,
                        compact: true
                    ) {
                        semantic.buildIndex(appState: appState, packId: models.activeSemanticPackId)
                    }
                }
            } else {
                if let refIdx = appState.semanticReferenceItemIdx,
                   let refBrief = appState.libHandle?.itemBrief(itemIdx: refIdx)
                {
                    referenceChip(itemIdx: refIdx, brief: refBrief)
                    stripDivider
                }

                excludeButton

                stripDivider

                sensitivityMenu

                if semantic.isBuilding {
                    let total = max(semantic.totalCandidates, semantic.indexedCount)
                    stripDivider
                    HStack(spacing: 6) {
                        ProgressView(value: semantic.buildProgress)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                            .frame(width: 60)
                        Text(total > 0
                            ? "\(semantic.indexedCount)/\(total)"
                            : TroveL10n.t("hud.sem.updating", fallback: "更新中"))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                            semantic.cancelBuild()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .troveNoFocusRing()
                        .help(TroveL10n.t("hud.sem.pause_update_help", fallback: "暂停索引更新并自动保留已完成进度"))
                    }
                    .padding(.horizontal, 2)
                } else if hasActiveSemanticResults {
                    stripDivider
                    Text(TroveL10n.f("wall.section.item_count", fallback: "%d 项", appState.matchedTotal))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.horizontal, 2)
                }
            }

            stripDivider

            TroveGlassIconButton(
                systemImage: "xmark.circle.fill",
                size: 22,
                iconSize: 13,
                isCircular: true
            ) {
                appState.exitSemanticSearch()
            }
            .help(TroveL10n.t("hud.sem.exit", fallback: "退出语义搜索"))
            .accessibilityLabel(TroveL10n.t("hud.sem.exit", fallback: "退出语义搜索"))
        }
        .padding(.horizontal, 8)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .frame(maxWidth: maxBarWidth)
        .troveFilterBarGlassCapsule(interactive: true)
    }

    private var hasActiveSemanticResults: Bool {
        !appState.isSemanticSearching
            && (!appState.effectiveSemanticQueryText.isEmpty || appState.semanticReferenceItemIdx != nil)
            && appState.activeWhitelistIds != nil
    }

    private var stripDivider: some View {
        Rectangle()
            .fill(TroveGlassTokens.hairlineDivider)
            .frame(width: 1, height: 14)
            .accessibilityHidden(true)
    }

    private func referenceChip(itemIdx: UInt32, brief: ItemBrief) -> some View {
        let thumbPath = appState.libHandle?.thumbPath(itemIdx: itemIdx)
            ?? appState.libHandle?.originalPath(itemIdx: itemIdx)
        return HStack(spacing: 5) {
            AsyncItemThumbnailView(itemId: brief.id, path: thumbPath, maxPixel: 64)
                .frame(width: 18, height: 18)
                .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                )

            Text(brief.name)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 104)

            Button {
                appState.semanticReferenceItemIdx = nil
                appState.runSemanticSearch()
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .troveNoFocusRing()
            .help(TroveL10n.t("hud.sem.remove_ref", fallback: "移除参考图"))
            .accessibilityLabel(TroveL10n.t("hud.sem.remove_ref", fallback: "移除参考图"))
        }
        .padding(.leading, 3)
        .padding(.trailing, 6)
        .padding(.vertical, 2.5)
        .background(TroveGlassTokens.rowSelectedFill, in: Capsule())
    }

    private var excludeButton: some View {
        let negTrimmed = appState.semanticNegativeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasNeg = !negTrimmed.isEmpty

        return Button {
            excludeDraft = appState.semanticNegativeQuery
            showExcludePopover.toggle()
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: "minus.circle")
                    .font(.system(size: 11.5, weight: .medium))
                Text(hasNeg
                    ? TroveL10n.f("hud.sem.excl_fmt", fallback: "排除：%@", negTrimmed)
                    : TroveL10n.t("hud.sem.excl", fallback: "排除"))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .frame(maxWidth: 112)
            }
            .foregroundStyle(hasNeg ? Color.orange : Color.primary)
            .padding(.horizontal, 7)
            .padding(.vertical, 4)
            .background(
                hasNeg
                    ? Color.orange.opacity(isExcludeHovered ? 0.20 : 0.14)
                    : (isExcludeHovered ? TroveGlassTokens.rowHoverFill : Color.clear),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .onHover { isExcludeHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isExcludeHovered)
        .help(TroveL10n.t("hud.sem.excl_help", fallback: "设置不希望出现在结果中的画面元素"))
        .popover(isPresented: $showExcludePopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 10) {
                Text(TroveL10n.t("hud.sem.excl_title", fallback: "排除画面内容"))
                    .font(.headline)
                Text(TroveL10n.t("hud.sem.excl_desc", fallback: "输入不希望出现的元素或风格，例如：文字、黑白、水印"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TroveGlassTextField(
                    placeholder: TroveL10n.t("hud.sem.excl_ph", fallback: "输入排除词…"),
                    text: $excludeDraft,
                    leadingIcon: "minus.circle",
                    font: .callout,
                    showsClearButton: true,
                    autoFocusOnAppear: true,
                    onSubmit: { applyExcludeDraft() }
                )
                HStack {
                    if !appState.semanticNegativeQuery.isEmpty || !excludeDraft.isEmpty {
                        TroveGlassPillButton(title: TroveL10n.t("action.clear", fallback: "清除"), style: .subtle, compact: true) {
                            excludeDraft = ""
                            appState.semanticNegativeQuery = ""
                            showExcludePopover = false
                            appState.runSemanticSearch()
                        }
                    }
                    Spacer()
                    TroveGlassPillButton(title: TroveL10n.t("common.apply", fallback: "应用"), style: .accent, compact: true) {
                        applyExcludeDraft()
                    }
                }
            }
            .padding(14)
            .frame(width: 268)
            .troveGlassPanel(edge: .floating)
        }
    }

    private func applyExcludeDraft() {
        appState.semanticNegativeQuery = excludeDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        showExcludePopover = false
        appState.runSemanticSearch()
    }

    private var sensitivityMenu: some View {
        Menu {
            ForEach(SemanticSensitivity.allCases) { sens in
                Button {
                    appState.semanticSensitivity = sens
                    appState.runSemanticSearch()
                } label: {
                    if appState.semanticSensitivity == sens {
                        Label(sens.label, systemImage: "checkmark")
                    } else {
                        Text(sens.label)
                    }
                }
            }
        } label: {
            HStack(spacing: 3.5) {
                Image(systemName: "scope")
                    .font(.system(size: 11.5, weight: .medium))
                Text(appState.semanticSensitivity.label)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 4)
            .background(isSensitivityHovered ? TroveGlassTokens.rowHoverFill : Color.clear, in: Capsule())
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .troveNoFocusRing()
        .fixedSize()
        .onHover { isSensitivityHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isSensitivityHovered)
        .help(TroveL10n.t("hud.sem.sens_help", fallback: "调整语义匹配范围"))
    }
}
