import SwiftUI

struct IntelligencePopoverView: View {
    @ObservedObject var appState: AppState
    let onDismiss: () -> Void

    @ObservedObject private var models: AIModelManager
    @ObservedObject private var semantic: SemanticSearchEngine
    @ObservedObject private var face: FaceRecognitionEngine
    @ObservedObject private var vision: VisionIntelligence
    @ObservedObject private var culling: SmartCullingEngine
    @ObservedObject private var vlm: LocalVLMHub
    @ObservedObject private var scheduler: TroveBackgroundScheduler

    init(appState: AppState, onDismiss: @escaping () -> Void = {}) {
        self.appState = appState
        self.onDismiss = onDismiss
        self._models = ObservedObject(wrappedValue: appState.aiModels)
        self._semantic = ObservedObject(wrappedValue: appState.semanticEngine)
        self._face = ObservedObject(wrappedValue: appState.faceEngine)
        self._vision = ObservedObject(wrappedValue: appState.vision)
        self._culling = ObservedObject(wrappedValue: SmartCullingEngine.shared)
        self._vlm = ObservedObject(wrappedValue: LocalVLMHub.shared)
        self._scheduler = ObservedObject(wrappedValue: TroveBackgroundScheduler.shared)
    }

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    private var activeTaskCount: Int {
        AIActivityBanner.activeTaskCount(
            models: models,
            semantic: semantic,
            face: face,
            vision: vision,
            culling: culling,
            vlm: vlm
        )
    }

    private var hasActivityBanner: Bool {
        AIActivityBanner.hasContent(
            models: models,
            semantic: semantic,
            face: face,
            vision: vision,
            culling: culling,
            vlm: vlm
        )
    }

