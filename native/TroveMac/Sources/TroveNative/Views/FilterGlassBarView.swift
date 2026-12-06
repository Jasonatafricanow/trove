import AppKit
import SwiftUI

// MARK: - Unified Liquid Glass Safe-Area Filter Bar

struct CollapsibleFilterGlassBar: View {
    @ObservedObject var appState: AppState
    let availableWidth: CGFloat
    @Binding var showSaveSmartFolderSheet: Bool
    @Binding var smartFolderDraftName: String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var reqTagDraft: String = ""
    @ViewState private var showColorPopover: Bool = false
    @ViewState private var cameraDraft: String = ""
    @ViewState private var lensDraft: String = ""
    @ViewState private var aiModelDraft: String = ""
    @ViewState private var aiLoraDraft: String = ""
    @ViewState private var textFilterDebounceTask: Task<Void, Never>? = nil

    private enum CriteriaDensity {
        case full      // rating, shape, format, resolution, date, triage, exclude, advanced
        case standard  // rating, shape, format, date, more(resolution/triage/exclude), advanced
        case compact   // rating, format, more(shape/resolution/date/triage/exclude), advanced
        case minimal   // more(rating/shape/format/resolution/date/triage/exclude), advanced
    }

    private enum ActionPillDensity {
        case full      // "存为智能文件夹" + "清除"
        case short     // "存为智能" + "清除"
        case iconOnly  // icons only (full tooltips preserved)
    }

    private var activeFormats: [FormatStat] {
        let f = appState.currentFacets.formatCounts
        return f.isEmpty ? appState.formatCounts : f
    }

    private var safeWidth: CGFloat {
        max(320.0, availableWidth)
    }

    private var hasCustomColorSwatch: Bool {
        guard let customHex = appState.filters.colorHex else { return false }
        return !PaletteFilterPreset.presets.contains(where: { $0.hex == customHex })
            && TroveFormat.colorFromName(customHex) != nil
    }

    private var isVideoLensFilterEffective: Bool {
        appState.lensState.resolvedLens == .videoWall && appState.videoLensState.isAnyFilterActive
    }

    private var isFontLensFilterEffective: Bool {
        appState.lensState.resolvedLens == .fontTryoutWall && appState.fontLensState.hasActiveFontFilters
    }

    private var hasAnyActiveFilter: Bool {
        appState.filters.isActive
            || appState.cloudFilterMode != .all
            || activeDomainSearchTokenCount > 0
            || isVideoLensFilterEffective
            || isFontLensFilterEffective
    }

    private var showInlinePalette: Bool {
        safeWidth >= (hasAnyActiveFilter ? 650.0 : 540.0)
    }

    private var actionPillDensity: ActionPillDensity {
        if safeWidth >= 1080.0 { return .full }
        if safeWidth >= 740.0 { return .short }
        return .iconOnly
    }

    private var criteriaDensity: CriteriaDensity {
        let isActive = hasAnyActiveFilter
        let pill2Est: CGFloat = showInlinePalette ? (hasCustomColorSwatch ? 246.0 : 226.0) : 100.0
        let pill3Est: CGFloat = {
            guard isActive else { return 0.0 }
            switch actionPillDensity {
            case .full: return 214.0
            case .short: return 154.0
            case .iconOnly: return 74.0
            }
        }()
        let spacingEst: CGFloat = isActive ? 16.0 : 8.0
        let cloudMenuExtra: CGFloat = appState.isICloudLibrary ? 64.0 : 0.0
        let pill1Budget = safeWidth - pill2Est - pill3Est - spacingEst
        if pill1Budget >= 630.0 + cloudMenuExtra { return .full }
        if pill1Budget >= 475.0 { return .standard }
        if pill1Budget >= 335.0 { return .compact }
        return .minimal
    }

