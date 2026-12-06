import AppKit
import SwiftUI

struct InspectorScopeOverview: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var faceEngine: FaceRecognitionEngine
    @ObservedObject private var aiModels: AIModelManager
    @ObservedObject private var extendedMeta: ExtendedMetadataStore
    @ObservedObject private var connectorStore = MoodboardConnectorStore.shared

    @ViewState private var isManageTagsHovered: Bool = false
    @ViewState private var isPersonFavHovered: Bool = false
    @ViewState private var showThresholdPopover: Bool = false
    @ViewState private var thresholdDraft: Float = 0.48
    @ViewState private var showIgnoredFacesTrash: Bool = false
    @ViewState private var renamingPerson: FacePersonRecord? = nil
    @ViewState private var mergingSource: FacePersonRecord? = nil
    @ViewState private var managingFacesPerson: FacePersonRecord? = nil

    init(appState: AppState) {
        self.appState = appState
        self._faceEngine = ObservedObject(wrappedValue: appState.faceEngine)
        self._aiModels = ObservedObject(wrappedValue: appState.aiModels)
        self._extendedMeta = ObservedObject(wrappedValue: appState.extendedMeta)
    }

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    private static func filterHex(forColorBucketKey key: String) -> String? {
        switch key.lowercased() {
        case "red": return "#FF3B30"
        case "orange": return "#FF9500"
        case "yellow": return "#FFCC00"
        case "green": return "#34C759"
        case "cyan", "aqua", "teal": return "#32ADE6"
        case "blue": return "#007AFF"
        case "purple": return "#AF52DE"
        case "pink", "magenta": return "#FF2D55"
        case "brown": return "#996B42"
        case "white", "gray", "grey", "black": return "grayscale"
        default: return nil
        }
    }

    var body: some View {
        let facets = appState.currentFacets

        Group {
            if appState.scope == .people {
                peopleOverviewInspector
            } else if case .person(let personName) = appState.scope {
                personDetailInspector(personName: personName, facets: facets)
            } else if appState.scope == .moodboards {
                moodboardScopeInspector
            } else {
                standardScopeInspector(facets: facets)
            }
        }
        .sheet(item: $renamingPerson) { person in
            PersonRenameSheet(appState: appState, faceEngine: faceEngine, person: person)
        }
        .sheet(item: $mergingSource) { src in
            PersonMergeSheet(appState: appState, faceEngine: faceEngine, source: src)
        }
        .sheet(item: $managingFacesPerson) { person in
            PersonFacesDetailSheet(
                appState: appState,
                faceEngine: faceEngine,
                person: person,
                onRequestRename: { p in
                    managingFacesPerson = nil
                    DispatchQueue.main.async {
                        renamingPerson = p
                    }
                },
                onOpenItemInLightbox: { itemId in
                    managingFacesPerson = nil
                    appState.openItemInLightboxFromPeople(itemId: itemId, highlightPersonId: person.id)
                }
            )
        }
        .sheet(isPresented: $showIgnoredFacesTrash) {
            IgnoredFacesTrashSheet(appState: appState, faceEngine: faceEngine)
        }
    }

    private func standardScopeInspector(facets: QueryFacets) -> some View {
        VStack(alignment: .leading, spacing: 15) {
            InspectorScopeHeaderView(
                symbol: appState.currentScopeSymbol,
                title: appState.currentScopeTitle,
                subtitle: appState.currentScopeSubtitle
            )
            .equatable()

            TroveGlassDivider()

            statusAndReadOnlySection

            ratingDistributionSection(starCounts: facets.starCounts)

            if !facets.formatCounts.isEmpty {
                TroveGlassDivider()
                formatDistributionSection(formatCounts: facets.formatCounts)
            }

            if !facets.colorCounts.isEmpty {
                TroveGlassDivider()
                colorDistributionSection(colorCounts: facets.colorCounts)
            }

            if !facets.topTags.isEmpty {
                TroveGlassDivider()
                topTagsSection(topTags: facets.topTags)
            }

            TroveGlassDivider()
            libraryInfoSection(initiallyExpanded: true)
        }
    }

    // MARK: - Moodboard Scope Inspector (`scope == .moodboards`)

    private var moodboardScopeInspector: some View {
        let boards = extendedMeta.doc.moodboards
        let activeBoard: MoodboardDoc? = {
            if let bid = appState.activeMoodboardId,
               let hit = boards.first(where: { $0.id == bid })
            {
                return hit
            }
            return boards.first
        }()
        let nodes = activeBoard?.items ?? []
        let assetCount = nodes.filter { $0.kind == .image || $0.kind == .pageExcerpt }.count
        let annotationCount = nodes.count - assetCount
        let lockedCount = nodes.filter(\.locked).count
        let libKey = appState.libraryPath.isEmpty ? "" : TrovePaths.libraryKey(for: URL(fileURLWithPath: appState.libraryPath))
        let connectorCount = (activeBoard != nil && !libKey.isEmpty)
            ? connectorStore.connectors(forBoardId: activeBoard!.id, libKey: libKey).count
            : 0

        let subtitle: String = {
            if boards.isEmpty {
                return TroveL10n.t("inspector.moodboard.empty_subtitle", fallback: "尚未创建情绪板")
            }
            return TroveL10n.f(
                "inspector.moodboard.subtitle_fmt",
                fallback: "共 %lld 个画板 · 当前 %lld 项元素",
                boards.count,
                nodes.count
            )
        }()

        return VStack(alignment: .leading, spacing: 15) {
            InspectorScopeHeaderView(
                symbol: "rectangle.3.group",
                title: activeBoard?.name ?? TroveL10n.termMoodboard,
                subtitle: subtitle
            )
            .equatable()

            TroveGlassDivider()

            statusAndReadOnlySection

            InspectorDisclosureSection(
                TroveL10n.t("inspector.moodboard.overview_title", fallback: "画板概览"),
                initiallyExpanded: true,
                animationsEnabled: animationsEnabled
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    VStack(spacing: 4) {
                        inspectorMetricRow(
                            symbol: "photo.on.rectangle.angled",
                            label: TroveL10n.t("inspector.moodboard.asset_nodes", fallback: "素材节点"),
                            value: TroveFormat.count(assetCount)
                        )
                        inspectorMetricRow(
                            symbol: "note.text",
                            label: TroveL10n.t("inspector.moodboard.annotation_nodes", fallback: "便签 / 分区 / 色卡"),
                            value: TroveFormat.count(annotationCount)
                        )
                        inspectorMetricRow(
                            symbol: "point.topleft.down.to.point.bottomright.curvepath",
                            label: TroveL10n.t("inspector.moodboard.connectors", fallback: "关系连线"),
                            value: TroveFormat.count(connectorCount)
                        )
                        if lockedCount > 0 {
                            inspectorMetricRow(
                                symbol: "lock",
                                label: TroveL10n.t("inspector.moodboard.locked_nodes", fallback: "已锁定节点"),
                                value: TroveFormat.count(lockedCount)
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)

                    if nodes.isEmpty {
                        Text(
                            TroveL10n.t(
                                "inspector.moodboard.empty_hint",
                                fallback: "可从主画布拖入素材，或在画板内粘贴图片、右键添加便签、分区与色卡。"
                            )
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if boards.count > 1 {
                TroveGlassDivider()

                InspectorDisclosureSection(
                    TroveL10n.t("inspector.moodboard.boards_title", fallback: "切换画板"),
                    initiallyExpanded: true,
                    animationsEnabled: animationsEnabled
                ) {
                    VStack(spacing: 4) {
                        ForEach(boards) { board in
                            let isCurrent = board.id == activeBoard?.id
                            Button {
                                appState.activeMoodboardId = board.id
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: isCurrent ? "checkmark.circle.fill" : "rectangle.3.group")
                                        .font(.caption)
                                        .foregroundStyle(isCurrent ? Color.accentColor : Color.secondary)
                                    Text(board.name)
                                        .font(.caption.weight(isCurrent ? .semibold : .regular))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Spacer(minLength: 4)
                                    Text(TroveFormat.count(board.items.count))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(
                                    isCurrent ? Color.accentColor.opacity(0.12) : Color.clear,
                                    in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .troveNoFocusRing()
                        }
                    }
                }
            }

            TroveGlassDivider()

            InspectorDisclosureSection(
                TroveL10n.t("inspector.moodboard.actions_title", fallback: "快捷操作"),
                initiallyExpanded: true,
                animationsEnabled: animationsEnabled
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    Button {
                        appState.toggleFloatingMoodboard(boardId: activeBoard?.id)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "pin")
                                .font(.caption.weight(.semibold))
                            Text(TroveL10n.t("inspector.moodboard.open_floating", fallback: "悬浮置顶参考板 (⌥⌘P)"))
                                .font(.caption.weight(.medium))
                            Spacer(minLength: 4)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                    }
                    .buttonStyle(.plain)
                    .troveNoFocusRing()

                    Text(
                        TroveL10n.t(
                            "inspector.moodboard.shortcuts_hint",
                            fallback: "画板撤销独立于素材库（⌘Z / ⇧⌘Z），支持 ⌘V 粘贴、⌘D 复制节点与方向键微调。"
                        )
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }

            TroveGlassDivider()
            libraryInfoSection(initiallyExpanded: false)
        }
    }

    // MARK: - People Overview Inspector (`scope == .people`)

    private var peopleOverviewInspector: some View {
        let allPeople = faceEngine.people
        var namedCount = 0
        var unnamedCount = 0
        var favoriteCount = 0
        var singleCount = 0
        var hiddenCount = 0
        for p in allPeople {
            if p.hidden ?? false {
                hiddenCount += 1
            } else {
                if p.isNamed { namedCount += 1 } else { unnamedCount += 1 }
                if p.favorite ?? false { favoriteCount += 1 }
                if p.n == 1 { singleCount += 1 }
            }
        }
        let isReady = aiModels.isFaceReady
        let hasData = !allPeople.isEmpty || faceEngine.scannedItemsCount > 0 || faceEngine.totalFaces > 0
        let isMismatch = !faceEngine.isScanning
            && (!allPeople.isEmpty || faceEngine.totalFaces > 0)
            && !faceEngine.activeModelId.isEmpty
            && faceEngine.activeModelId != aiModels.activeFacePackId

        return VStack(alignment: .leading, spacing: 16) {
            InspectorScopeHeaderView(
                symbol: "person.2",
                title: TroveL10n.t("scope.people", fallback: "人物"),
                subtitle: appState.currentScopeSubtitle
            )
            .equatable()

            TroveGlassDivider()

            statusAndReadOnlySection

            InspectorDisclosureSection(
                TroveL10n.t("inspector.people.stats_title", fallback: "人物统计"),
                initiallyExpanded: true,
                animationsEnabled: animationsEnabled
            ) {
                VStack(alignment: .leading, spacing: 8) {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                        spacing: 6
                    ) {
                        inspectorStatWell(
                            label: TroveL10n.t("people.tab.named", fallback: "已命名"),
                            value: namedCount,
                            isSelected: appState.peopleBrowseState.activeTab == .named
                        ) {
                            appState.peopleBrowseState.activeTab = (appState.peopleBrowseState.activeTab == .named) ? .all : .named
                        }
                        inspectorStatWell(
                            label: TroveL10n.t("people.tab.unnamed", fallback: "未命名"),
                            value: unnamedCount,
                            isSelected: appState.peopleBrowseState.activeTab == .unnamed
                        ) {
                            appState.peopleBrowseState.activeTab = (appState.peopleBrowseState.activeTab == .unnamed) ? .all : .unnamed
                        }
                        inspectorStatWell(
                            label: TroveL10n.t("people.tab.favorite", fallback: "收藏"),
                            value: favoriteCount,
                            isSelected: appState.peopleBrowseState.activeTab == .favorite
                        ) {
                            appState.peopleBrowseState.activeTab = (appState.peopleBrowseState.activeTab == .favorite) ? .all : .favorite
                        }
                        inspectorStatWell(
                            label: TroveL10n.t("people.section.single_face", fallback: "单张人脸"),
                            value: singleCount,
                            isSelected: appState.peopleBrowseState.activeTab == .single
                        ) {
                            appState.peopleBrowseState.activeTab = (appState.peopleBrowseState.activeTab == .single) ? .all : .single
                        }
                    }

                    VStack(spacing: 4) {
                        inspectorMetricRow(
                            symbol: "face.smiling",
                            label: TroveL10n.t("inspector.people.total_faces", fallback: "有效人脸"),
                            value: TroveFormat.count(faceEngine.totalFaces)
                        )
                        inspectorMetricRow(
                            symbol: "eye.slash",
                            label: TroveL10n.t("people.tab.hidden", fallback: "已隐藏"),
                            value: TroveFormat.count(hiddenCount)
                        )
                        inspectorMetricRow(
                            symbol: "person.crop.circle.badge.xmark",
                            label: TroveL10n.t("inspector.people.ignored_faces", fallback: "已忽略人脸"),
                            value: TroveFormat.count(faceEngine.ignoredFacesCount)
                        )
                        if !faceEngine.mergeSuggestions.isEmpty {
                            inspectorMetricRow(
                                symbol: "arrow.triangle.merge",
                                label: TroveL10n.t("people.suggestions.title", fallback: "可能为同一人"),
                                value: TroveFormat.count(faceEngine.mergeSuggestions.count),
                                tint: Color.accentColor
                            )
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                }
            }

            TroveGlassDivider()

            InspectorDisclosureSection(
                TroveL10n.t("inspector.people.recognition_title", fallback: "识别与管理"),
                initiallyExpanded: true,
                animationsEnabled: animationsEnabled
            ) {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Circle()
                                .fill(isReady ? Color.green : Color.secondary.opacity(0.45))
                                .frame(width: 6, height: 6)
                            Text(isReady
                                ? aiModels.activeFaceSpec.displayName
                                : TroveL10n.t("people.options.no_model", fallback: "尚未安装人物识别模型"))
                                .font(.caption.weight(.medium))
                                .foregroundStyle(isReady ? .primary : .secondary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if isMismatch {
                                AIStatusBadge(TroveL10n.t("inspector.people.model_mismatch_badge", fallback: "待重扫"), style: .warning)
                            }
                        }

                        if faceEngine.isScanning {
                            VStack(alignment: .leading, spacing: 4) {
                                ProgressView(value: faceEngine.scanProgress)
                                    .progressViewStyle(.linear)
                                    .controlSize(.small)
                                Text(
                                    faceEngine.totalCandidates > 0
                                        ? "\(TroveFormat.count(faceEngine.scannedCount)) / \(TroveFormat.count(faceEngine.totalCandidates))"
                                        : TroveL10n.t("people.scan.preparing", fallback: "准备中")
                                )
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                            }
                        } else if faceEngine.scannedItemsCount > 0 {
                            Text(
                                TroveL10n.f(
                                    "inspector.people.scanned_summary",
                                    fallback: "已扫描 %@ 项素材",
                                    TroveFormat.count(faceEngine.scannedItemsCount)
                                )
                            )
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)

                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                        spacing: 6
                    ) {
                        if faceEngine.isScanning {
                            TroveGlassPillButton(
                                title: TroveL10n.t("people.scan.pause", fallback: "暂停扫描"),
                                systemImage: "pause.circle",
                                style: .subtle,
                                fillWidth: true,
                                compact: true
                            ) {
                                faceEngine.cancelScan()
                            }
                        } else if !isReady {
                            TroveGlassPillButton(
                                title: TroveL10n.t("people.action.install_model", fallback: "安装模型…"),
                                systemImage: "arrow.down.circle",
                                style: .accent,
                                fillWidth: true,
                                compact: true
                            ) {
                                appState.openAIStudio(tab: .models)
                            }
                        } else {
                            TroveGlassPillButton(
                                title: isMismatch
                                    ? TroveL10n.t("people.action.rescan", fallback: "重新识别")
                                    : (hasData
                                        ? TroveL10n.t("people.action.update_scan", fallback: "更新识别")
                                        : TroveL10n.t("people.action.start_scan", fallback: "开始识别")),
                                systemImage: "person.2.badge.gearshape",
                                style: isMismatch ? .accent : .subtle,
                                isDisabled: appState.libHandle == nil,
                                fillWidth: true,
                                compact: true
                            ) {
                                faceEngine.scanLibrary(appState: appState, forceRescan: isMismatch)
                            }
                        }

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.people.options_short", fallback: "聚类选项…"),
                            systemImage: "slider.horizontal.3",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            thresholdDraft = faceEngine.clusterThreshold
                            showThresholdPopover = true
                        }
                        .popover(isPresented: $showThresholdPopover, arrowEdge: .leading) {
                            PeopleRecognitionOptionsPopoverView(
                                appState: appState,
                                faceEngine: faceEngine,
                                aiModels: aiModels,
                                thresholdDraft: $thresholdDraft,
                                showThresholdPopover: $showThresholdPopover
                            )
                        }

                        TroveGlassPillButton(
                            title: TroveL10n.f(
                                "inspector.people.ignored_btn_fmt",
                                fallback: "回收站 (%d)",
                                faceEngine.ignoredFacesCount
                            ),
                            systemImage: "person.crop.circle.badge.xmark",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            showIgnoredFacesTrash = true
                        }

                        TroveGlassPillButton(
                            title: TroveL10n.t("people.menu.manage_models", fallback: "管理模型…"),
                            systemImage: "sparkles",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.openAIStudio(tab: .models)
                        }
                    }
                }
            }

            TroveGlassDivider()
            libraryInfoSection(initiallyExpanded: false)
        }
    }

    // MARK: - Person Detail Inspector (`scope == .person(...)`)

    private func personDetailInspector(personName: String, facets: QueryFacets) -> some View {
        let person = faceEngine.person(matchingDisplayLabel: personName)
        let coverPath = person.flatMap { faceEngine.coverImagePath(for: $0.id) }
        let displayTitle = person?.displayLabel ?? personName
        let isFavorite = person?.favorite ?? false
        let isHidden = person?.hidden ?? false

        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                PersonAvatarView(
                    path: coverPath,
                    size: 42,
                    reloadToken: person?.cover ?? 0
                )

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(displayTitle)
                            .font(.headline)
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if isHidden {
                            Text(TroveL10n.t("people.scope.hidden_badge", fallback: "已隐藏"))
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                        }
                    }

                    Text(appState.currentScopeSubtitle)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                if let person {
                    let favTitle = isFavorite
                        ? TroveL10n.t("people.action.unfavorite", fallback: "取消收藏")
                        : TroveL10n.t("people.action.favorite", fallback: "设为收藏人物")
                    Button {
                        faceEngine.toggleFavorite(pid: person.id, appState: appState)
                    } label: {
                        Label(favTitle, systemImage: isFavorite ? "heart.fill" : "heart")
                            .labelStyle(.iconOnly)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(isFavorite ? Color.pink : Color.secondary)
                            .frame(width: 26, height: 26)
                            .background(
                                isPersonFavHovered ? TroveGlassTokens.rowHoverFill : Color.clear,
                                in: Circle()
                            )
                            .contentShape(Circle())
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                    .onHover { isPersonFavHovered = $0 }
                    .troveMotion(TroveMotion.hover, value: isPersonFavHovered, enabled: animationsEnabled)
                    .help(favTitle)
                    .accessibilityLabel(favTitle)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            if let person {
                VStack(spacing: 6) {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                        spacing: 6
                    ) {
                        TroveGlassPillButton(
                            title: TroveL10n.t("people.action.rename_short", fallback: "重命名"),
                            systemImage: "pencil",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            renamingPerson = person
                        }

                        TroveGlassPillButton(
                            title: TroveL10n.t("people.action.manage_faces", fallback: "管理人脸"),
                            systemImage: "person.crop.rectangle.stack",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            managingFacesPerson = person
                        }

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.people.merge_short", fallback: "合并…"),
                            systemImage: "arrow.triangle.merge",
                            style: .subtle,
                            isDisabled: faceEngine.people.count <= 1,
                            fillWidth: true,
                            compact: true
                        ) {
                            mergingSource = person
                        }

                        TroveGlassPillButton(
                            title: isHidden
                                ? TroveL10n.t("people.action.unhide", fallback: "恢复显示")
                                : TroveL10n.t("inspector.people.hide_short", fallback: "隐藏"),
                            systemImage: isHidden ? "eye" : "eye.slash",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            faceEngine.toggleHidden(pid: person.id, appState: appState)
                        }
                    }

                    TroveGlassPillButton(
                        title: TroveL10n.f("people.action.write_tag_fmt", fallback: "将姓名写入素材标签 (#%@)", person.displayLabel),
                        systemImage: "tag",
                        style: .subtle,
                        isDisabled: !appState.isWritable,
                        fillWidth: true,
                        compact: true
                    ) {
                        guard appState.isWritable else {
                            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                            return
                        }
                        faceEngine.writePersonTagToLibrary(pid: person.id, appState: appState)
                    }
                    .help(appState.isWritable
                        ? TroveL10n.f("people.action.write_tag_fmt", fallback: "将姓名写入素材标签 (#%@)", person.displayLabel)
                        : appState.readOnlyReasonMessage)
                }
            }

            TroveGlassDivider()

            statusAndReadOnlySection

            ratingDistributionSection(starCounts: facets.starCounts)

            if !facets.formatCounts.isEmpty {
                TroveGlassDivider()
                formatDistributionSection(formatCounts: facets.formatCounts)
            }

            if !facets.colorCounts.isEmpty {
                TroveGlassDivider()
                colorDistributionSection(colorCounts: facets.colorCounts)
            }

            if !facets.topTags.isEmpty {
                TroveGlassDivider()
                topTagsSection(topTags: facets.topTags)
            }

            TroveGlassDivider()
            libraryInfoSection(initiallyExpanded: false)
        }
    }

    private func inspectorStatWell(
        label: String,
        value: Int,
        isSelected: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 2) {
                Text(TroveFormat.count(value))
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(isSelected ? Color.accentColor : .primary)
                    .lineLimit(1)
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .troveRecessedWell(
                cornerRadius: TroveGlassTokens.controlRadius,
                tint: isSelected ? Color.accentColor.opacity(0.10) : nil
            )
            .contentShape(RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
    }

    private func inspectorMetricRow(
        symbol: String,
        label: String,
        value: String,
        tint: Color = .secondary
    ) -> some View {
        HStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 11))
                .foregroundStyle(tint)
                .frame(width: 14)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer(minLength: 4)
            Text(value)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.primary)
        }
    }

    @ViewBuilder
    private var statusAndReadOnlySection: some View {
        if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty {
            let conflictCount = max(1, appState.syncConflictFiles.count + appState.cloudConflictVersions.count)
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.red)
                    Text("云同步冲突 · 只读保护")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text("\(conflictCount) 处冲突")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.red.opacity(0.85))
                        .lineLimit(1)
                }
                Text("检测到云盘冲突数据库副本或 NSFileVersion 版本，已自动暂停写入以防静默覆盖。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !appState.syncConflictFiles.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(appState.syncConflictFiles.prefix(3)), id: \.self) { f in
                            Text("• \(URL(fileURLWithPath: f).lastPathComponent)")
                                .font(.system(size: 10.5).monospaced())
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        }
                    }
                }
                VStack(spacing: 6) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("icloud.action.resolve_conflict", fallback: "检视并修复…"),
                        systemImage: "wrench.and.screwdriver",
                        style: .destructive,
                        fillWidth: true,
                        compact: true
                    ) {
                        appState.openBatchSheet(.syncConflict)
                    }
                    HStack(spacing: 6) {
                        TroveGlassPillButton(title: "Finder 定位", style: .subtle, fillWidth: true, compact: true) {
                            appState.revealSyncConflictFilesInFinder()
                        }
                        TroveGlassPillButton(title: "重检", style: .subtle, fillWidth: true, compact: true) {
                            appState.refreshWritableStatus()
                        }
                    }
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.cardRadius, tint: Color.red.opacity(0.08))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("云同步冲突警告：检测到 \(conflictCount) 个冲突副本")

            TroveGlassDivider()
        } else if appState.isInPlaceOfflineReadOnly {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "externaldrive.badge.xmark").font(.caption).foregroundStyle(.orange)
                    Text("离线只读模式").font(.caption.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    Spacer(minLength: 4)
                    TroveGlassPillButton(
                        title: appState.isReconcilingInPlace ? "扫描中…" : "重新扫描",
                        style: .subtle,
                        isDisabled: appState.isReconcilingInPlace,
                        compact: true
                    ) {
                        Task {
                            _ = await appState.reconcileInPlaceLibrary(changedPaths: [], fullScan: true, silent: false)
                        }
                    }
                }
                Text("原始磁盘卷未挂载或路径离线，已完整保留本地缓存索引供只读浏览，绝不清空记录。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.cardRadius, tint: Color.orange.opacity(0.08))
            .accessibilityLabel("原位目录离线只读提示")

            TroveGlassDivider()
        } else if !appState.isWritable {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 6) {
                    Image(systemName: "lock.fill").font(.caption).foregroundStyle(.orange)
                    Text(appState.readOnlyBannerShortTitle).font(.caption.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                    Spacer(minLength: 4)
                    TroveGlassPillButton(title: "重新检测", style: .subtle, compact: true) {
                        appState.refreshWritableStatus()
                    }
                }
                Text(appState.readOnlyReasonMessage)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 10)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.cardRadius, tint: Color.orange.opacity(0.08))
            .accessibilityLabel("只读模式提示")

            TroveGlassDivider()
        }
    }

    private func ratingDistributionSection(starCounts: [Int]) -> some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.scope.rating", fallback: "评分"),
            animationsEnabled: animationsEnabled
        ) {
            let maxStarCount = max(1, starCounts.max() ?? 1)
            VStack(spacing: 2) {
                ForEach([5, 4, 3, 2, 1, 0] as [Int], id: \.self) { (star: Int) in
                    let cnt = star < starCounts.count ? starCounts[star] : 0
                    let isSelected = appState.filters.exactRating == star
                    InspectorProportionalBarRow(
                        count: cnt,
                        fraction: CGFloat(cnt) / CGFloat(maxStarCount),
                        isSelected: isSelected,
                        isDisabled: cnt == 0 && !isSelected,
                        animationsEnabled: animationsEnabled
                    ) {
                        appState.filters.minRating = nil
                        appState.filters.exactRating = isSelected ? nil : star
                        appState.showFilterBar = true
                        appState.runQueryAndLayout()
                    } leading: {
                        Text(star == 0 ? TroveL10n.t("inspector.scope.unrated", fallback: "未评分") : String(repeating: "★", count: star))
                            .font(.caption)
                            .foregroundStyle(star == 0 ? Color.secondary : Color.orange.opacity(0.90))
                            .lineLimit(1)
                            .frame(width: 56, alignment: .leading)
                    }
                }
            }
        }
    }

    private func formatDistributionSection(formatCounts: [FormatStat]) -> some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.scope.format", fallback: "格式"),
            animationsEnabled: animationsEnabled
        ) {
            let maxFmt = max(1, formatCounts.map(\.count).max() ?? 1)
            VStack(spacing: 2) {
                ForEach(formatCounts.prefix(6)) { fmt in
                    let isSel = appState.filters.formatKey == fmt.key
                    InspectorProportionalBarRow(
                        count: fmt.count,
                        fraction: CGFloat(fmt.count) / CGFloat(maxFmt),
                        isSelected: isSel,
                        animationsEnabled: animationsEnabled
                    ) {
                        appState.filters.formatKey = isSel ? nil : fmt.key
                        appState.showFilterBar = true
                        appState.runQueryAndLayout()
                    } leading: {
                        HStack(spacing: 6) {
                            Image(systemName: TroveFormat.sfSymbol(forFormatKey: fmt.key))
                                .font(.caption)
                                .foregroundStyle(isSel ? Color.accentColor : Color.secondary)
                                .frame(width: 14)
                            Text(fmt.label)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                                .frame(width: 42, alignment: .leading)
                        }
                    }
                }
            }
        }
    }

    private func colorDistributionSection(colorCounts: [FacetBucketStat]) -> some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.scope.color", fallback: "色彩"),
            animationsEnabled: animationsEnabled
        ) {
            FlowLayout(spacing: 5, lineSpacing: 5) {
                ForEach(colorCounts.prefix(12)) { cb in
                    let targetHex = Self.filterHex(forColorBucketKey: cb.key)
                    let isSel = targetHex != nil && appState.filters.colorHex == targetHex
                    InspectorColorBucketChip(
                        color: TroveFormat.colorForBucketKey(cb.key),
                        label: cb.label,
                        count: cb.count,
                        isSelected: isSel,
                        isDisabled: targetHex == nil,
                        animationsEnabled: animationsEnabled
                    ) {
                        guard let targetHex else { return }
                        appState.showFilterBar = true
                        appState.filters.colorHex = isSel ? nil : targetHex
                        appState.runQueryAndLayout()
                    }
                    .equatable()
                }
            }
        }
    }

    private func topTagsSection(topTags: [SidebarTag]) -> some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.scope.top_tags", fallback: "热门标签"),
            animationsEnabled: animationsEnabled
        ) {
            VStack(alignment: .leading, spacing: 8) {
                FlowLayout(spacing: 5, lineSpacing: 5) {
                    ForEach(topTags.prefix(16)) { tag in
                        InspectorTokenPill(
                            title: "#\(tag.name)",
                            count: tag.count,
                            onTap: { appState.setScope(.tag(tag.name)) }
                        )
                    }
                }

                Button {
                    appState.openBatchSheet(.tagManager)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "tag.fill").font(.system(size: 10, weight: .medium))
                        Text(TroveL10n.f("inspector.scope.manage_tags_fmt", fallback: "管理全部 %@ 个标签与分组…", TroveFormat.count(appState.tags.count)))
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 4)
                    .background(
                        isManageTagsHovered ? TroveGlassTokens.rowHoverFill : Color.clear,
                        in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .troveNoFocusRing()
                .onHover { isManageTagsHovered = $0 }
                .troveMotion(TroveMotion.hover, value: isManageTagsHovered, enabled: animationsEnabled)
            }
        }
    }

    private func libraryInfoSection(initiallyExpanded: Bool = true) -> some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.scope.library", fallback: "资源库"),
            initiallyExpanded: initiallyExpanded,
            animationsEnabled: animationsEnabled
        ) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 6) {
                    Text(TroveL10n.t("inspector.scope.library_mode", fallback: "库模式")).font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 4)
                    LibraryKindBadge(kind: appState.libraryKind, compact: false)
                }

                if appState.libraryKind == .eagleLegacy {
                    VStack(alignment: .leading, spacing: 7) {
                        Text(TroveL10n.t("inspector.scope.eagle_migrate_desc", fallback: "可一键无损升级为 Trove 原生库（.trovelib），同卷 APFS 零占盘且保留全部审片与 AI 索引。"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.scope.eagle_migrate_btn", fallback: "一键迁移为原生库…"),
                            systemImage: "arrow.triangle.2.circlepath",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.openSetupWizard(.migrate(preselectedSource: appState.libraryPath))
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius, tint: Color.accentColor.opacity(0.07))
                } else if appState.libraryKind == .troveManaged {
                    Text(
                        appState.syncSafeMode
                            ? TroveL10n.t("inspector.scope.managed_sync_safe", fallback: "Trove 原生托管库（.trovelib · Sync-Safe 安全模式）")
                            : TroveL10n.t("inspector.scope.managed_wal", fallback: "Trove 原生托管库（.trovelib · SQLite WAL）")
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(TroveL10n.t("inspector.scope.inplace_desc", fallback: "原位文件夹模式（零拷贝 · 零私有文件污染 · 实时监听）"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if appState.isInPlaceOfflineReadOnly {
                            Label(TroveL10n.t("inspector.scope.inplace_offline", fallback: "磁盘目录当前离线（只读预览）"), systemImage: "externaldrive.badge.xmark")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.orange)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    if appState.isInPlaceLibrary {
                        Text(TroveL10n.t("inspector.scope.disk_root", fallback: "磁盘根路径")).font(.caption2.weight(.medium)).foregroundStyle(.tertiary)
                    }
                    Text(appState.libraryPath)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                }

                if appState.isICloudLibrary || appState.isCloudSyncedPath {
                    VStack(alignment: .leading, spacing: 7) {
                        HStack(spacing: 6) {
                            Image(systemName: appState.cloudSyncState.sfSymbol)
                                .font(.caption)
                                .foregroundStyle(appState.cloudSyncState.tintColor)
                            Text(appState.cloudSyncState.label).font(.caption2.weight(.semibold)).lineLimit(1)
                            Spacer(minLength: 4)
                            if appState.syncSafeMode {
                                AIStatusBadge(TroveL10n.t("inspector.scope.safe_mode_badge", fallback: "安全模式"), style: .active)
                            }
                        }
                        if appState.isICloudLibrary {
                            ICloudStorageUsageBar(summary: appState.cloudStorageSummary)
                        }
                        HStack(spacing: 6) {
                            TroveGlassPillButton(title: TroveL10n.t("inspector.scope.manage_sync", fallback: "管理同步…"), systemImage: "icloud", style: .subtle, fillWidth: true, compact: true) {
                                appState.openSettings(tab: .sync)
                            }
                            if appState.libraryKind == .troveManaged {
                                TroveGlassPillButton(
                                    title: appState.isICloudLibrary
                                        ? TroveL10n.t("inspector.scope.move_local", fallback: "移回本地…")
                                        : TroveL10n.t("inspector.scope.move_icloud", fallback: "移至 iCloud…"),
                                    systemImage: appState.isICloudLibrary ? "internaldrive" : "icloud.and.arrow.up",
                                    style: .subtle,
                                    isDisabled: appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty,
                                    fillWidth: true,
                                    compact: true
                                ) {
                                    appState.openBatchSheet(.cloudMove)
                                }
                            }
                        }
                    }
                    .padding(9)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                }

                if appState.missingCount > 0 {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
                        Text(TroveL10n.f("inspector.scope.missing_files_fmt", fallback: "检测到 %@ 个缺失原文件", TroveFormat.count(appState.missingCount)))
                            .font(.caption2.weight(.medium))
                            .lineLimit(2)
                        Spacer(minLength: 4)
                        TroveGlassPillButton(title: TroveL10n.t("inspector.scope.repair", fallback: "修复…"), style: .destructive, compact: true) {
                            appState.openBatchSheet(.maintenance)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius, tint: Color.orange.opacity(0.08))
                }

                LazyVGrid(columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)], spacing: 6) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("inspector.scope.reveal_finder", fallback: "Finder 显示"),
                        systemImage: "folder",
                        style: .subtle,
                        isDisabled: appState.isInPlaceOfflineReadOnly,
                        fillWidth: true,
                        compact: true
                    ) {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: appState.libraryPath)])
                    }

                    if appState.isInPlaceLibrary {
                        TroveGlassPillButton(
                            title: appState.isReconcilingInPlace
                                ? TroveL10n.t("inspector.scope.reconciling", fallback: "对账中…")
                                : TroveL10n.t("inspector.scope.reconcile", fallback: "扫描对账"),
                            systemImage: "arrow.triangle.2.circlepath",
                            style: .subtle,
                            isDisabled: appState.isReconcilingInPlace,
                            fillWidth: true,
                            compact: true
                        ) {
                            if appState.isInPlaceOfflineReadOnly {
                                Task {
                                    _ = await appState.reconcileInPlaceLibrary(changedPaths: [], fullScan: true, silent: false)
                                }
                            } else {
                                appState.triggerInPlaceRescan()
                            }
                        }
                    } else {
                        TroveGlassPillButton(title: TroveL10n.t("inspector.scope.reload_index", fallback: "刷新索引"), systemImage: "arrow.clockwise", style: .subtle, fillWidth: true, compact: true) {
                            appState.reloadLibrary()
                        }
                    }

                    TroveGlassPillButton(title: TroveL10n.t("inspector.scope.duplicates", fallback: "查重…"), systemImage: "doc.on.doc", style: .subtle, fillWidth: true, compact: true) {
                        appState.openBatchSheet(.duplicates)
                    }

                    TroveGlassPillButton(title: TroveL10n.t("inspector.scope.maintenance", fallback: "快照维护…"), systemImage: "wrench.and.screwdriver", style: .subtle, fillWidth: true, compact: true) {
                        appState.openBatchSheet(.maintenance)
                    }
                }
            }
        }
    }
}

