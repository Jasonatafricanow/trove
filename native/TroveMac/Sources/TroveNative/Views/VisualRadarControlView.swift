import AppKit
import SwiftUI

/// Preset profiles matching `VisualRadarWeights` static recipes.
enum VisualRadarPreset: String, CaseIterable, Identifiable, Sendable {
    case balanced
    case subjectFocus
    case layoutFocus
    case paletteFocus

    var id: String { rawValue }

    var weights: VisualRadarWeights {
        switch self {
        case .balanced: return .balanced
        case .subjectFocus: return .subjectFocus
        case .layoutFocus: return .layoutFocus
        case .paletteFocus: return .paletteFocus
        }
    }

    var title: String {
        switch self {
        case .balanced:
            return TroveL10n.t("visual_radar.preset.balanced", fallback: "均衡融合")
        case .subjectFocus:
            return TroveL10n.t("visual_radar.preset.subject", fallback: "重主体语义")
        case .layoutFocus:
            return TroveL10n.t("visual_radar.preset.layout", fallback: "重构图版式")
        case .paletteFocus:
            return TroveL10n.t("visual_radar.preset.palette", fallback: "重色彩搭配")
        }
    }

    var systemImage: String {
        switch self {
        case .balanced: return "slider.horizontal.3"
        case .subjectFocus: return "sparkles"
        case .layoutFocus: return "viewfinder"
        case .paletteFocus: return "paintpalette"
        }
    }

    func matches(_ w: VisualRadarWeights) -> Bool {
        let a = weights.normalized
        let b = w.normalized
        return abs(a.semantic - b.semantic) < 0.025
            && abs(a.composition - b.composition) < 0.025
            && abs(a.color - b.color) < 0.025
    }
}

/// Lightweight persistence helper for the user's preferred Multi-Dimensional Visual Radar weights.
enum VisualRadarWeightsStore {
    private static let defaultsKey = "trove.v095.visualRadarWeights"

    static func load() -> VisualRadarWeights {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode(VisualRadarWeights.self, from: data)
        else {
            return .balanced
        }
        return decoded
    }

    static func save(_ weights: VisualRadarWeights) {
        if let data = try? JSONEncoder().encode(weights) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

/// Panel mode inside `VisualRadarControlView`: 3-axis Radar vs Positive/Negative Visual Recipe (`w₁·A + w₂·B - w₃·C`).
enum VisualRadarPanelMode: String, CaseIterable, Identifiable, Sendable {
    case radar
    case recipe

    var id: String { rawValue }

    var title: String {
        switch self {
        case .radar:
            return TroveL10n.t("visual_radar.mode.radar", fallback: "多维雷达")
        case .recipe:
            return TroveL10n.t("visual_radar.mode.recipe", fallback: "视觉配方")
        }
    }
}

/// Interactive Multi-Dimensional Visual Radar & Positive/Negative Visual Recipe tuning control.
/// Fuses Subject Semantics (SigLIP 2) × Composition/Layout (FeaturePrint Rev 2) × Palette (OKLab),
/// plus Rust `TroveVecIndexHandle.recipeSearch` (`w₁·A + w₂·B - w₃·C` + text concept overlay).
/// Designed for pure-CLT macOS 15+ builds (uses `@ViewState`, grounded Inspector/Popover craft).
struct VisualRadarControlView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var semanticEngine: SemanticSearchEngine
    @ObservedObject var vision: VisionIntelligence
    @ObservedObject var aiModels: AIModelManager
    @ObservedObject private var recipeStore: VisualRecipeSessionStore
    let itemIdx: UInt32
    let aiAllowed: Bool
    var isPopover: Bool = false
    let onSearch: (VisualRadarWeights) -> Void

    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.troveShouldPersistPreferences) private var shouldPersistPreferences

    @ViewState private var panelMode: VisualRadarPanelMode = .radar
    @ViewState private var weights: VisualRadarWeights = VisualRadarWeightsStore.load()

    init(
        appState: AppState,
        semanticEngine: SemanticSearchEngine,
        vision: VisionIntelligence,
        aiModels: AIModelManager,
        itemIdx: UInt32,
        aiAllowed: Bool,
        isPopover: Bool = false,
        onSearch: @escaping (VisualRadarWeights) -> Void
    ) {
        self.appState = appState
        self.semanticEngine = semanticEngine
        self.vision = vision
        self.aiModels = aiModels
        self._recipeStore = ObservedObject(wrappedValue: appState.visualRecipe)
        self.itemIdx = itemIdx
        self.aiAllowed = aiAllowed
        self.isPopover = isPopover
        self.onSearch = onSearch
    }