    private var showColdStartGuide: Bool {
        !hasActivityBanner
            && models.missingRecommendedPackIds.count >= AIModelManager.recommendedPackIds.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            headerSection
                .padding(.horizontal, 14)
                .padding(.vertical, 12)

            TroveGlassDivider(inset: 12)

            if hasActivityBanner {
                AIActivityBanner(appState: appState, style: .compact)
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
            } else if showColdStartGuide {
                coldStartCard
                    .padding(.horizontal, 12)
                    .padding(.top, 10)
            }

            VStack(spacing: 3) {
                semanticRow
                ocrRow
                cullingRow
                peopleRow
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 8)

            TroveGlassDivider(inset: 12)

            PopoverFooterActionRow(
                title: "打开智能中心…",
                shortcut: "⌥⌘A",
                animationsEnabled: animationsEnabled
            ) {
                onDismiss()
                appState.openAIStudio(tab: .overview)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
        }
        .frame(width: 340)
        .troveGlassPanel(edge: .floating)
        .onAppear {
            models.refreshStatus()
            culling.ensureLoaded(for: appState.libraryPath)
            vlm.ensureLoaded(for: appState.libraryPath)
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "sparkles")
                    .font(.system(size: 13, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(activeTaskCount > 0 ? Color.accentColor : Color.secondary)
                Text("本地智能")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(.primary)
            }

            Spacer(minLength: 8)

            if scheduler.throttleLevel == .paused {
                AIStatusBadge("高温暂停", style: .warning)
            } else if activeTaskCount > 0 {
                HStack(spacing: 5) {
                    ProgressView()
                        .controlSize(.mini)
                    Text("处理中 · \(activeTaskCount) 项")
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .foregroundStyle(Color.accentColor)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.accentColor.opacity(0.12), in: Capsule())
            } else if models.downloadProgress.error != nil {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(.orange)
                    Text("安装未完成")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.orange.opacity(0.12), in: Capsule())
            } else {
                Text("全本地离线")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    // MARK: - Cold Start Card (Single Primary CTA)

    private var coldStartCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 2.5) {
                Text("安装本地推荐模型")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(TroveL10n.t("intelligence.popover.cold_desc", fallback: "在本机 Mac 上离线运行，开启语义搜图与人物识别"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            TroveGlassPillButton(
                title: "一键安装推荐模型（约 \(models.missingRecommendedEstimatedMB) MB）",
                systemImage: "arrow.down.circle",
                style: .accent,
                fillWidth: true,
                compact: false
            ) {
                models.startInstallQueue(models.missingRecommendedPackIds)
            }
            .accessibilityLabel("一键安装语义与人脸推荐本地模型")
        }
        .padding(11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .troveRecessedWell(cornerRadius: TroveGlassTokens.cardRadius)
    }

    // MARK: - Compact Capability Rows

    private var semanticRow: some View {
        let hasLib = appState.libHandle != nil
        let isReady = models.isSemanticReady
        let isActive = appState.isSemanticInputActive
        let isMismatch = semantic.isModelMismatch(activePackId: models.activeSemanticPackId)

        let subtitle: String = {
            if isActive { return "已开启语义模式 · 再次点击返回" }
            if !hasLib { return "未打开资源库" }
            if !isReady { return "未安装模型" }
            if semantic.isBuilding { return "正在建立索引 · 详见上方进度" }
            if isMismatch { return "已切换模型 · 待重新分析" }
            return "已索引 \(TroveFormat.count(semantic.indexedCount)) / \(TroveFormat.count(appState.aliveCount)) 项"
        }()

        let rowDisabled = !hasLib && isReady

        return PopoverCapabilityRow(
            symbol: "sparkle.magnifyingglass",
            title: "画面语义搜图",
            subtitle: subtitle,
            isActive: isActive,
            isDisabled: rowDisabled,
            animationsEnabled: animationsEnabled,
            onPrimaryTap: {
                if !isReady {
                    onDismiss()
                    appState.openAIStudio(tab: .models)
                } else if hasLib {
                    appState.toggleSearchMode()
                    onDismiss()
                }
            }
        ) {
            if isActive {
                PopoverKeycapBadge("⇧⌘S", highlighted: true)
            } else if !isReady && !models.downloadProgress.isActive {
                TroveGlassPillButton(title: "安装", style: .subtle, compact: true) {
                    onDismiss()
                    appState.openAIStudio(tab: .models)
                }
                .fixedSize()
            } else if isReady && hasLib && !semantic.isBuilding
                && (semantic.indexedCount < appState.aliveCount || isMismatch)
            {
                TroveGlassPillButton(
                    title: isMismatch ? "重扫" : (semantic.indexedCount == 0 ? "索引" : "更新"),
                    style: .subtle,
                    compact: true
                ) {
                    semantic.buildIndex(
                        appState: appState,
                        packId: models.activeSemanticPackId,
                        forceRebuild: isMismatch
                    )
                }
                .fixedSize()
            } else {
                PopoverKeycapBadge("⇧⌘S", highlighted: false)
            }
        }
    }

    private var ocrRow: some View {
        let hasLib = appState.libHandle != nil
        let ocrCount = appState.extendedMeta.ocrCache.count

        let subtitle: String = {
            if !hasLib { return "未打开资源库" }
            if vision.isIndexingOCR { return "正在识别文字 · 详见上方进度" }
            return "已识别 \(TroveFormat.count(ocrCount)) 项 · 并发原图高精"
        }()

        return PopoverCapabilityRow(
            symbol: "text.viewfinder",
            title: "图内文字识别 (OCR)",
            subtitle: subtitle,
            isActive: false,
            isDisabled: false,
            animationsEnabled: animationsEnabled,
            onPrimaryTap: {
                onDismiss()
                appState.openAIStudio(tab: .overview)
            }
        ) {
            if vision.isIndexingOCR {
                TroveGlassPillButton(title: "暂停", style: .subtle, compact: true) {
                    vision.cancelOCR()
                }
                .fixedSize()
            } else {
                TroveGlassPillButton(title: "扫描", style: .subtle, isDisabled: !hasLib, compact: true) {
                    vision.runOCR(appState: appState, allLibrary: true)
                }
                .fixedSize()
            }
        }
    }

    private var cullingRow: some View {
        let hasLib = appState.libHandle != nil
        let subtitle: String = {
            if !hasLib { return "未打开资源库" }
            if culling.isAnalyzing { return "正在分析美学与清晰度…" }
            if culling.analyzedCount > 0 {
                return "已评 \(TroveFormat.count(culling.analyzedCount)) 项 · 连拍 \(culling.burstGroups.count) 组 · 闭眼 \(culling.closedEyesCount)"
            }
            return "0 MB 系统内置 · 美学 / 闭眼 / 模糊 / 最佳帧"
        }()

        return PopoverCapabilityRow(
            symbol: "wand.and.stars",
            title: "AI 辅助审片",
            subtitle: subtitle,
            isActive: false,
            isDisabled: !hasLib,
            animationsEnabled: animationsEnabled,
            onPrimaryTap: {
                onDismiss()
                appState.openAIStudio(tab: .overview)
            }
        ) {
            if culling.isAnalyzing {
                TroveGlassPillButton(title: "暂停", style: .subtle, compact: true) {
                    culling.cancelAnalysis()
                }
                .fixedSize()
            } else {
                TroveGlassPillButton(title: "审片", style: .subtle, isDisabled: !hasLib, compact: true) {
                    culling.analyzeLibrary(appState: appState, allLibrary: false)
                }
                .fixedSize()
            }
        }
    }

    private var peopleRow: some View {
        let hasLib = appState.libHandle != nil
        let isReady = models.isFaceReady
        let isActive = appState.scope == .people
        let isMismatch = face.isModelMismatch(activePackId: models.activeFacePackId)
        let hasData = face.scannedItemsCount > 0 || face.totalFaces > 0

        let subtitle: String = {
            if !hasLib { return "未打开资源库" }
            if !isReady { return "未安装模型" }
            if face.isScanning { return "正在识别人物 · 详见上方进度" }
            if isMismatch { return "已切换模型 · 待重新识别" }
            if face.visiblePeopleCount > 0 || face.totalFaces > 0 {
                return "\(TroveFormat.count(face.visiblePeopleCount)) 位人物 · \(TroveFormat.count(face.totalFaces)) 张人脸"
            }
            return "按人物整理与浏览照片"
        }()

        let rowDisabled = !hasLib && isReady

        return PopoverCapabilityRow(
            symbol: "person.2",
            title: "人物识别",
            subtitle: subtitle,
            isActive: isActive,
            isDisabled: rowDisabled,
            animationsEnabled: animationsEnabled,
            onPrimaryTap: {
                if !isReady {
                    onDismiss()
                    appState.openAIStudio(tab: .models)
                } else if hasLib {
                    appState.setScope(.people)
                    onDismiss()
                }
            }
        ) {
            if !isReady && !models.downloadProgress.isActive {
                TroveGlassPillButton(title: "安装", style: .subtle, compact: true) {
                    onDismiss()
                    appState.openAIStudio(tab: .models)
                }
                .fixedSize()
            } else if isReady && hasLib && !face.isScanning && (!hasData || isMismatch) {
                TroveGlassPillButton(
                    title: isMismatch ? "重扫" : "扫描",
                    style: .subtle,
                    compact: true
                ) {
                    face.scanLibrary(appState: appState, forceRescan: isMismatch)
                }
                .fixedSize()
            } else {
                HStack(spacing: 4) {
                    if face.visiblePeopleCount > 0 {
                        Text("\(face.visiblePeopleCount)")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                    }
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .fixedSize()
            }
        }
    }
}

// MARK: - Popover Subcomponents

private struct PopoverKeycapBadge: View {
    let text: String
    var highlighted: Bool = false

    init(_ text: String, highlighted: Bool = false) {
        self.text = text
        self.highlighted = highlighted
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11, weight: .medium).monospaced())
            .foregroundStyle(highlighted ? Color.accentColor : Color.secondary.opacity(0.80))
            .fixedSize()
    }
}

private struct PopoverCapabilityRow<Trailing: View>: View {
    let symbol: String
    let title: String
    let subtitle: String
    let isActive: Bool
    let isDisabled: Bool
    let animationsEnabled: Bool
    let onPrimaryTap: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    @ViewState private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
        let iconWellShape = RoundedRectangle(cornerRadius: 7, style: .continuous)

        let bgColor: Color = {
            if isActive {
                return TroveGlassTokens.rowSelectedFill
            }
            if isHovered && !isDisabled {
                return TroveGlassTokens.rowHoverFill
            }
            return .clear
        }()

        HStack(alignment: .center, spacing: 10) {
            Button(action: onPrimaryTap) {
                HStack(alignment: .center, spacing: 10) {
                    ZStack {
                        iconWellShape
                            .fill(isActive ? Color.accentColor.opacity(0.15) : TroveGlassTokens.recessedWellFill)
                        Image(systemName: symbol)
                            .font(.system(size: 13.5, weight: .medium))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(isActive ? Color.accentColor : Color.secondary)
                    }
                    .frame(width: 28, height: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(title)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        Text(subtitle)
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .troveNoFocusRing()
            .disabled(isDisabled)
            .accessibilityLabel("\(title)，\(subtitle)")

            trailing()
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(bgColor, in: shape)
        .opacity(isDisabled ? 0.48 : 1.0)
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
    }
}

private struct PopoverFooterActionRow: View {
    let title: String
    let shortcut: String
    let animationsEnabled: Bool
    let action: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)

        Button(action: action) {
            HStack(alignment: .center, spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.system(size: 12.5, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isHovered ? Color.primary : Color.secondary)
                    .frame(width: 18)

                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                PopoverKeycapBadge(shortcut, highlighted: false)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(isHovered ? TroveGlassTokens.rowHoverFill : Color.clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .accessibilityLabel(title)
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
    }
}