    var body: some View {
        let facets = appState.currentFacets
        let density = criteriaDensity
        let actDensity = actionPillDensity
        let animOn = appState.displayOptions.enableAnimations
        let showFormatMenu = shouldShowFormatMenu
        let anyFilterActive = hasAnyActiveFilter

        VStack(spacing: 6) {
            HStack(spacing: 8) {
                // Pill 1: Filter criteria glass capsule (exact 34pt height, preserves LiveUITest NSGlassEffectView gate)
                HStack(spacing: 2) {
                    switch density {
                    case .full:
                        ratingMenu(facets: facets)
                        stripDivider
                        shapeMenu(facets: facets)
                        if showFormatMenu {
                            stripDivider
                            formatMenu()
                        }
                        stripDivider
                        resolutionMenu(facets: facets)
                        stripDivider
                        dateMenu()
                        stripDivider
                        triageMenu()
                        stripDivider
                        excludeMenu()
                        if appState.isICloudLibrary {
                            stripDivider
                            cloudStatusMenu()
                        }
                    case .standard:
                        ratingMenu(facets: facets)
                        stripDivider
                        shapeMenu(facets: facets)
                        if showFormatMenu {
                            stripDivider
                            formatMenu()
                        }
                        stripDivider
                        dateMenu()
                        stripDivider
                        overflowMoreMenu(facets: facets, includeRating: false, includeShape: false, includeFormat: false, includeDate: false)
                    case .compact:
                        ratingMenu(facets: facets)
                        if showFormatMenu {
                            stripDivider
                            formatMenu()
                        }
                        stripDivider
                        overflowMoreMenu(facets: facets, includeRating: false, includeShape: true, includeFormat: false, includeDate: true)
                    case .minimal:
                        overflowMoreMenu(facets: facets, includeRating: true, includeShape: true, includeFormat: showFormatMenu, includeDate: true)
                    }
                    stripDivider
                    advancedDrawerToggleButton
                }
                .padding(.horizontal, 6)
                .frame(height: TroveGlassTokens.toolbarPillHeight)
                .troveFilterBarGlassCapsule(interactive: true)

                // Pill 2: Paired optical Glass palette capsule + NSColorSampler screen eyedropper
                if showInlinePalette {
                    inlinePaletteCapsule(animOn: animOn)
                } else {
                    compactPaletteCapsule(animOn: animOn)
                }

                // Pill 3: Active filter actions capsule (responsive density — never truncates or pushes sidebars)
                if anyFilterActive {
                    activeActionsCapsule(density: actDensity)
                        .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .frame(maxWidth: safeWidth, alignment: .center)
            .troveAnimation(
                TroveMotion.subtleState,
                value: anyFilterActive,
                enabled: animOn,
                reduceMotion: reduceMotion
            )

            if appState.showAdvancedFilterDrawer {
                advancedFilterDrawer
                    .frame(maxWidth: min(safeWidth, 980.0), alignment: .leading)
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .frame(maxWidth: safeWidth, alignment: .center)
        .troveAnimation(
            TroveMotion.panelReveal,
            value: appState.showAdvancedFilterDrawer,
            enabled: animOn,
            reduceMotion: reduceMotion
        )
        .onAppear {
            syncTextDraftsFromFilters()
        }
        .troveOnChange(of: appState.filters.cameraFilter) { _, next in
            if cameraDraft != next { cameraDraft = next }
        }
        .troveOnChange(of: appState.filters.lensFilter) { _, next in
            if lensDraft != next { lensDraft = next }
        }
        .troveOnChange(of: appState.filters.aiModel) { _, next in
            if aiModelDraft != next { aiModelDraft = next }
        }
        .troveOnChange(of: appState.filters.aiLora) { _, next in
            if aiLoraDraft != next { aiLoraDraft = next }
        }
        .onDisappear {
            textFilterDebounceTask?.cancel()
            textFilterDebounceTask = nil
        }
    }

    private func syncTextDraftsFromFilters() {
        cameraDraft = appState.filters.cameraFilter
        lensDraft = appState.filters.lensFilter
        aiModelDraft = appState.filters.aiModel
        aiLoraDraft = appState.filters.aiLora
    }

    private func commitTextDraftsNow() {
        textFilterDebounceTask?.cancel()
        textFilterDebounceTask = nil
        var changed = false
        if appState.filters.cameraFilter != cameraDraft {
            appState.filters.cameraFilter = cameraDraft
            changed = true
        }
        if appState.filters.lensFilter != lensDraft {
            appState.filters.lensFilter = lensDraft
            changed = true
        }
        if appState.filters.aiModel != aiModelDraft {
            appState.filters.aiModel = aiModelDraft
            changed = true
        }
        if appState.filters.aiLora != aiLoraDraft {
            appState.filters.aiLora = aiLoraDraft
            changed = true
        }
        if changed {
            appState.runQueryAndLayout()
        }
    }

    private func scheduleTextDraftsCommit() {
        textFilterDebounceTask?.cancel()
        let cam = cameraDraft
        let lens = lensDraft
        let mdl = aiModelDraft
        let lora = aiLoraDraft
        textFilterDebounceTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard !Task.isCancelled else { return }
            textFilterDebounceTask = nil
            var changed = false
            if appState.filters.cameraFilter != cam {
                appState.filters.cameraFilter = cam
                changed = true
            }
            if appState.filters.lensFilter != lens {
                appState.filters.lensFilter = lens
                changed = true
            }
            if appState.filters.aiModel != mdl {
                appState.filters.aiModel = mdl
                changed = true
            }
            if appState.filters.aiLora != lora {
                appState.filters.aiLora = lora
                changed = true
            }
            if changed {
                appState.runQueryAndLayout()
            }
        }
    }

    // MARK: - Pill 2: Inline & Compact Palette Capsules

    private func inlinePaletteCapsule(animOn: Bool) -> some View {
        HStack(spacing: 2) {
            ForEach(PaletteFilterPreset.presets) { preset in
                let isSel = appState.filters.colorHex == preset.hex
                FilterColorSwatchButton(
                    color: preset.color,
                    isSelected: isSel,
                    useDarkCheckmark: preset.id == "yellow",
                    animationsEnabled: animOn,
                    accessibilityLabelText: TroveL10n.f("filterbar.color.a11y_fmt", fallback: "按色彩筛选：%@", preset.label),
                    helpText: preset.label
                ) {
                    appState.filters.colorHex = isSel ? nil : preset.hex
                    appState.runQueryAndLayout()
                }
                .accessibilityAddTraits(isSel ? .isSelected : [])
            }

            if let customHex = appState.filters.colorHex,
               !PaletteFilterPreset.presets.contains(where: { $0.hex == customHex }),
               let customColor = TroveFormat.colorFromName(customHex)
            {
                let clearCustomLabel = TroveL10n.f("filterbar.color.clear_custom_fmt", fallback: "清除自定义吸色 %@", customHex)
                FilterColorSwatchButton(
                    color: customColor,
                    isSelected: true,
                    useDarkCheckmark: false,
                    animationsEnabled: animOn,
                    accessibilityLabelText: clearCustomLabel,
                    helpText: clearCustomLabel
                ) {
                    appState.filters.colorHex = nil
                    appState.runQueryAndLayout()
                }
            }

            stripDivider
                .padding(.horizontal, 2)

            TroveGlassIconButton(
                systemImage: "eyedropper",
                size: 24,
                iconSize: 11.5,
                isCircular: true
            ) {
                pickColorWithEyedropper()
            }
            .help(TroveL10n.t("filterbar.color.eyedropper", fallback: "屏幕吸色筛图"))
            .accessibilityLabel(TroveL10n.t("filterbar.color.eyedropper", fallback: "屏幕吸色筛图"))
        }
        .padding(.horizontal, 8)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .troveFilterBarGlassCapsule(interactive: true)
    }

    private func compactPaletteCapsule(animOn: Bool) -> some View {
        let activeColor: Color? = {
            guard let hex = appState.filters.colorHex else { return nil }
            if let preset = PaletteFilterPreset.presets.first(where: { $0.hex == hex }) {
                return preset.color
            }
            return TroveFormat.colorFromName(hex)
        }()

        return HStack(spacing: 3) {
            Button {
                showColorPopover.toggle()
            } label: {
                HStack(spacing: 4.5) {
                    if let activeColor {
                        Circle()
                            .fill(activeColor)
                            .frame(width: 11, height: 11)
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.22), lineWidth: 0.6))
                    } else {
                        Image(systemName: "paintpalette")
                            .font(.system(size: 11.5, weight: .medium))
                    }
                    Text(TroveL10n.t("filterbar.color.label", fallback: "色彩"))
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                .foregroundStyle(activeColor != nil ? Color.accentColor : Color.primary)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
                .background(
                    activeColor != nil ? Color.accentColor.opacity(0.14) : Color.clear,
                    in: Capsule()
                )
                .contentShape(Capsule())
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .troveNoFocusRing()
            .help(TroveL10n.t("filterbar.color.filter_a11y", fallback: "按色彩筛选"))
            .accessibilityLabel(TroveL10n.t("filterbar.color.filter_a11y", fallback: "按色彩筛选"))
            .popover(isPresented: $showColorPopover, arrowEdge: .bottom) {
                compactColorPopover(animOn: animOn)
            }

            stripDivider

            TroveGlassIconButton(
                systemImage: "eyedropper",
                size: 24,
                iconSize: 11.5,
                isCircular: true
            ) {
                pickColorWithEyedropper()
            }
            .help(TroveL10n.t("filterbar.color.eyedropper", fallback: "屏幕吸色筛图"))
            .accessibilityLabel(TroveL10n.t("filterbar.color.eyedropper", fallback: "屏幕吸色筛图"))
        }
        .padding(.horizontal, 7)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .troveFilterBarGlassCapsule(interactive: true)
    }

    private func compactColorPopover(animOn: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(TroveL10n.t("filterbar.color.popover_title", fallback: "色彩筛选"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if appState.filters.colorHex != nil {
                    Button(TroveL10n.t("action.clear", fallback: "清除")) {
                        appState.filters.colorHex = nil
                        appState.runQueryAndLayout()
                        showColorPopover = false
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(Color.accentColor)
                    .troveNoFocusRing()
                }
            }

            HStack(spacing: 4) {
                ForEach(PaletteFilterPreset.presets) { preset in
                    let isSel = appState.filters.colorHex == preset.hex
                    FilterColorSwatchButton(
                        color: preset.color,
                        isSelected: isSel,
                        useDarkCheckmark: preset.id == "yellow",
                        animationsEnabled: animOn,
                        accessibilityLabelText: TroveL10n.f("filterbar.color.a11y_fmt", fallback: "按色彩筛选：%@", preset.label),
                        helpText: preset.label
                    ) {
                        appState.filters.colorHex = isSel ? nil : preset.hex
                        appState.runQueryAndLayout()
                    }
                }
            }
        }
        .padding(12)
        .troveGlassPanel(edge: .floating)
    }

    // MARK: - Pill 3: Active Filter Actions Capsule

    private var unsupportedSmartFolderCriteriaLabels: [String] {
        var labels: [String] = []
        if appState.cloudFilterMode != .all {
            labels.append(TroveL10n.t("filterbar.cloud.status", fallback: "云端状态"))
        }
        if activeDomainSearchTokenCount > 0 {
            labels.append(TroveL10n.t("filterbar.smart.unsup_dsl", fallback: "搜索栏域语法词"))
        }
        return labels
    }

    private func activeActionsCapsule(density: ActionPillDensity) -> some View {
        let saveTitle: String? = {
            switch density {
            case .full: return TroveL10n.t("filterbar.save_smart", fallback: "存为智能文件夹")
            case .short: return TroveL10n.t("filter.save_smart_short", fallback: "存为智能")
            case .iconOnly: return nil
            }
        }()
        let clearTitle: String? = (density == .iconOnly) ? nil : TroveL10n.t("action.clear", fallback: "清除")
        let canSaveConditions = (appState.filters.buildExpandedSmartFolderConditionsJSON(
            activeVideoLens: isVideoLensFilterEffective ? appState.videoLensState : nil,
            activeFontLens: isFontLensFilterEffective ? appState.fontLensState : nil
        ) != nil)
        let unsupportedCriteria = unsupportedSmartFolderCriteriaLabels
        let unsupportedSummary = unsupportedCriteria.joined(separator: TroveL10n.t("filterbar.list_sep", fallback: "、"))
        let saveDisabled = !appState.isWritable || !canSaveConditions
        let saveHelp: String = {
            if !appState.isWritable {
                return appState.readOnlyReasonMessage
            }
            if !canSaveConditions {
                return TroveL10n.f(
                    "filterbar.save_smart.none_help",
                    fallback: "当前仅包含暂不支持保存为智能文件夹的筛选（%@）。",
                    unsupportedSummary
                )
            }
            if !unsupportedCriteria.isEmpty {
                return TroveL10n.f(
                    "filterbar.save_smart.partial_help",
                    fallback: "将保存全部支持的结构化筛选条件；不包含：%@",
                    unsupportedSummary
                )
            }
            return TroveL10n.t("filterbar.save_smart.help", fallback: "将当前筛选保存为智能文件夹")
        }()
        let saveForeground: Color = {
            if saveDisabled { return Color.secondary.opacity(0.45) }
            if !unsupportedCriteria.isEmpty { return Color.orange }
            return Color.primary
        }()

        return HStack(spacing: 2) {
            FilterActionCapsuleButton(
                title: saveTitle,
                systemImage: "sparkles.rectangle.stack",
                foreground: saveForeground,
                isDisabled: saveDisabled
            ) {
                commitTextDraftsNow()
                if !unsupportedCriteria.isEmpty {
                    appState.showToast(
                        TroveL10n.f(
                            "filterbar.save_smart.partial_toast",
                            fallback: "保存时将仅保留智能文件夹支持的结构化条件（不含：%@）",
                            unsupportedSummary
                        ),
                        severity: .info
                    )
                }
                smartFolderDraftName = ""
                showSaveSmartFolderSheet = true
            }
            .help(saveHelp)
            .accessibilityLabel(TroveL10n.t("filterbar.save_smart", fallback: "存为智能文件夹"))

            stripDivider

            FilterActionCapsuleButton(
                title: clearTitle,
                systemImage: "xmark.circle.fill",
                foreground: .red,
                hoverTint: Color.red.opacity(0.11),
                isDisabled: false
            ) {
                textFilterDebounceTask?.cancel()
                textFilterDebounceTask = nil
                cameraDraft = ""
                lensDraft = ""
                aiModelDraft = ""
                aiLoraDraft = ""
                appState.filters.clear()
                stripDomainSearchTokens()
                appState.fontLensState.resetFilters()
                if appState.videoLensState.isAnyFilterActive {
                    let savedCb = appState.videoLensState.onFiltersChanged
                    appState.videoLensState.onFiltersChanged = nil
                    appState.videoLensState.resetFilters()
                    appState.videoLensState.onFiltersChanged = savedCb
                }
                if appState.cloudFilterMode != .all {
                    appState.setCloudFilterMode(.all)
                } else {
                    appState.runQueryAndLayout()
                }
            }
            .help(TroveL10n.t("filterbar.clear_all", fallback: "清除全部筛选条件"))
            .accessibilityLabel(TroveL10n.t("filterbar.clear_all", fallback: "清除全部筛选条件"))
        }
        .padding(.horizontal, 4)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .troveFilterBarGlassCapsule(interactive: true)
    }

    // MARK: - Domain / Video Search-Token Filter Tracking (ROUTE-08 & ROUTE-09)

    private static let domainSearchTokenFields: Set<String> = [
        "font", "fontstyle", "cjk", "license",
        "pbr", "tris", "arch",
        "bpm", "key", "ucs", "lufs",
        "fps", "log", "codec", "ratio", "res", "bitrate", "hasaudio", "silent", "mute", "markers", "duration",
        "lang", "pages", "site",
        "has", "trait", "is",
        "aesthetic", "sharp", "blur", "vlm", "style", "lighting", "mood",
        "link", "revs", "rev", "revisions", "c2pa", "cam", "comments",
    ]

    static func isDomainFilterSearchToken(_ raw: String) -> Bool {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("-") { s.removeFirst() }
        guard !s.isEmpty else { return false }
        var idx = s.startIndex
        while idx < s.endIndex && s[idx].isASCII && s[idx].isLetter {
            idx = s.index(after: idx)
        }
        guard idx > s.startIndex, idx < s.endIndex else { return false }
        let field = String(s[s.startIndex..<idx])
        guard domainSearchTokenFields.contains(field) else { return false }
        let rest = s[idx...]
        return rest.hasPrefix(":") || rest.hasPrefix(">=") || rest.hasPrefix("<=")
            || rest.hasPrefix("!=") || rest.hasPrefix(">") || rest.hasPrefix("<") || rest.hasPrefix("=")
    }

    static func countDomainSearchTokens(in text: String) -> Int {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return 0 }
        return trimmed.split(whereSeparator: \.isWhitespace)
            .filter { isDomainFilterSearchToken(String($0)) }
            .count
    }

    private var activeDomainSearchTokenCount: Int {
        Self.countDomainSearchTokens(in: appState.searchText)
    }

    private func stripDomainSearchTokens() {
        let trimmed = appState.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let kept = trimmed.split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { !Self.isDomainFilterSearchToken($0) }
        let next = kept.joined(separator: " ")
        if next != appState.searchText {
            appState.searchText = next
        }
    }

    private var shouldShowFormatMenu: Bool {
        !activeFormats.isEmpty
            || appState.filters.domain != nil
            || appState.filters.representation != nil
            || !appState.domainCounts.isEmpty
    }

    // MARK: - Advanced Filter Drawer Toggle & Responsive Wrapping Drawer

    private var advancedDrawerToggleButton: some View {
        let advCount = appState.filters.advancedFilterCount + activeDomainSearchTokenCount
        let isOpen = appState.showAdvancedFilterDrawer
        return Button {
            appState.showAdvancedFilterDrawer.toggle()
        } label: {
            FilterChipVisual(
                title: advCount > 0
                    ? TroveL10n.f("filterbar.adv_count", fallback: "高级 %d", advCount)
                    : TroveL10n.t("filterbar.adv", fallback: "高级"),
                systemImage: "slider.horizontal.below.square.filled.and.square",
                chevronImage: isOpen ? "chevron.up" : "chevron.down",
                isActive: isOpen || advCount > 0
            )
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .fixedSize()
        .help(TroveL10n.t("filterbar.adv.help", fallback: "展开或收起高级筛选（EXIF / AIGC / 视频时长 / 日期区间 / 多标签）"))
        .accessibilityLabel(TroveL10n.t("filterbar.adv.a11y", fallback: "高级筛选抽屉"))
        .accessibilityValue(isOpen
            ? TroveL10n.t("filterbar.state.expanded", fallback: "已展开")
            : TroveL10n.t("filterbar.state.collapsed", fallback: "已收起"))
    }

    private var advancedFilterDrawer: some View {
        let animOn = appState.displayOptions.enableAnimations
        return VStack(alignment: .leading, spacing: 9) {
            advancedDrawerExifAIGCSection
            TroveGlassDivider()
            advancedDrawerDurationDateTagSection(animOn: animOn)
            TroveGlassDivider()
            advancedDrawerAudioMotionSection
            TroveGlassDivider()
            advancedDrawerDomainDSLSection
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .troveGlassRoundedRect(cornerRadius: TroveGlassTokens.popoverRadius, interactive: true)
        .shadow(color: TroveGlassTokens.panelShadow, radius: 10, y: 3)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(TroveL10n.t("filterbar.adv.a11y", fallback: "高级筛选抽屉"))
    }

    private var advancedDrawerExifAIGCSection: some View {
        FlowLayout(spacing: 8, lineSpacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "camera")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)

                TroveGlassTextField(
                    placeholder: TroveL10n.t("filterbar.camera", fallback: "相机"),
                    text: $cameraDraft,
                    font: .caption,
                    paddingH: 7,
                    paddingV: 4,
                    accessibilityLabelText: TroveL10n.t("filterbar.camera.a11y", fallback: "按相机型号筛选"),
                    onSubmit: { commitTextDraftsNow() }
                )
                .frame(width: 96)
                .troveOnChange(of: cameraDraft) { _, _ in scheduleTextDraftsCommit() }

                TroveGlassTextField(
                    placeholder: TroveL10n.t("filterbar.lens", fallback: "镜头"),
                    text: $lensDraft,
                    font: .caption,
                    paddingH: 7,
                    paddingV: 4,
                    accessibilityLabelText: TroveL10n.t("filterbar.lens.a11y", fallback: "按镜头型号筛选"),
                    onSubmit: { commitTextDraftsNow() }
                )
                .frame(width: 96)
                .troveOnChange(of: lensDraft) { _, _ in scheduleTextDraftsCommit() }
            }

            HStack(spacing: 5) {
                Menu {
                    Button(TroveL10n.t("filterbar.iso.any", fallback: "不限 ISO")) {
                        appState.filters.minISO = nil
                        appState.filters.maxISO = nil
                        appState.runQueryAndLayout()
                    }
                    Button("ISO ≤ 400") {
                        appState.filters.minISO = nil
                        appState.filters.maxISO = 400
                        appState.runQueryAndLayout()
                    }
                    Button("ISO 400–1600") {
                        appState.filters.minISO = 400
                        appState.filters.maxISO = 1600
                        appState.runQueryAndLayout()
                    }
                    Button("ISO ≥ 3200") {
                        appState.filters.minISO = 3200
                        appState.filters.maxISO = nil
                        appState.runQueryAndLayout()
                    }
                } label: {
                    drawerMenuChip(
                        isoChipLabel,
                        isActive: appState.filters.minISO != nil || appState.filters.maxISO != nil
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .troveNoFocusRing()
                .fixedSize()

                Menu {
                    Button(TroveL10n.t("filterbar.aperture.any", fallback: "不限光圈")) {
                        appState.filters.maxAperture = nil
                        appState.runQueryAndLayout()
                    }
                    ForEach([1.4, 2.0, 2.8, 4.0, 5.6, 8.0], id: \.self) { ap in
                        Button("≤ f/\(String(format: ap == floor(ap) ? "%.0f" : "%.1f", ap))") {
                            appState.filters.maxAperture = ap
                            appState.runQueryAndLayout()
                        }
                    }
                } label: {
                    drawerMenuChip(
                        appState.filters.maxAperture.map { String(format: "≤f/%.1f", $0) }
                            ?? TroveL10n.t("filterbar.aperture", fallback: "光圈"),
                        isActive: appState.filters.maxAperture != nil
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .troveNoFocusRing()
                .fixedSize()
            }

            HStack(spacing: 5) {
                Image(systemName: "wand.and.stars")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)

                Menu {
                    Button(TroveL10n.t("filterbar.ai_gen.all", fallback: "全部生成器")) {
                        appState.filters.aiGenerator = ""
                        appState.runQueryAndLayout()
                    }
                    ForEach(["ComfyUI", "Automatic1111", "Midjourney", "NovelAI", "Draw Things", "InvokeAI"], id: \.self) { g in
                        Button(g) {
                            appState.filters.aiGenerator = g
                            appState.runQueryAndLayout()
                        }
                    }
                } label: {
                    drawerMenuChip(
                        appState.filters.aiGenerator.isEmpty
                            ? TroveL10n.t("filterbar.ai_gen", fallback: "AI 工具")
                            : appState.filters.aiGenerator,
                        isActive: !appState.filters.aiGenerator.isEmpty
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .troveNoFocusRing()
                .fixedSize()

                TroveGlassTextField(
                    placeholder: TroveL10n.t("filterbar.ai_model", fallback: "模型/Checkpoint"),
                    text: $aiModelDraft,
                    font: .caption,
                    paddingH: 7,
                    paddingV: 4,
                    accessibilityLabelText: TroveL10n.t("filterbar.ai_model.a11y", fallback: "按 AI 模型名称筛选"),
                    onSubmit: { commitTextDraftsNow() }
                )
                .frame(width: 112)
                .troveOnChange(of: aiModelDraft) { _, _ in scheduleTextDraftsCommit() }

                TroveGlassTextField(
                    placeholder: TroveL10n.t("filterbar.ai_lora", fallback: "LoRA/关键词"),
                    text: $aiLoraDraft,
                    font: .caption,
                    paddingH: 7,
                    paddingV: 4,
                    accessibilityLabelText: TroveL10n.t("filterbar.ai_lora.a11y", fallback: "按 LoRA 或 Prompt 筛选"),
                    onSubmit: { commitTextDraftsNow() }
                )
                .frame(width: 96)
                .troveOnChange(of: aiLoraDraft) { _, _ in scheduleTextDraftsCommit() }

                Toggle(TroveL10n.t("filterbar.has_prompt", fallback: "含 Prompt"), isOn: Binding(
                    get: { appState.filters.hasAIPromptOnly },
                    set: { next in
                        appState.filters.hasAIPromptOnly = next
                        appState.runQueryAndLayout()
                    }
                ))
                .toggleStyle(.checkbox)
                .controlSize(.small)
                .font(.caption)
                .troveNoFocusRing()
            }

            TroveGlassPillButton(
                title: TroveL10n.t("common.apply", fallback: "应用"),
                style: .accent,
                compact: true
            ) {
                commitTextDraftsNow()
                appState.runQueryAndLayout()
            }
        }
    }

    private func advancedDrawerDurationDateTagSection(animOn: Bool) -> some View {
        FlowLayout(spacing: 8, lineSpacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: "film")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)

                Menu {
                    Button(TroveL10n.t("filterbar.dur.any", fallback: "不限时长")) {
                        appState.filters.minDurationSec = nil
                        appState.filters.maxDurationSec = nil
                        appState.runQueryAndLayout()
                    }
                    Button(TroveL10n.t("filterbar.dur.short", fallback: "短视频 (≤ 15s)")) {
                        appState.filters.minDurationSec = 0.1
                        appState.filters.maxDurationSec = 15
                        appState.runQueryAndLayout()
                    }
                    Button("15s – 60s") {
                        appState.filters.minDurationSec = 15
                        appState.filters.maxDurationSec = 60
                        appState.runQueryAndLayout()
                    }
                    Button(TroveL10n.t("filterbar.dur.med", fallback: "1 分钟 – 5 分钟")) {
                        appState.filters.minDurationSec = 60
                        appState.filters.maxDurationSec = 300
                        appState.runQueryAndLayout()
                    }
                    Button(TroveL10n.t("filterbar.dur.long", fallback: "长视频 (≥ 5 分钟)")) {
                        appState.filters.minDurationSec = 300
                        appState.filters.maxDurationSec = nil
                        appState.runQueryAndLayout()
                    }
                } label: {
                    drawerMenuChip(
                        durationChipLabel,
                        isActive: appState.filters.minDurationSec != nil || appState.filters.maxDurationSec != nil
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .troveNoFocusRing()
                .fixedSize()
            }

            // Custom Date Range
            HStack(spacing: 5) {
                Toggle(TroveL10n.t("filterbar.date.from", fallback: "起"), isOn: Binding(
                    get: { appState.filters.customDateFrom != nil },
                    set: { on in
                        appState.filters.customDateFrom = on ? Calendar.current.date(byAdding: .day, value: -30, to: Date()) : nil
                        appState.runQueryAndLayout()
                    }
                ))
                .toggleStyle(.checkbox)
                .controlSize(.mini)
                .font(.caption)
                .troveNoFocusRing()

                if let from = appState.filters.customDateFrom {
                    DatePicker(
                        "",
                        selection: Binding(
                            get: { from },
                            set: { next in
                                appState.filters.customDateFrom = next
                                appState.runQueryAndLayout()
                            }
                        ),
                        displayedComponents: .date
                    )
                    .labelsHidden()
                    .controlSize(.mini)
                    .frame(width: 92)
                    .troveNoFocusRing()
                }

                Toggle(TroveL10n.t("filterbar.date.to", fallback: "止"), isOn: Binding(
                    get: { appState.filters.customDateTo != nil },
                    set: { on in
                        appState.filters.customDateTo = on ? Date() : nil
                        appState.runQueryAndLayout()
                    }
                ))
                .toggleStyle(.checkbox)
                .controlSize(.mini)
                .font(.caption)
                .troveNoFocusRing()

                if let to = appState.filters.customDateTo {
                    DatePicker(
                        "",
                        selection: Binding(
                            get: { to },
                            set: { next in
                                appState.filters.customDateTo = next
                                appState.runQueryAndLayout()
                            }
                        ),
                        displayedComponents: .date
                    )
                    .labelsHidden()
                    .controlSize(.mini)
                    .frame(width: 92)
                    .troveNoFocusRing()
                }
            }

            // Multi-tag AND / OR
            HStack(spacing: 6) {
                TroveGlassSegmentedControl(
                    options: TagFilterMatchMode.allCases,
                    selection: Binding(
                        get: { appState.filters.tagMatchMode },
                        set: { next in
                            appState.filters.tagMatchMode = next
                            appState.runQueryAndLayout()
                        }
                    ),
                    title: { $0.rawValue },
                    compact: true,
                    animationsEnabled: animOn
                )

                TroveGlassTextField(
                    placeholder: TroveL10n.t("filterbar.req_tag.ph", fallback: "+必需标签 (回车)"),
                    text: $reqTagDraft,
                    font: .caption,
                    paddingH: 7,
                    paddingV: 4,
                    accessibilityLabelText: TroveL10n.t("filterbar.req_tag.a11y", fallback: "添加必需标签"),
                    onSubmit: {
                        let clean = reqTagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !clean.isEmpty && !appState.filters.requiredTags.contains(clean) {
                            appState.filters.requiredTags.append(clean)
                            appState.runQueryAndLayout()
                        }
                        reqTagDraft = ""
                    }
                )
                .frame(width: 122)
            }

            ForEach(appState.filters.requiredTags, id: \.self) { t in
                HStack(spacing: 4) {
                    Text("#\(t)")
                        .font(.caption2.weight(.medium))
                        .lineLimit(1)
                    Button {
                        appState.filters.requiredTags.removeAll { $0 == t }
                        appState.runQueryAndLayout()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .troveNoFocusRing()
                    .accessibilityLabel("移除标签 \(t)")
                    .help("移除标签 \(t)")
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(TroveGlassTokens.rowSelectedFill, in: Capsule())
            }
        }
    }

    private var advancedDrawerAudioMotionSection: some View {
        FlowLayout(spacing: 7, lineSpacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "waveform")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.pink)
                    .frame(width: 14)

                Menu {
                    Button(TroveL10n.t("filter.audio.bpm_all", fallback: "不限 BPM")) {
                        replaceSearchTokens(prefixes: ["bpm"], with: [])
                    }
                    Button("< 90 BPM") {
                        replaceSearchTokens(prefixes: ["bpm"], with: ["bpm<90"])
                    }
                    Button("90 – 115 BPM") {
                        replaceSearchTokens(prefixes: ["bpm"], with: ["bpm>=90", "bpm<=115"])
                    }
                    Button("115 – 130 BPM") {
                        replaceSearchTokens(prefixes: ["bpm"], with: ["bpm>=115", "bpm<=130"])
                    }
                    Button("130 – 160 BPM") {
                        replaceSearchTokens(prefixes: ["bpm"], with: ["bpm>=130", "bpm<=160"])
                    }
                    Button("≥ 160 BPM") {
                        replaceSearchTokens(prefixes: ["bpm"], with: ["bpm>=160"])
                    }
                } label: {
                    let bpmActive = hasSearchToken(prefix: "bpm")
                    drawerMenuChip(
                        bpmActive ? activeSearchTokenSummary(prefix: "bpm", fallback: "BPM") : "BPM",
                        isActive: bpmActive
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .troveNoFocusRing()
                .fixedSize()

                Menu {
                    Button(TroveL10n.t("filter.audio.key_all", fallback: "不限调性")) {
                        replaceSearchTokens(prefixes: ["key"], with: [])
                    }
                    Divider()
                    Menu(TroveL10n.t("filterbar.key.minor", fallback: "小调 (1A – 12A)")) {
                        ForEach(1...12, id: \.self) { n in
                            Button("\(n)A") {
                                replaceSearchTokens(prefixes: ["key"], with: ["key:\(n)A"])
                            }
                        }
                    }
                    Menu(TroveL10n.t("filterbar.key.major", fallback: "大调 (1B – 12B)")) {
                        ForEach(1...12, id: \.self) { n in
                            Button("\(n)B") {
                                replaceSearchTokens(prefixes: ["key"], with: ["key:\(n)B"])
                            }
                        }
                    }
                } label: {
                    let keyActive = hasSearchToken(prefix: "key")
                    drawerMenuChip(
                        keyActive ? activeSearchTokenSummary(prefix: "key", fallback: TroveL10n.t("audio.strip.col.key", fallback: "调性")) : TroveL10n.t("audio.strip.col.key", fallback: "调性"),
                        isActive: keyActive
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .troveNoFocusRing()
                .fixedSize()

                Menu {
                    Button(TroveL10n.t("filter.audio.lufs_all", fallback: "不限响度")) {
                        replaceSearchTokens(prefixes: ["lufs"], with: [])
                    }
                    Button(TroveL10n.t("filterbar.lufs.stream", fallback: "≤ -14 LUFS (流媒体标准)")) {
                        replaceSearchTokens(prefixes: ["lufs"], with: ["lufs<=-14"])
                    }
                    Button(TroveL10n.t("filterbar.lufs.loud", fallback: "> -14 LUFS (高响度)")) {
                        replaceSearchTokens(prefixes: ["lufs"], with: ["lufs>-14"])
                    }
                    Button(TroveL10n.t("filterbar.lufs.ambient", fallback: "≤ -20 LUFS (环境/低噪)")) {
                        replaceSearchTokens(prefixes: ["lufs"], with: ["lufs<=-20"])
                    }
                } label: {
                    let lufsActive = hasSearchToken(prefix: "lufs")
                    drawerMenuChip(
                        lufsActive ? activeSearchTokenSummary(prefix: "lufs", fallback: "LUFS") : "LUFS",
                        isActive: lufsActive
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .troveNoFocusRing()
                .fixedSize()

                Menu {
                    Button(TroveL10n.t("filter.audio.ucs_all", fallback: "不限 UCS 分类")) {
                        replaceSearchTokens(prefixes: ["ucs"], with: [])
                    }
                    Divider()
                    ForEach(["AMB", "FOLEY", "WHOOSH", "UI", "MUS", "WATR", "WIND", "WEAP"], id: \.self) { cat in
                        Button(cat) {
                            replaceSearchTokens(prefixes: ["ucs"], with: ["ucs:\(cat)"])
                        }
                    }
                } label: {
                    let ucsActive = hasSearchToken(prefix: "ucs")
                    drawerMenuChip(
                        ucsActive ? activeSearchTokenSummary(prefix: "ucs", fallback: "UCS") : "UCS",
                        isActive: ucsActive
                    )
                }
                .menuStyle(.button)
                .buttonStyle(.plain)
                .menuIndicator(.hidden)
                .troveNoFocusRing()
                .fixedSize()

                drawerTraitToggleChip(title: TroveL10n.t("filter.audio.stems", fallback: "Stems"), traitKey: "audio_stems")
            }

            HStack(spacing: 5) {
                Image(systemName: "film.stack")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.purple)
                    .frame(width: 14)

                drawerTraitToggleChip(title: TroveL10n.t("filter.motion.sequence", fallback: "图像序列"), traitKey: "image_sequence")
                drawerTraitToggleChip(title: TroveL10n.t("compound.kind.live_photo", fallback: "实况照片"), traitKey: "live_photo")
                drawerTraitToggleChip(title: "VFX", traitKey: "vfx_overlay")
                drawerTraitToggleChip(title: "Log", traitKey: "log_color_space")
                drawerTraitToggleChip(title: "Lottie / Rive", traitKey: "interactive_motion")
            }
        }
    }

    private var advancedDrawerDomainDSLSection: some View {
        FlowLayout(spacing: 7, lineSpacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "cube.transparent")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.cyan)
                    .frame(width: 14)

                Menu {
                    Button(TroveL10n.t("filter.spatial3d.tris_all", fallback: "不限面数")) {
                        replaceSearchTokens(prefixes: ["tris"], with: [])
                    }
                    Button("< 10k") { replaceSearchTokens(prefixes: ["tris"], with: ["tris<10000"]) }
                    Button("10k – 100k") { replaceSearchTokens(prefixes: ["tris"], with: ["tris>=10000", "tris<=100000"]) }
                    Button("≥ 100k") { replaceSearchTokens(prefixes: ["tris"], with: ["tris>=100000"]) }
                } label: {
                    let on = hasSearchToken(prefix: "tris")
                    drawerMenuChip(on ? activeSearchTokenSummary(prefix: "tris", fallback: "Tris") : TroveL10n.t("filter.spatial3d.tris", fallback: "面数"), isActive: on)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).troveNoFocusRing().fixedSize()

                Menu {
                    Button(TroveL10n.t("filter.spatial3d.pbr_all", fallback: "不限 PBR 槽位")) {
                        replaceSearchTokens(prefixes: ["pbr"], with: [])
                    }
                    ForEach(["albedo", "normal", "roughness", "metallic", "ao", "height"], id: \.self) { slot in
                        Button(slot.capitalized) { replaceSearchTokens(prefixes: ["pbr"], with: ["pbr:\(slot)"]) }
                    }
                } label: {
                    let on = hasSearchToken(prefix: "pbr")
                    drawerMenuChip(on ? activeSearchTokenSummary(prefix: "pbr", fallback: "PBR") : "PBR", isActive: on)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).troveNoFocusRing().fixedSize()

                drawerTraitToggleChip(title: "HDRI", traitKey: "hdri_360")
            }

            HStack(spacing: 5) {
                Menu {
                    Button(TroveL10n.t("filter.tools.arch_all", fallback: "不限模型架构")) {
                        replaceSearchTokens(prefixes: ["arch"], with: [])
                    }
                    ForEach(["flux", "sdxl", "sd3", "sd15", "lora"], id: \.self) { a in
                        Button(a.uppercased()) { replaceSearchTokens(prefixes: ["arch"], with: ["arch:\(a)"]) }
                    }
                } label: {
                    let on = hasSearchToken(prefix: "arch")
                    drawerMenuChip(on ? activeSearchTokenSummary(prefix: "arch", fallback: "Arch") : TroveL10n.t("filter.tools.arch", fallback: "基模"), isActive: on)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).troveNoFocusRing().fixedSize()

                drawerTraitToggleChip(title: "3D LUT", traitKey: "lut_3d")
                drawerTraitToggleChip(title: "Shader", traitKey: "shader_live")
            }

            HStack(spacing: 5) {
                Menu {
                    Button(TroveL10n.t("filter.textdoc.lang_all", fallback: "不限代码语言")) {
                        replaceSearchTokens(prefixes: ["lang"], with: [])
                    }
                    ForEach(["swift", "rust", "ts", "js", "python", "glsl", "metal", "css", "html", "json"], id: \.self) { l in
                        Button(l.uppercased()) { replaceSearchTokens(prefixes: ["lang"], with: ["lang:\(l)"]) }
                    }
                } label: {
                    let on = hasSearchToken(prefix: "lang")
                    drawerMenuChip(on ? activeSearchTokenSummary(prefix: "lang", fallback: "Lang") : TroveL10n.t("filter.textdoc.lang", fallback: "语言"), isActive: on)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).troveNoFocusRing().fixedSize()

                Menu {
                    Button(TroveL10n.t("filter.textdoc.pages_all", fallback: "不限页数")) {
                        replaceSearchTokens(prefixes: ["pages"], with: [])
                    }
                    Button(TroveL10n.t("filterbar.pages.le20", fallback: "≤ 20 页")) { replaceSearchTokens(prefixes: ["pages"], with: ["pages<=20"]) }
                    Button(TroveL10n.t("filterbar.pages.mid", fallback: "20 – 100 页")) { replaceSearchTokens(prefixes: ["pages"], with: ["pages>=20", "pages<=100"]) }
                    Button(TroveL10n.t("filterbar.pages.ge100", fallback: "≥ 100 页")) { replaceSearchTokens(prefixes: ["pages"], with: ["pages>=100"]) }
                } label: {
                    let on = hasSearchToken(prefix: "pages")
                    drawerMenuChip(on ? activeSearchTokenSummary(prefix: "pages", fallback: "Pages") : TroveL10n.t("filter.textdoc.pages", fallback: "页数"), isActive: on)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).troveNoFocusRing().fixedSize()

                Menu {
                    Button(TroveL10n.t("filter.webarchive.site_all", fallback: "不限来源站点")) {
                        replaceSearchTokens(prefixes: ["site"], with: [])
                    }
                    ForEach(["github.com", "figma.com", "dribbble.com", "behance.net", "artstation.com"], id: \.self) { host in
                        Button(host) { replaceSearchTokens(prefixes: ["site"], with: ["site:\(host)"]) }
                    }
                } label: {
                    let on = hasSearchToken(prefix: "site")
                    drawerMenuChip(on ? activeSearchTokenSummary(prefix: "site", fallback: "Site") : TroveL10n.t("filter.webarchive.site", fallback: "站点"), isActive: on)
                }
                .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).troveNoFocusRing().fixedSize()

                drawerTraitToggleChip(title: TroveL10n.t("filter.webarchive.archive", fallback: "归档"), traitKey: "archive_inspectable")
            }
        }
    }

    private func drawerTraitToggleChip(title: String, traitKey: String) -> some View {
        let isOn = appState.filters.requiredTraits.contains(traitKey)
        return Button {
            if isOn {
                appState.filters.requiredTraits.removeAll { $0 == traitKey }
            } else {
                appState.filters.requiredTraits.append(traitKey)
            }
            appState.runQueryAndLayout()
        } label: {
            Text(title)
                .font(.caption.weight(isOn ? .semibold : .medium))
                .lineLimit(1)
                .foregroundStyle(isOn ? Color.accentColor : Color.primary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    isOn ? TroveGlassTokens.rowSelectedFill : TroveGlassTokens.recessedWellFill,
                    in: Capsule()
                )
        }
        .buttonStyle(.plain)
        .troveNoFocusRing()
        .fixedSize()
    }

    private func tokenMatchesPrefix(_ token: String, prefix: String) -> Bool {
        let lower = token.lowercased()
        guard lower.hasPrefix(prefix) else { return false }
        let rest = lower.dropFirst(prefix.count)
        return rest.hasPrefix(":") || rest.hasPrefix("=") || rest.hasPrefix(">") || rest.hasPrefix("<") || rest.hasPrefix("!")
    }

    private func hasSearchToken(prefix: String) -> Bool {
        appState.searchText
            .split(whereSeparator: \.isWhitespace)
            .contains { tokenMatchesPrefix(String($0), prefix: prefix) }
    }

    private func activeSearchTokenSummary(prefix: String, fallback: String) -> String {
        let matches = appState.searchText
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { tokenMatchesPrefix($0, prefix: prefix) }
        guard !matches.isEmpty else { return fallback }
        if matches.count == 1 {
            return matches[0]
        }
        return "\(prefix.uppercased())(\(matches.count))"
    }

    private func replaceSearchTokens(prefixes: [String], with replacements: [String]) {
        var kept = appState.searchText
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { tok in !prefixes.contains { tokenMatchesPrefix(tok, prefix: $0) } }
        kept.append(contentsOf: replacements)
        appState.searchText = kept.joined(separator: " ")
        appState.runQueryAndLayout()
    }

    private func drawerMenuChip(_ title: String, isActive: Bool) -> some View {
        HStack(spacing: 3) {
            Text(title)
                .font(.caption.weight(isActive ? .semibold : .medium))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 7.5, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .foregroundStyle(isActive ? Color.accentColor : Color.primary)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(
            isActive ? TroveGlassTokens.rowSelectedFill : TroveGlassTokens.recessedWellFill,
            in: Capsule()
        )
        .contentShape(Capsule())
    }

    private var isoChipLabel: String {
        switch (appState.filters.minISO, appState.filters.maxISO) {
        case (let lo?, let hi?): return "ISO \(lo)-\(hi)"
        case (let lo?, nil): return "ISO ≥\(lo)"
        case (nil, let hi?): return "ISO ≤\(hi)"
        case (nil, nil): return "ISO"
        }
    }

    private var durationChipLabel: String {
        switch (appState.filters.minDurationSec, appState.filters.maxDurationSec) {
        case (let lo?, let hi?): return "\(Int(lo))-\(Int(hi))s"
        case (let lo?, nil): return "≥\(Int(lo))s"
        case (nil, let hi?): return "≤\(Int(hi))s"
        case (nil, nil): return TroveL10n.t("filterbar.dur.label", fallback: "视频时长")
        }
    }

    private func pickColorWithEyedropper() {
        let sampler = NSColorSampler()
        sampler.show { picked in
            guard let srgb = picked?.usingColorSpace(.sRGB) else { return }
            let r = Int(round(max(0, min(1, srgb.redComponent)) * 255.0))
            let g = Int(round(max(0, min(1, srgb.greenComponent)) * 255.0))
            let b = Int(round(max(0, min(1, srgb.blueComponent)) * 255.0))
            let hex = String(format: "#%02X%02X%02X", r, g, b)
            Task { @MainActor in
                appState.filters.colorHex = hex
                appState.runQueryAndLayout()
                appState.showToast(TroveL10n.f("filterbar.color.sampled_toast", fallback: "已按吸色 %@ 筛选相近色调", hex))
            }
        }
    }

    private var stripDivider: some View {
        Rectangle()
            .fill(TroveGlassTokens.hairlineDivider)
            .frame(width: 1, height: 14)
            .accessibilityHidden(true)
    }

    // MARK: - Filter Criteria Menus

    private func ratingMenu(facets: QueryFacets) -> some View {
        let ratingActive = appState.filters.minRating != nil || appState.filters.exactRating != nil
        let label: String = {
            if let e = appState.filters.exactRating {
                return e == 0 ? TroveL10n.t("filterbar.rating.unrated", fallback: "未评分") : "★\(e)"
            }
            if let m = appState.filters.minRating {
                return "≥★\(m)"
            }
            return TroveL10n.t("filterbar.rating", fallback: "评分")
        }()
        return Menu {
            ratingMenuItems(facets: facets)
        } label: {
            FilterChipVisual(
                title: label,
                systemImage: ratingActive ? "star.fill" : "star",
                isActive: ratingActive
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .troveNoFocusRing()
        .fixedSize()
    }

    @ViewBuilder
    private func ratingMenuItems(facets: QueryFacets) -> some View {
        Button(TroveL10n.t("filterbar.rating.all", fallback: "全部评分")) {
            appState.filters.minRating = nil
            appState.filters.exactRating = nil
            appState.runQueryAndLayout()
        }
        let unratedCnt = facets.starCounts.first ?? 0
        Button(TroveL10n.f("filterbar.rating.unrated_n", fallback: "未评分 (%d)", unratedCnt)) {
            appState.filters.minRating = nil
            appState.filters.exactRating = 0
            appState.runQueryAndLayout()
        }
        Divider()
        ForEach([5, 4, 3, 2, 1] as [Int], id: \.self) { (n: Int) in
            let atLeast = (n..<facets.starCounts.count).reduce(0) { $0 + facets.starCounts[$1] }
            Button("≥ \(String(repeating: "★", count: n)) (\(atLeast))") {
                appState.filters.exactRating = nil
                appState.filters.minRating = n
                appState.runQueryAndLayout()
            }
        }
    }

    private func shapeMenu(facets: QueryFacets) -> some View {
        let shapeActive = appState.filters.shape != nil
        return Menu {
            shapeMenuItems(facets: facets)
        } label: {
            FilterChipVisual(
                title: appState.filters.shape?.label ?? TroveL10n.t("filterbar.shape", fallback: "比例"),
                systemImage: "aspectratio",
                isActive: shapeActive
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .troveNoFocusRing()
        .fixedSize()
    }

    @ViewBuilder
    private func shapeMenuItems(facets: QueryFacets) -> some View {
        Button(TroveL10n.t("filterbar.shape.all", fallback: "全部比例")) {
            appState.filters.shape = nil
            appState.runQueryAndLayout()
        }
        Divider()
        ForEach(ShapeFilter.allCases) { sh in
            let cnt = facets.shapeCounts.first(where: { $0.key == sh.rawValue })?.count ?? 0
            Button("\(sh.label) (\(cnt))") {
                appState.filters.shape = sh
                appState.runQueryAndLayout()
            }
        }
    }

    private var activeDomains: [DomainStat] {
        let d = appState.currentFacets.domainCounts.filter { $0.count > 0 }
        return d.isEmpty ? appState.domainCounts.filter { $0.count > 0 } : d
    }

    private var pinnedScopeDomain: AssetDomain? {
        if case .domain(let d) = appState.scope { return d }
        return nil
    }

    private var pinnedScopeFormatKey: String? {
        if case .format(let fk) = appState.scope { return fk }
        return nil
    }

    private func formatBucketLabel(for key: String) -> String {
        activeFormats.first(where: { $0.key == key })?.label
            ?? appState.formatCounts.first(where: { $0.key == key })?.label
            ?? key.uppercased()
    }

    private func formatMenu() -> some View {
        let pinnedDom = pinnedScopeDomain
        let pinnedFmt = pinnedScopeFormatKey
        let filterDom = (pinnedDom == nil) ? appState.filters.domain.flatMap { $0 == .unknown ? nil : $0 } : nil
        let filterFmt = (pinnedFmt == nil) ? appState.filters.formatKey : nil
        let filterRep = appState.filters.representation
        let fmtActive = (filterDom != nil || filterFmt != nil || filterRep != nil)

        let fLabel: String = {
            if let dom = filterDom, let rep = filterRep {
                return "\(dom.displayName) · \(rep.displayName)"
            }
            if let dom = filterDom {
                return dom.displayName
            }
            if let fk = filterFmt {
                return formatBucketLabel(for: fk)
            }
            if let rep = filterRep {
                return rep.displayName
            }
            if let pinnedDom {
                return pinnedDom.displayName
            }
            if let pinnedFmt {
                return formatBucketLabel(for: pinnedFmt)
            }
            return TroveL10n.t("filter.domain_or_format", fallback: "域 / 格式")
        }()

        let chipIcon: String = {
            if let dom = filterDom ?? pinnedDom {
                return dom.sfSymbol
            }
            if let rep = filterRep {
                return rep.sfSymbol
            }
            return "square.stack.3d.up"
        }()

        let chipHelp: String = {
            if let pinnedDom {
                return TroveL10n.f(
                    "filterbar.fmt.pinned_dom_help",
                    fallback: "侧边栏已固定资产域「%@」，可继续按载体形态或格式桶细分",
                    pinnedDom.displayName
                )
            }
            if let pinnedFmt {
                return TroveL10n.f(
                    "filterbar.fmt.pinned_fmt_help",
                    fallback: "侧边栏已固定格式「%@」，可继续按资产域或载体形态细分",
                    formatBucketLabel(for: pinnedFmt)
                )
            }
            return TroveL10n.t("filterbar.fmt.help", fallback: "按资产域、载体形态或格式桶筛选")
        }()

        return Menu {
            formatMenuItems()
        } label: {
            FilterChipVisual(
                title: fLabel,
                systemImage: chipIcon,
                isActive: fmtActive
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .troveNoFocusRing()
        .fixedSize()
        .help(chipHelp)
    }

    @ViewBuilder
    private func formatMenuItems() -> some View {
        let pinnedDom = pinnedScopeDomain
        let pinnedFmt = pinnedScopeFormatKey
        let hasFilterSelection = (appState.filters.formatKey != nil
            || appState.filters.domain != nil
            || appState.filters.representation != nil)

        if let pinnedDom {
            Button {} label: {
                Label(
                    TroveL10n.f("filterbar.fmt.pinned_fmt", fallback: "侧边栏已固定：%@", pinnedDom.displayName),
                    systemImage: "pin.fill"
                )
            }
            .disabled(true)
            Divider()
        } else if let pinnedFmt {
            Button {} label: {
                Label(
                    TroveL10n.f("filterbar.fmt.pinned_fmt", fallback: "侧边栏已固定：%@", formatBucketLabel(for: pinnedFmt)),
                    systemImage: "pin.fill"
                )
            }
            .disabled(true)
            Divider()
        }

        Button {
            appState.filters.formatKey = nil
            appState.filters.domain = nil
            appState.filters.representation = nil
            appState.runQueryAndLayout()
        } label: {
            let allTitle = TroveL10n.t("filter.all_domains_formats", fallback: "全部域与格式")
            if !hasFilterSelection {
                Label(allTitle, systemImage: "checkmark")
            } else {
                Text(allTitle)
            }
        }

        if !activeDomains.isEmpty {
            Divider()
            Section(TroveL10n.t("sidebar.section.domains", fallback: "资产域")) {
                ForEach(activeDomains) { stat in
                    let isPinned = (pinnedDom == stat.domain)
                    let isSelected = isPinned || (pinnedDom == nil && appState.filters.domain == stat.domain)
                    Button {
                        if appState.filters.domain == stat.domain {
                            appState.filters.domain = nil
                        } else {
                            appState.filters.domain = stat.domain
                            appState.filters.formatKey = nil
                        }
                        appState.runQueryAndLayout()
                    } label: {
                        let title = "\(stat.label) (\(stat.count))"
                        if isSelected {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Label(title, systemImage: stat.sfSymbol)
                        }
                    }
                    .disabled(pinnedDom != nil)
                }
            }
        }
        Divider()
        Section(TroveL10n.t("groupby.representation", fallback: "载体形态")) {
            ForEach(AssetRepresentation.allCases) { rep in
                let isSelected = (appState.filters.representation == rep)
                Button {
                    if isSelected {
                        appState.filters.representation = nil
                    } else {
                        appState.filters.representation = rep
                        appState.filters.formatKey = nil
                    }
                    appState.runQueryAndLayout()
                } label: {
                    if isSelected {
                        Label(rep.displayName, systemImage: "checkmark")
                    } else {
                        Label(rep.displayName, systemImage: rep.sfSymbol)
                    }
                }
            }
        }
        if !activeFormats.isEmpty {
            Divider()
            Section(TroveL10n.t("filter.formats", fallback: "格式桶")) {
                ForEach(activeFormats) { fmt in
                    let isPinned = (pinnedFmt == fmt.key)
                    let isSelected = isPinned || (pinnedFmt == nil && appState.filters.formatKey == fmt.key)
                    Button {
                        if appState.filters.formatKey == fmt.key {
                            appState.filters.formatKey = nil
                        } else {
                            appState.filters.formatKey = fmt.key
                            appState.filters.domain = nil
                            appState.filters.representation = nil
                        }
                        appState.runQueryAndLayout()
                    } label: {
                        let title = "\(fmt.label) (\(fmt.count))"
                        if isSelected {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                    .disabled(pinnedFmt != nil)
                }
            }
        }
    }

    private func resolutionMenu(facets: QueryFacets) -> some View {
        let resActive = appState.filters.resolution != nil
        return Menu {
            resolutionMenuItems(facets: facets)
        } label: {
            FilterChipVisual(
                title: appState.filters.resolution?.label ?? TroveL10n.t("inspector.motion.resolution", fallback: "分辨率"),
                systemImage: "viewfinder",
                isActive: resActive
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .troveNoFocusRing()
        .fixedSize()
    }

    @ViewBuilder
    private func resolutionMenuItems(facets: QueryFacets) -> some View {
        Button(TroveL10n.t("filterbar.res.all", fallback: "全部分辨率")) {
            appState.filters.resolution = nil
            appState.runQueryAndLayout()
        }
        Divider()
        Button("4K+ (\(facets.uhdCount))") {
            appState.filters.resolution = .uhd
            appState.runQueryAndLayout()
        }
        Button("HD+ (\(facets.hdCount))") {
            appState.filters.resolution = .hd
            appState.runQueryAndLayout()
        }
        Button(TroveL10n.f("filterbar.res.small_n", fallback: "小图 <1280 (%d)", facets.smallCount)) {
            appState.filters.resolution = .small
            appState.runQueryAndLayout()
        }
    }

    private func dateMenu() -> some View {
        let dateActive = appState.filters.dateRange != nil
        return Menu {
            dateMenuItems()
        } label: {
            FilterChipVisual(
                title: appState.filters.dateRange?.label ?? TroveL10n.t("filterbar.date", fallback: "时间"),
                systemImage: "calendar",
                isActive: dateActive
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .troveNoFocusRing()
        .fixedSize()
    }

    @ViewBuilder
    private func dateMenuItems() -> some View {
        Button(TroveL10n.t("filterbar.date.all", fallback: "全部时间")) {
            appState.filters.dateRange = nil
            appState.runQueryAndLayout()
        }
        Divider()
        ForEach(DateRangeFilter.allCases) { dr in
            Button(dr.label) {
                appState.filters.dateRange = dr
                appState.runQueryAndLayout()
            }
        }
    }

    private func cloudStatusMenu() -> some View {
        let active = appState.cloudFilterMode != .all
        return Menu {
            ForEach(CloudFilterMode.allCases) { mode in
                Button {
                    appState.setCloudFilterMode(mode)
                } label: {
                    if appState.cloudFilterMode == mode {
                        Label(mode.label, systemImage: "checkmark")
                    } else {
                        Label(mode.label, systemImage: mode.sfSymbol)
                    }
                }
            }
        } label: {
            FilterChipVisual(
                title: active ? appState.cloudFilterMode.label : TroveL10n.t("filterbar.cloud", fallback: "云端"),
                systemImage: appState.cloudFilterMode.sfSymbol,
                isActive: active
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .troveNoFocusRing()
        .fixedSize()
        .help(TroveL10n.t("filterbar.cloud.help", fallback: "按 iCloud 本地/云端驻留状态筛选"))
    }

    private func triageMenu() -> some View {
        let tf = appState.filters.triageFilter
        let triageTitle: String = {
            switch tf {
            case .pick: return TroveL10n.t("inspector.triage.pick", fallback: "精选")
            case .reject: return TroveL10n.t("inspector.triage.reject", fallback: "淘汰")
            case .none?: return TroveL10n.t("filterbar.triage.unflagged", fallback: "未标记")
            case nil: return TroveL10n.t("filterbar.triage", fallback: "审片")
            }
        }()
        return Menu {
            triageMenuItems()
        } label: {
            FilterChipVisual(
                title: triageTitle,
                systemImage: tf == .pick ? "checkmark.circle.fill" : "checklist",
                isActive: tf != nil
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .troveNoFocusRing()
        .fixedSize()
    }

    @ViewBuilder
    private func triageMenuItems() -> some View {
        Button(TroveL10n.t("filterbar.triage.all", fallback: "全部审片状态")) {
            appState.filters.triageFilter = nil
            appState.runQueryAndLayout()
        }
        Divider()
        Button(TroveL10n.f("filterbar.triage.pick_n", fallback: "仅精选 (%d)", appState.extendedMeta.triagePickIds.count)) {
            appState.filters.triageFilter = .pick
            appState.runQueryAndLayout()
        }
        Button(TroveL10n.f("filterbar.triage.reject_n", fallback: "仅淘汰 (%d)", appState.extendedMeta.triageRejectIds.count)) {
            appState.filters.triageFilter = .reject
            appState.runQueryAndLayout()
        }
        Button(TroveL10n.t("filterbar.triage.unflagged_only", fallback: "仅未标记")) {
            appState.filters.triageFilter = TriageFlag.none
            appState.runQueryAndLayout()
        }
    }

    private func excludeMenu() -> some View {
        let exCnt = appState.filters.excludedShapes.count + appState.filters.excludedTags.count + appState.filters.excludedExts.count
        return Menu {
            excludeMenuItems()
        } label: {
            FilterChipVisual(
                title: exCnt > 0
                    ? TroveL10n.f("filterbar.excl_n", fallback: "排除 %d", exCnt)
                    : TroveL10n.t("filterbar.excl", fallback: "排除"),
                systemImage: "minus.circle",
                isActive: exCnt > 0,
                warningTint: true
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .troveNoFocusRing()
        .fixedSize()
    }

    @ViewBuilder
    private func excludeMenuItems() -> some View {
        let totalEx = appState.filters.excludedShapes.count + appState.filters.excludedTags.count + appState.filters.excludedExts.count
        if totalEx > 0 {
            Button(TroveL10n.f("filterbar.excl.clear_n", fallback: "清除全部排除项 (%d)", totalEx)) {
                appState.filters.excludedShapes.removeAll()
                appState.filters.excludedTags.removeAll()
                appState.filters.excludedExts.removeAll()
                appState.runQueryAndLayout()
            }
            Divider()
        }

        Menu(TroveL10n.t("filterbar.excl.shapes", fallback: "排除版式")) {
            if let curShape = appState.filters.shape {
                Button(TroveL10n.f("filterbar.excl.switch_shape", fallback: "改为排除「%@」", curShape.label)) {
                    appState.filters.shape = nil
                    if !appState.filters.excludedShapes.contains(curShape) {
                        appState.filters.excludedShapes.append(curShape)
                    }
                    appState.runQueryAndLayout()
                }
                Divider()
            }
            ForEach(ShapeFilter.allCases) { sh in
                let ex = appState.filters.excludedShapes.contains(sh)
                Button(
                    ex
                        ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", sh.label)
                        : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", sh.label)
                ) {
                    if ex {
                        appState.filters.excludedShapes.removeAll { $0 == sh }
                    } else {
                        appState.filters.excludedShapes.append(sh)
                    }
                    appState.runQueryAndLayout()
                }
            }
        }

        Menu(TroveL10n.t("filterbar.excl.exts", fallback: "排除扩展名")) {
            let extCandidates: [String] = {
                var list = appState.exts.prefix(16).map(\.ext)
                for ex in appState.filters.excludedExts where !list.contains(ex) {
                    list.insert(ex, at: 0)
                }
                return list
            }()
            if extCandidates.isEmpty {
                Text(TroveL10n.t("filterbar.excl.no_exts", fallback: "暂无可用扩展名"))
            } else {
                ForEach(extCandidates, id: \.self) { ext in
                    let ex = appState.filters.excludedExts.contains(ext)
                    let extTok = ".\(ext.uppercased())"
                    Button(
                        ex
                            ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", extTok)
                            : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", extTok)
                    ) {
                        if ex {
                            appState.filters.excludedExts.removeAll { $0 == ext }
                        } else {
                            appState.filters.excludedExts.append(ext)
                        }
                        appState.runQueryAndLayout()
                    }
                }
            }
        }

        Menu(TroveL10n.t("filterbar.excl.tags", fallback: "排除标签")) {
            let tagCandidates: [String] = {
                var list = appState.tags.prefix(20).map(\.name)
                for ex in appState.filters.excludedTags where !list.contains(ex) {
                    list.insert(ex, at: 0)
                }
                return list
            }()
            if tagCandidates.isEmpty {
                Text(TroveL10n.t("filterbar.excl.no_tags", fallback: "暂无可用标签"))
            } else {
                ForEach(tagCandidates, id: \.self) { tag in
                    let ex = appState.filters.excludedTags.contains(tag)
                    let tagTok = "#\(tag)"
                    Button(
                        ex
                            ? TroveL10n.f("filterbar.excl.excluded_fmt", fallback: "✓ 已排除 %@", tagTok)
                            : TroveL10n.f("filterbar.excl.item_fmt", fallback: "排除 %@", tagTok)
                    ) {
                        if ex {
                            appState.filters.excludedTags.removeAll { $0 == tag }
                        } else {
                            appState.filters.excludedTags.append(tag)
                        }
                        appState.runQueryAndLayout()
                    }
                }
            }
        }
    }

    private func overflowMoreMenu(
        facets: QueryFacets,
        includeRating: Bool,
        includeShape: Bool,
        includeFormat: Bool,
        includeDate: Bool
    ) -> some View {
        let exCnt = appState.filters.excludedShapes.count + appState.filters.excludedTags.count + appState.filters.excludedExts.count
        var overflowActiveCount = 0
        if includeRating && (appState.filters.minRating != nil || appState.filters.exactRating != nil) { overflowActiveCount += 1 }
        if includeShape && appState.filters.shape != nil { overflowActiveCount += 1 }
        if includeFormat && (appState.filters.formatKey != nil || appState.filters.domain != nil || appState.filters.representation != nil) { overflowActiveCount += 1 }
        if includeDate && appState.filters.dateRange != nil { overflowActiveCount += 1 }
        if appState.filters.resolution != nil { overflowActiveCount += 1 }
        if appState.filters.triageFilter != nil { overflowActiveCount += 1 }
        if exCnt > 0 { overflowActiveCount += 1 }
        if appState.isICloudLibrary && appState.cloudFilterMode != .all { overflowActiveCount += 1 }

        let baseTitle = includeRating
            ? TroveL10n.t("filterbar.criteria", fallback: "条件")
            : TroveL10n.t("filterbar.more", fallback: "更多")
        let title = overflowActiveCount > 0 ? "\(baseTitle) \(overflowActiveCount)" : baseTitle

        return Menu {
            if includeRating {
                Menu(TroveL10n.t("filterbar.rating", fallback: "评分")) {
                    ratingMenuItems(facets: facets)
                }
            }
            if includeShape {
                Menu(TroveL10n.t("filterbar.shape", fallback: "比例")) {
                    shapeMenuItems(facets: facets)
                }
            }
            if includeFormat {
                Menu(TroveL10n.t("filter.domain_or_format", fallback: "域 / 格式")) {
                    formatMenuItems()
                }
            }
            Menu(TroveL10n.t("inspector.motion.resolution", fallback: "分辨率")) {
                resolutionMenuItems(facets: facets)
            }
            if includeDate {
                Menu(TroveL10n.t("filterbar.date", fallback: "时间")) {
                    dateMenuItems()
                }
            }
            Menu(TroveL10n.t("filterbar.triage", fallback: "审片")) {
                triageMenuItems()
            }
            Menu(TroveL10n.t("filterbar.excl", fallback: "排除")) {
                excludeMenuItems()
            }
            if appState.isICloudLibrary {
                Menu(TroveL10n.t("filterbar.cloud.status", fallback: "云端状态")) {
                    ForEach(CloudFilterMode.allCases) { mode in
                        Button {
                            appState.setCloudFilterMode(mode)
                        } label: {
                            if appState.cloudFilterMode == mode {
                                Label(mode.label, systemImage: "checkmark")
                            } else {
                                Label(mode.label, systemImage: mode.sfSymbol)
                            }
                        }
                    }
                }
            }
        } label: {
            FilterChipVisual(
                title: title,
                systemImage: includeRating ? "line.3.horizontal.decrease" : "ellipsis.circle",
                isActive: overflowActiveCount > 0
            )
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .troveNoFocusRing()
        .fixedSize()
    }
}

// MARK: - Filter Bar Micro-Components (Hover-Aware, Zero Focus Ring, Fixed Hit Slots)

private struct FilterChipVisual: View {
    let title: String
    let systemImage: String
    var chevronImage: String = "chevron.down"
    let isActive: Bool
    var warningTint: Bool = false

    @ViewState private var isHovered: Bool = false

    private var activeTint: Color {
        warningTint ? Color.orange : Color.accentColor
    }

    var body: some View {
        HStack(spacing: 3.5) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .lineLimit(1)
            Image(systemName: chevronImage)
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.tertiary)
        }
        .foregroundStyle(isActive ? activeTint : Color.primary)
        .padding(.horizontal, 6.5)
        .padding(.vertical, 4)
        .background(
            isActive
                ? activeTint.opacity(isHovered ? 0.20 : 0.14)
                : (isHovered ? TroveGlassTokens.rowHoverFill : Color.clear),
            in: Capsule()
        )
        .contentShape(Capsule())
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }
}

private struct FilterActionCapsuleButton: View {
    let title: String?
    let systemImage: String
    let foreground: Color
    var hoverTint: Color = TroveGlassTokens.rowHoverFill
    let isDisabled: Bool
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 12, weight: .medium))
                if let title {
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(foreground)
            .padding(.horizontal, title == nil ? 7 : 8.5)
            .padding(.vertical, 4)
            .background(
                (isHovered && !isDisabled) ? hoverTint : Color.clear,
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .disabled(isDisabled)
        .fixedSize()
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }
}

private struct FilterColorSwatchButton: View {
    let color: Color
    let isSelected: Bool
    let useDarkCheckmark: Bool
    let animationsEnabled: Bool
    let accessibilityLabelText: String
    let helpText: String
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            ZStack {
                if isSelected {
                    Circle()
                        .strokeBorder(Color.accentColor, lineWidth: 1.5)
                        .frame(width: 17.5, height: 17.5)
                }

                Circle()
                    .fill(color)
                    .frame(width: 13, height: 13)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(isHovered ? 0.28 : 0.16), lineWidth: 0.6)
                    )
                    .overlay(
                        Image(systemName: "checkmark")
                            .font(.system(size: 7, weight: .bold))
                            .foregroundStyle(useDarkCheckmark ? Color.black.opacity(0.85) : Color.white)
                            .opacity(isSelected ? 1 : 0)
                    )
                    .scaleEffect((isHovered && !reduceMotion && animationsEnabled) ? 1.12 : 1.0)
            }
            .frame(width: 18, height: 18)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .troveNoFocusRing()
        .accessibilityLabel(accessibilityLabelText)
        .help(helpText)
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .troveMotion(TroveMotion.subtleState, value: isSelected, enabled: animationsEnabled)
    }
}

// MARK: - Expanded Smart Folder Condition Serialization (Preserves Triage, Taxonomy, EXIF, AI & Exclusions)

extension ActiveFilters {
    /// Serializes ALL Rust-supported `ActiveFilters` criteria (plus active Video/Font Workspace Lens filters)
    /// into a canonical `trove-conditions` JSON array, extending `buildConditionsJSON()` with triage, domain,
    /// representation, traits, person, camera, lens, AI generator/model/LoRA/prompt, excluded tags/extensions,
    /// and Video/Font lens rules so saving a Smart Folder never silently drops them.
    @MainActor
    func buildExpandedSmartFolderConditionsJSON(
        extraSmartFolderConditions: [[String: Any]]? = nil,
        activeVideoLens: VideoLensState? = nil,
        activeFontLens: FontLensState? = nil
    ) -> String? {
        var groups: [[String: Any]] = []
        if let baseStr = buildConditionsJSON(extraSmartFolderConditions: extraSmartFolderConditions),
           let baseData = baseStr.data(using: .utf8),
           let baseGroups = try? JSONSerialization.jsonObject(with: baseData) as? [[String: Any]]
        {
            groups.append(contentsOf: baseGroups)
        } else if let extra = extraSmartFolderConditions {
            groups.append(contentsOf: extra)
        }

        var extraRules: [[String: Any]] = []
        var mergedTraits = requiredTraits
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var effectiveDomain = (domain != nil && domain != .unknown) ? domain : nil

        if let tf = triageFilter {
            let val: String = {
                switch tf {
                case .pick: return "pick"
                case .reject: return "reject"
                case .none: return "none"
                }
            }()
            extraRules.append([
                "property": "triage",
                "method": "equal",
                "value": val,
            ])
        }

        if let vl = activeVideoLens, vl.isAnyFilterActive {
            if effectiveDomain == nil {
                effectiveDomain = .motionVideo
            }
            if vl.aspectRatio != .all {
                extraRules.append([
                    "property": "aspectRatio",
                    "method": "equal",
                    "value": vl.aspectRatio.rawValue,
                ])
            }
            switch vl.duration {
            case .all: break
            case .micro:
                extraRules.append(["property": "duration", "method": "<", "value": [5, 0], "unit": "s"])
            case .short:
                extraRules.append(["property": "duration", "method": "between", "value": [5, 15], "unit": "s"])
            case .medium:
                extraRules.append(["property": "duration", "method": "between", "value": [15, 60], "unit": "s"])
            case .long:
                extraRules.append(["property": "duration", "method": "between", "value": [60, 300], "unit": "s"])
            case .extended:
                extraRules.append(["property": "duration", "method": ">=", "value": [300, 0], "unit": "s"])
            }
            switch vl.fps {
            case .all: break
            case .cinema24:
                extraRules.append(["property": "fps", "method": "between", "value": [23.5, 24.5]])
            case .pal25:
                extraRules.append(["property": "fps", "method": "between", "value": [24.5, 25.5]])
            case .ntsc30:
                extraRules.append(["property": "fps", "method": "between", "value": [29.5, 30.5]])
            case .smooth50_60:
                extraRules.append(["property": "fps", "method": "between", "value": [49.5, 60.5]])
            case .highFrame120Plus:
                extraRules.append(["property": "fps", "method": ">=", "value": [119, 0]])
            }
            switch vl.resolution {
            case .all: break
            case .uhd8k, .uhd4k, .qhd2k, .fhd1080p:
                extraRules.append(["property": "resolutionTier", "method": "equal", "value": vl.resolution.rawValue])
            case .hd720OrLess:
                extraRules.append(["property": "height", "method": "<=", "value": [720, 0]])
            }
            if vl.codec != .all {
                extraRules.append(["property": "videoCodec", "method": "contain", "value": vl.codec.rawValue])
            }
            switch vl.audioPresence {
            case .all: break
            case .withAudio:
                extraRules.append(["property": "hasAudio", "method": "equal", "value": "true"])
            case .silent:
                extraRules.append(["property": "hasAudio", "method": "equal", "value": "false"])
            }
            switch vl.watchStatus {
            case .all: break
            case .unwatched:
                extraRules.append(["property": "playCount", "method": "=", "value": [0, 0]])
            case .watched:
                extraRules.append(["property": "playCount", "method": ">=", "value": [1, 0]])
            case .frequent:
                extraRules.append(["property": "playCount", "method": ">=", "value": [3, 0]])
            case .stale30d:
                extraRules.append(["property": "lastViewedDays", "method": ">=", "value": [30, 0]])
            }
            if vl.requireHDR && !mergedTraits.contains("hdr") {
                mergedTraits.append("hdr")
            }
            if vl.requireAlpha && !mergedTraits.contains("has_alpha") {
                mergedTraits.append("has_alpha")
            }
            if vl.requireTranscript && !mergedTraits.contains("has_transcript") {
                mergedTraits.append("has_transcript")
            }
            if vl.requireLog {
                extraRules.append(["property": "logProfile", "method": "not-empty"])
            }
            if vl.requireBookmarks {
                extraRules.append(["property": "videoBookmarks", "method": ">=", "value": [1, 0]])
            }
        }

        if let fl = activeFontLens, fl.hasActiveFontFilters {
            if effectiveDomain == nil {
                effectiveDomain = .typography
            }
            if fl.cjkFilter != .all {
                extraRules.append(["property": "fontCjk", "method": "equal", "value": fl.cjkFilter.rawValue])
            }
            if fl.commercialOnly {
                extraRules.append(["property": "fontLicense", "method": "contain", "value": "commercial"])
            }
            if fl.styleFilter != .all {
                extraRules.append(["property": "fontStyle", "method": "equal", "value": fl.styleFilter.rawValue])
            }
        }

        if let dom = effectiveDomain, dom != .unknown {
            extraRules.append([
                "property": "domain",
                "method": "equal",
                "value": dom.wireKey,
            ])
        }

        if let rep = representation {
            extraRules.append([
                "property": "representation",
                "method": "equal",
                "value": rep.wireKey,
            ])
        }

        if !mergedTraits.isEmpty {
            extraRules.append([
                "property": "traits",
                "method": "intersection",
                "value": mergedTraits,
            ])
        }

        if let p = person?.trimmingCharacters(in: .whitespacesAndNewlines), !p.isEmpty {
            extraRules.append([
                "property": "person",
                "method": "union",
                "value": [p],
            ])
        }

        let cam = cameraFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cam.isEmpty {
            extraRules.append([
                "property": "camera",
                "method": "contain",
                "value": cam,
            ])
        }

        let lens = lensFilter.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lens.isEmpty {
            extraRules.append([
                "property": "lens",
                "method": "contain",
                "value": lens,
            ])
        }

        let gen = aiGenerator.trimmingCharacters(in: .whitespacesAndNewlines)
        if !gen.isEmpty {
            extraRules.append([
                "property": "generator",
                "method": "contain",
                "value": gen,
            ])
        }

        let mdl = aiModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !mdl.isEmpty {
            extraRules.append([
                "property": "model",
                "method": "contain",
                "value": mdl,
            ])
        }

        if hasAIPromptOnly {
            extraRules.append([
                "property": "prompt",
                "method": "not-empty",
            ])
        }

        let lora = aiLora.trimmingCharacters(in: .whitespacesAndNewlines)
        if !lora.isEmpty {
            groups.append([
                "match": "OR",
                "rules": [
                    ["property": "lora", "method": "union", "value": [lora]],
                    ["property": "prompt", "method": "contain", "value": lora],
                ],
            ])
        }

        let cleanExclTags = excludedTags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        if !cleanExclTags.isEmpty {
            extraRules.append([
                "property": "tags",
                "method": "identity",
                "value": cleanExclTags,
            ])
        }

        for exExt in excludedExts {
            let cleanExt = exExt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !cleanExt.isEmpty else { continue }
            extraRules.append([
                "property": "type",
                "method": "unequal",
                "value": cleanExt,
            ])
        }

        if !extraRules.isEmpty {
            groups.append(["match": "AND", "rules": extraRules])
        }

        guard !groups.isEmpty,
              let data = try? JSONSerialization.data(withJSONObject: groups),
              let str = String(data: data, encoding: .utf8)
        else { return nil }
        return str
    }
}

extension AppState {
    func saveCurrentFilterAsSmartFolderExpanded(name: String) {
        guard libHandle != nil else { return }
        guard guardWritableForLibraryMutation() else { return }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return }
        let activeVideoLens: VideoLensState? = (lensState.resolvedLens == .videoWall && videoLensState.isAnyFilterActive)
            ? videoLensState
            : nil
        let activeFontLens: FontLensState? = (lensState.resolvedLens == .fontTryoutWall && fontLensState.hasActiveFontFilters)
            ? fontLensState
            : nil
        guard let condStr = filters.buildExpandedSmartFolderConditionsJSON(
            activeVideoLens: activeVideoLens,
            activeFontLens: activeFontLens
        ),
              let data = condStr.data(using: .utf8),
              let conds = try? JSONSerialization.jsonObject(with: data)
        else {
            showToast(TroveL10n.t("filterbar.save_smart.need_condition", fallback: "请先开启至少一个结构化筛选条件"))
            return
        }
        let pathSnap = libraryPath
        let params: [String: Any] = ["name": cleanName, "conditions": conds]
        performSerializedWrite(
            operation: { handle, jdir in
                handle.runAction(name: "smartfolder.create", params: params, dryRun: false, journalDir: jdir)
            },
            onComplete: { st, handle, ok, res, sum in
                if ok {
                    if let sum {
                        st.applySummaryDict(sum, fallbackPath: pathSnap, itemCount: handle.itemCount)
                    } else {
                        st.refreshSummary()
                    }
                    st.showToast(TroveL10n.f("filterbar.save_smart.saved_toast", fallback: "已保存为智能文件夹「%@」", cleanName))
                } else {
                    st.showToast((res?["message"] as? String) ?? TroveL10n.t("filterbar.save_smart.failed_toast", fallback: "保存智能文件夹失败"))
                }
            }
        )
    }
}