    private var normalized: (semantic: Float, composition: Float, color: Float) {
        weights.normalized
    }

    private var semanticPct: Int {
        Int((normalized.semantic * 100).rounded())
    }

    private var compositionPct: Int {
        Int((normalized.composition * 100).rounded())
    }

    private var colorPct: Int {
        max(0, 100 - semanticPct - compositionPct)
    }

    private var isSemanticAvailable: Bool {
        aiModels.isSemanticReady && semanticEngine.indexedCount >= 2
    }

    private var isCompositionAvailable: Bool {
        vision.indexedPrintCount >= 2
    }

    private var isBalancedDefault: Bool {
        VisualRadarPreset.balanced.matches(weights)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if isPopover {
                popoverHeader
            }

            modeSwitcher

            if panelMode == .radar {
                presetGrid
                proportionBar
                slidersWell
                readinessHintIfNeeded
                actionRow
            } else {
                recipeSection
            }
        }
        .controlSize(.small)
        .troveOnChange(of: weights) { _, next in
            if shouldPersistPreferences {
                VisualRadarWeightsStore.save(next)
            }
        }
    }

    private var modeSwitcher: some View {
        Picker(TroveL10n.t("visual_radar.mode_picker", fallback: "检索模式"), selection: $panelMode) {
            ForEach(VisualRadarPanelMode.allCases) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .labelsHidden()
        .pickerStyle(.segmented)
        .accessibilityLabel(TroveL10n.t("visual_radar.mode_picker", fallback: "检索模式"))
    }

    // MARK: - Popover Header

    private var popoverHeader: some View {
        HStack(spacing: 8) {
            Label(
                panelMode == .radar
                    ? TroveL10n.t("visual_radar.title", fallback: "多维视觉雷达")
                    : TroveL10n.t("visual_recipe.title", fallback: "正负向视觉配方"),
                systemImage: panelMode == .radar ? "scope" : "plus.forwardslash.minus"
            )
            .font(.headline)
            .foregroundStyle(.primary)

            Spacer(minLength: 4)

            if panelMode == .radar && !isBalancedDefault {
                Button(TroveL10n.t("visual_radar.reset", fallback: "重置")) {
                    applyWeights(.balanced)
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .help(TroveL10n.t("visual_radar.reset_help", fallback: "恢复默认均衡权重（50% · 30% · 20%）"))
            } else if panelMode == .recipe && recipeStore.hasActiveTerms {
                Button(TroveL10n.t("visual_recipe.clear_btn", fallback: "清空"), role: .destructive) {
                    recipeStore.clear()
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color.accentColor)
                .help(TroveL10n.t("visual_recipe.clear_help", fallback: "清空视觉配方中的所有参考素材与叠加词"))
            }
        }
    }

    // MARK: - 4 Preset Buttons

    private var presetGrid: some View {
        let cols = [
            GridItem(.flexible(minimum: 84), spacing: 4),
            GridItem(.flexible(minimum: 84), spacing: 4),
        ]
        return LazyVGrid(columns: cols, spacing: 4) {
            ForEach(VisualRadarPreset.allCases) { preset in
                let isSelected = preset.matches(weights)
                Button {
                    applyWeights(preset.weights)
                } label: {
                    Label(preset.title, systemImage: preset.systemImage)
                        .font(.caption.weight(isSelected ? .semibold : .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(
                            isSelected ? Color.accentColor.opacity(0.14) : TroveGlassTokens.recessedWellFill,
                            in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                .strokeBorder(
                                    isSelected
                                        ? Color.accentColor.opacity(contrast == .increased ? 0.85 : 0.45)
                                        : (contrast == .increased ? Color.primary.opacity(0.28) : Color.clear),
                                    lineWidth: isSelected || contrast == .increased ? 1 : 0
                                )
                        )
                        .contentShape(RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                .help(preset.title)
            }
        }
    }

    // MARK: - Visual Proportion Bar

    private var proportionBar: some View {
        let norm = normalized
        return GeometryReader { geo in
            let totalW = max(1, geo.size.width)
            let gap: CGFloat = 2
            let activeSegments = [norm.semantic, norm.composition, norm.color].filter { $0 > 0.005 }.count
            let usableW = max(1, totalW - CGFloat(max(0, activeSegments - 1)) * gap)

            HStack(spacing: gap) {
                if norm.semantic > 0.005 {
                    Capsule(style: .continuous)
                        .fill(Color.accentColor)
                        .frame(width: max(4, usableW * CGFloat(norm.semantic)))
                }
                if norm.composition > 0.005 {
                    Capsule(style: .continuous)
                        .fill(Color.indigo)
                        .frame(width: max(4, usableW * CGFloat(norm.composition)))
                }
                if norm.color > 0.005 {
                    Capsule(style: .continuous)
                        .fill(Color.orange)
                        .frame(width: max(4, usableW * CGFloat(norm.color)))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 6)
        .accessibilityHidden(true)
    }

    // MARK: - 3-Axis Weight Sliders

    private var slidersWell: some View {
        VStack(alignment: .leading, spacing: 8) {
            weightSliderRow(
                title: TroveL10n.t("visual_radar.axis.semantic", fallback: "主体语义"),
                engineBadge: "SigLIP 2",
                tint: Color.accentColor,
                percent: semanticPct,
                value: Binding(
                    get: { Double(weights.semantic) },
                    set: { weights.semantic = Float($0) }
                ),
                accessibilityLabel: TroveL10n.t("visual_radar.axis.semantic_a11y", fallback: "主体语义权重")
            )

            weightSliderRow(
                title: TroveL10n.t("visual_radar.axis.composition", fallback: "构图版式"),
                engineBadge: "FeaturePrint",
                tint: Color.indigo,
                percent: compositionPct,
                value: Binding(
                    get: { Double(weights.composition) },
                    set: { weights.composition = Float($0) }
                ),
                accessibilityLabel: TroveL10n.t("visual_radar.axis.composition_a11y", fallback: "构图版式权重")
            )

            weightSliderRow(
                title: TroveL10n.t("visual_radar.axis.color", fallback: "色彩搭配"),
                engineBadge: "OKLab",
                tint: Color.orange,
                percent: colorPct,
                value: Binding(
                    get: { Double(weights.color) },
                    set: { weights.color = Float($0) }
                ),
                accessibilityLabel: TroveL10n.t("visual_radar.axis.color_a11y", fallback: "色彩搭配权重")
            )
        }
        .padding(8)
        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
    }

    private func weightSliderRow(
        title: String,
        engineBadge: String,
        tint: Color,
        percent: Int,
        value: Binding<Double>,
        accessibilityLabel: String
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 4) {
                Circle()
                    .fill(tint)
                    .frame(width: 8, height: 8)
                    .accessibilityHidden(true)

                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(engineBadge)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text("\(percent)%")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.primary)
                    .frame(minWidth: 36, alignment: .trailing)
            }

            Slider(value: value, in: 0.0...1.0, step: 0.05)
                .tint(tint)
                .disabled(!aiAllowed)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityValue("\(percent)%")
        }
    }

    // MARK: - Readiness & Privacy Hints

    @ViewBuilder
    private var readinessHintIfNeeded: some View {
        if !aiAllowed {
            Text(TroveL10n.t(
                "visual_radar.privacy_blocked",
                fallback: "受文件夹隐私边界限制，已禁止对该素材执行多维视觉雷达检索。"
            ))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        } else if !isSemanticAvailable && !isCompositionAvailable {
            Text(TroveL10n.t(
                "visual_radar.fallback_oklab_hint",
                fallback: "当前将使用 OKLab 色彩通道检索；在智能中心建立语义或构图索引后可解锁全三轴融合。"
            ))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        } else if !isSemanticAvailable {
            Text(TroveL10n.t(
                "visual_radar.fallback_no_semantic_hint",
                fallback: "尚未建立 SigLIP 2 语义索引，将自动按构图与色彩通道比例加权融合。"
            ))
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    // MARK: - Action Row

    private var actionRow: some View {
        HStack(spacing: 8) {
            TroveGlassPillButton(
                title: TroveL10n.t("visual_radar.search_btn", fallback: "按雷达权重检索"),
                systemImage: "scope",
                style: .accent,
                isDisabled: !aiAllowed,
                fillWidth: true,
                compact: false
            ) {
                onSearch(weights)
            }
            .help(aiAllowed
                ? TroveL10n.f(
                    "visual_radar.search_help",
                    fallback: "融合语义 %lld%% · 构图 %lld%% · 色彩 %lld%% 查找相似素材",
                    semanticPct,
                    compositionPct,
                    colorPct
                )
                : TroveL10n.t("visual_radar.privacy_blocked", fallback: "受文件夹隐私边界限制，已禁止对该素材执行多维视觉雷达检索。"))

            if !isPopover && !isBalancedDefault {
                TroveGlassPillButton(
                    title: TroveL10n.t("visual_radar.reset", fallback: "重置"),
                    style: .subtle,
                    isDisabled: !aiAllowed,
                    compact: false
                ) {
                    applyWeights(.balanced)
                }
                .help(TroveL10n.t("visual_radar.reset_help", fallback: "恢复默认均衡权重（50% · 30% · 20%）"))
            }
        }
    }

    private func applyWeights(_ next: VisualRadarWeights) {
        if reduceMotion || !appState.displayOptions.enableAnimations {
            weights = next
        } else {
            withAnimation(.easeInOut(duration: 0.16)) {
                weights = next
            }
        }
    }

    // MARK: - Positive / Negative Visual Recipe (`w₁·A + w₂·B - w₃·C`)

    private var recipeSection: some View {
        let multiSelCount = appState.selectedItemIndices.count

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Button {
                    appState.addItemToVisualRecipe(itemIdx: itemIdx, positive: true, defaultWeight: 1.0)
                } label: {
                    Label(TroveL10n.t("visual_recipe.add_pos", fallback: "+ 加入正向"), systemImage: "plus.circle.fill")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!aiAllowed)
                .help(TroveL10n.t("visual_recipe.add_pos_help", fallback: "将当前素材加入正向参考（+A，增强相似特征）"))

                Button {
                    appState.addItemToVisualRecipe(itemIdx: itemIdx, positive: false, defaultWeight: 0.8)
                } label: {
                    Label(TroveL10n.t("visual_recipe.add_neg", fallback: "- 加入负向"), systemImage: "minus.circle.fill")
                        .font(.caption.weight(.medium))
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!aiAllowed)
                .help(TroveL10n.t("visual_recipe.add_neg_help", fallback: "将当前素材加入负向参考（-C，排除该类特征）"))
            }

            if multiSelCount > 1 {
                Button {
                    appState.addSelectedItemsToVisualRecipe(positive: true)
                } label: {
                    Label(
                        TroveL10n.f("visual_recipe.add_multi", fallback: "批量加入已选 %d 项为正向参考", min(8, multiSelCount)),
                        systemImage: "square.stack.3d.up"
                    )
                    .font(.caption2.weight(.medium))
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            if !recipeStore.formulaSummary.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "function")
                        .font(.caption2)
                        .foregroundStyle(Color.accentColor)
                    Text(recipeStore.formulaSummary)
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 4)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Color.accentColor.opacity(0.09), in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
            }

            VStack(alignment: .leading, spacing: 8) {
                if recipeStore.entries.isEmpty {
                    Text(TroveL10n.t(
                        "visual_recipe.empty_hint",
                        fallback: "组合多张参考图（如 +A +B -C）调节正负权重，还可叠加文本语义词一键反查全库。"
                    ))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                } else {
                    let letters = ["A", "B", "C", "D", "E", "F", "G", "H"]
                    ForEach(Array(recipeStore.entries.enumerated()), id: \.element.id) { idx, entry in
                        recipeEntryRow(
                            entry: entry,
                            symbol: idx < letters.count ? letters[idx] : "#\(idx + 1)"
                        )
                    }
                }
            }
            .padding(8)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)

            VStack(alignment: .leading, spacing: 6) {
                TextField(
                    TroveL10n.t("visual_recipe.text_ph", fallback: "可选叠加语义词（如：暖阳、极简留白）"),
                    text: $recipeStore.textOverlay
                )
                .textFieldStyle(.roundedBorder)
                .font(.caption)
                .accessibilityLabel(TroveL10n.t("visual_recipe.text_a11y", fallback: "视觉配方叠加文本词"))

                if !recipeStore.textOverlay.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    HStack(spacing: 6) {
                        Text(TroveL10n.t("visual_recipe.text_weight", fallback: "文本权重"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Slider(
                            value: Binding(
                                get: { Double(recipeStore.textWeight) },
                                set: { recipeStore.textWeight = Float($0) }
                            ),
                            in: 0.0...1.0,
                            step: 0.05
                        )
                        .accessibilityLabel(TroveL10n.t("visual_recipe.text_weight", fallback: "文本权重"))
                        Text(String(format: "+%.2f", recipeStore.textWeight))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .frame(width: 36, alignment: .trailing)
                    }
                }

                Toggle(
                    TroveL10n.t("visual_recipe.exclude_self", fallback: "结果中排除参考图自身"),
                    isOn: $recipeStore.excludeInputItems
                )
                .toggleStyle(.checkbox)
                .font(.caption2)
            }

            if !isSemanticAvailable {
                Text(TroveL10n.t(
                    "visual_recipe.need_semantic_hint",
                    fallback: "视觉配方基于 Rust mmap 向量索引运行，请先在智能中心建立语义索引。"
                ))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            HStack(spacing: 8) {
                TroveGlassPillButton(
                    title: recipeStore.isSearching
                        ? TroveL10n.t("visual_recipe.searching_btn", fallback: "配方检索中…")
                        : TroveL10n.t("visual_recipe.search_btn", fallback: "按视觉配方反查全库"),
                    systemImage: "sparkles",
                    style: .accent,
                    isDisabled: !isSemanticAvailable || !recipeStore.hasActiveTerms || recipeStore.isSearching,
                    fillWidth: true,
                    compact: false
                ) {
                    appState.runVisualRecipeSearch()
                }
                .help(TroveL10n.t("visual_recipe.search_help", fallback: "执行正负向向量线性组合并检索全库最匹配素材"))

                if !isPopover && recipeStore.hasActiveTerms {
                    TroveGlassPillButton(
                        title: TroveL10n.t("visual_recipe.clear_btn", fallback: "清空"),
                        style: .subtle,
                        isDisabled: recipeStore.isSearching,
                        compact: false
                    ) {
                        recipeStore.clear()
                    }
                    .help(TroveL10n.t("visual_recipe.clear_help", fallback: "清空视觉配方中的所有参考素材与叠加词"))
                }
            }
        }
    }

    private func recipeEntryRow(entry: VisualRecipeEntry, symbol: String) -> some View {
        let signTint: Color = entry.isPositive ? Color.accentColor : Color.orange
        let formattedWeight = String(format: "%@%.1f", entry.isPositive ? "+" : "-", entry.magnitude)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                VisualRecipeThumbView(thumbPath: entry.thumbPath)

                Button {
                    recipeStore.setSign(itemId: entry.itemId, positive: !entry.isPositive)
                } label: {
                    Text("\(entry.isPositive ? "+" : "-")\(symbol)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .foregroundStyle(signTint)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(signTint.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("visual_recipe.toggle_sign_help", fallback: "切换正向 (+) / 负向 (-) 参考极性"))
                .accessibilityLabel(TroveL10n.f("visual_recipe.toggle_sign_a11y", fallback: "切换 %@ 的正向或负向极性", entry.displayName))

                Text(entry.displayName)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                Text(formattedWeight)
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(signTint)
                    .frame(minWidth: 30, alignment: .trailing)

                Button {
                    recipeStore.removeEntry(itemId: entry.itemId)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .buttonStyle(.plain)
                .help(TroveL10n.t("visual_recipe.remove_term_help", fallback: "从视觉配方移除该参考图"))
                .accessibilityLabel(TroveL10n.f("visual_recipe.remove_term_a11y", fallback: "移除参考图 %@", entry.displayName))
            }

            Slider(
                value: Binding(
                    get: { Double(entry.magnitude) },
                    set: { recipeStore.setMagnitude(itemId: entry.itemId, magnitude: Float($0)) }
                ),
                in: 0.1...1.5,
                step: 0.1
            )
            .tint(signTint)
            .accessibilityLabel(TroveL10n.f("visual_recipe.weight_a11y", fallback: "%@ 权重", entry.displayName))
            .accessibilityValue(formattedWeight)
        }
    }
}

/// Async micro-thumbnail loader for visual recipe entries (avoids disk decode on MainActor slider drags).
private struct VisualRecipeThumbView: View {
    let thumbPath: String?
    @ViewState private var image: NSImage? = nil

    var body: some View {
        Group {
            if let img = image {
                Image(nsImage: img)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 10))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: 22, height: 22)
        .background(Color.primary.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
        .task(id: thumbPath ?? "") {
            guard let path = thumbPath, !path.isEmpty else {
                image = nil
                return
            }
            let decoded: NSImage? = await Task.detached(priority: .utility) {
                guard let cg = AICoreMLSupport.loadCGImage(path: path, maxSide: 64) else { return nil }
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }.value
            if !Task.isCancelled {
                image = decoded
            }
        }
    }
}

/// Collapsible Inspector section hosting `VisualRadarControlView` directly inside `InspectorView`.
struct InspectorVisualRadarSection: View {
    @ObservedObject var appState: AppState
    let itemIdx: UInt32
    let aiAllowed: Bool
    let onRunRadar: (VisualRadarWeights) -> Void

    var body: some View {
        InspectorDisclosureSection(
            TroveL10n.t("visual_radar.title", fallback: "多维视觉雷达"),
            initiallyExpanded: false,
            animationsEnabled: appState.displayOptions.enableAnimations,
            storageKey: "inspector.visualRadar"
        ) {
            VisualRadarControlView(
                appState: appState,
                semanticEngine: appState.semanticEngine,
                vision: appState.vision,
                aiModels: appState.aiModels,
                itemIdx: itemIdx,
                aiAllowed: aiAllowed,
                isPopover: false,
                onSearch: onRunRadar
            )
        }
    }
}