private struct InspectorScopeHeaderView: View, Equatable {
    let symbol: String
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 20, weight: .regular))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Interactive Color Bucket Glass Chip

private struct InspectorColorBucketChip: View, Equatable {
    let color: Color
    let label: String
    let count: Int
    let isSelected: Bool
    let isDisabled: Bool
    var animationsEnabled: Bool = true
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.label == rhs.label
            && lhs.count == rhs.count
            && lhs.isSelected == rhs.isSelected
            && lhs.isDisabled == rhs.isDisabled
            && lhs.animationsEnabled == rhs.animationsEnabled
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Circle()
                    .fill(color)
                    .frame(width: 10, height: 10)
                    .overlay(
                        Circle()
                            .strokeBorder(Color.primary.opacity(0.18), lineWidth: 0.5)
                    )
                Text(label)
                    .font(.caption)
                    .foregroundStyle(.primary)
                Text(TroveFormat.count(count))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 3.5)
            .background(
                isSelected
                    ? TroveGlassTokens.rowSelectedFill
                    : (isHovered ? TroveGlassTokens.recessedWellHoverFill : TroveGlassTokens.recessedWellFill),
                in: Capsule()
            )
            .contentShape(Capsule())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1.0)
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .troveMotion(TroveMotion.subtleState, value: isSelected, enabled: animationsEnabled)
    }
}

