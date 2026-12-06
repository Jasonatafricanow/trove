import AppKit
import SwiftUI

private enum QuickJumpTab: String, CaseIterable, Identifiable {
    case all
    case assets
    case folders
    case tags
    case views
    case commands

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("quickjump.tab.all", fallback: "全部")
        case .assets: return TroveL10n.t("quickjump.tab.assets", fallback: "素材")
        case .folders: return TroveL10n.t("quickjump.tab.folders", fallback: "文件夹")
        case .tags: return TroveL10n.t("quickjump.tab.tags", fallback: "标签")
        case .views: return TroveL10n.t("quickjump.tab.views", fallback: "视图与筛选")
        case .commands: return TroveL10n.t("quickjump.tab.commands", fallback: "命令")
        }
    }
}

private struct QuickJumpItem: Identifiable {
    let id: String
    let tab: QuickJumpTab
    let title: String
    let subtitle: String
    let icon: String
    let iconTint: Color
    let badgeText: String?
    let isShortcutBadge: Bool
    let searchKeyLower: String
    let action: (AppState) -> Void
}

struct QuickJumpOverlay: View {
    @ObservedObject var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var queryText: String = ""
    @ViewState private var activeTab: QuickJumpTab = .all
    @ViewState private var selectedIdx: Int = 0
    @ViewState private var scrollTrigger: Int = 0
    @ViewState private var catalog: [QuickJumpItem] = []
    @ViewState private var matchedAssets: [QuickJumpItem] = []
    @ViewState private var cachedResults: [QuickJumpItem] = []
    @ViewState private var catalogVersion: UInt64 = 0
    @ViewState private var matchedAssetsVersion: UInt64 = 0
    @ViewState private var mruVersion: UInt64 = 0
    @ViewState private var mruCounts: [String: Int] = QuickJumpOverlay.loadMRU()
    @ViewState private var hoveredTab: QuickJumpTab? = nil
    @ViewState private var lastPointerScreenLoc: CGPoint = .zero
    @ViewState private var allowHoverSelect: Bool = true
    @FocusState private var searchFocused: Bool
    @Namespace private var tabNS

    private struct ResultsCacheKey: Equatable {
        let queryText: String
        let activeTab: QuickJumpTab
        let catalogVersion: UInt64
        let matchedAssetsVersion: UInt64
        let mruVersion: UInt64
    }

    private static let mruDefaultsKey = "trove.v08.quickJumpMRU"

    private static func loadMRU() -> [String: Int] {
        (UserDefaults.standard.dictionary(forKey: mruDefaultsKey) as? [String: Int]) ?? [:]
    }

    private func recordMRU(for id: String) {
        guard !id.hasPrefix("dynamic.") && !id.hasPrefix("asset.") else { return }
        var next = mruCounts
        next[id, default: 0] += 1
        mruCounts = next
        mruVersion &+= 1
        if appState.shouldPersistUserPreferences {
            UserDefaults.standard.set(next, forKey: Self.mruDefaultsKey)
        }
    }

    private var catalogRefreshKey: String {
        "\(TroveL10n.activeLanguageCode)|\(appState.libraryPath)|\(appState.libHandle?.rev ?? 0)|\(appState.inboxCount)|\(appState.unfiledCount)|\(appState.tags.count)|\(appState.tagGroups.count)|\(appState.missingCount)|\(appState.deletedCount)|\(appState.selectedItemIndices.count)|\(appState.flatFolders.count)|\(appState.smartFolders.count)|\(appState.faceEngine.visiblePeopleCount)|\(appState.vision.isIndexingOCR)|\(appState.vision.isIndexingVision)|\(appState.showShelf)|\(appState.showFilterBar)|\(appState.showInspector)|\(appState.isWritable)|\(appState.canUndo)|\(appState.canRedo)|\(appState.hasSyncConflict)|\(appState.cloudConflictVersions.count)|\(appState.isICloudLibrary)|\(appState.recentLibraries.count)|\(appState.privacyVault.stateRevision)"
    }

    private var resultsCacheKey: ResultsCacheKey {
        ResultsCacheKey(
            queryText: queryText,
            activeTab: activeTab,
            catalogVersion: catalogVersion,
            matchedAssetsVersion: matchedAssetsVersion,
            mruVersion: mruVersion
        )
    }

    var body: some View {
        let results = cachedResults
        let animOn = appState.displayOptions.enableAnimations

        ZStack {
            Color.black.opacity(0.24)
                .ignoresSafeArea()
                .onTapGesture {
                    appState.showQuickJump = false
                }

            VStack(spacing: 0) {
                searchInputHeader(results: results)
                TroveGlassDivider()
                scopeTabsBar(resultCount: results.count, animOn: animOn)
                TroveGlassDivider()
                resultsSection(results: results, animOn: animOn)
                keyboardHintsFooter
            }
            .frame(maxWidth: 620)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
            .troveGlassRoundedRect(cornerRadius: 18)
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.7)
                    .allowsHitTesting(false)
            )
            .shadow(color: .black.opacity(0.24), radius: 28, y: 12)
            .padding(.horizontal, 18)
            .padding(.bottom, 72)
        }
        .onAppear {
            catalog = buildCatalog()
            catalogVersion &+= 1
            cachedResults = computeFilteredItems()
            selectedIdx = 0
            searchFocused = true
        }
        .onChange(of: catalogRefreshKey) { _, _ in
            catalog = buildCatalog()
            catalogVersion &+= 1
        }
        .onChange(of: resultsCacheKey) { _, _ in
            cachedResults = computeFilteredItems()
        }
        .onChange(of: queryText) { _, _ in selectedIdx = 0 }
        .task(id: "\(queryText)|\(appState.privacyVault.stateRevision)") {
            await performVaultSafeAssetSearch()
        }
        .onKeyPress(.escape) {
            appState.showQuickJump = false
            return .handled
        }
        .onKeyPress(.return) {
            executeSelection(in: results)
            return .handled
        }
        .onKeyPress(.downArrow) {
            if !results.isEmpty {
                allowHoverSelect = false
                lastPointerScreenLoc = NSEvent.mouseLocation
                selectedIdx = min(results.count - 1, selectedIdx + 1)
                scrollTrigger &+= 1
            }
            return .handled
        }
        .onKeyPress(.upArrow) {
            if !results.isEmpty {
                allowHoverSelect = false
                lastPointerScreenLoc = NSEvent.mouseLocation
                selectedIdx = max(0, selectedIdx - 1)
                scrollTrigger &+= 1
            }
            return .handled
        }
        .onKeyPress(.tab, phases: .down) { press in
            let tabs = QuickJumpTab.allCases
            if let cur = tabs.firstIndex(of: activeTab) {
                let delta = press.modifiers.contains(.shift) ? -1 : 1
                activeTab = tabs[(cur + delta + tabs.count) % tabs.count]
                selectedIdx = 0
                scrollTrigger &+= 1
            }
            return .handled
        }
    }

    private func searchInputHeader(results: [QuickJumpItem]) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 17, weight: .regular))
                .foregroundStyle(searchFocused ? Color.accentColor : Color.secondary)
                .frame(width: 20, height: 20)

            TextField(TroveL10n.t("quickjump.placeholder", fallback: "搜索素材文件名、文件夹、标签、最近库或命令…"), text: $queryText)
                .textFieldStyle(.plain)
                .font(.system(size: 16.5, weight: .regular))
                .focused($searchFocused)
                .troveNoFocusRing()
                .accessibilityLabel(TroveL10n.t("quickjump.search_a11y", fallback: "快速跳转命令与素材搜索"))
                .onSubmit {
                    executeSelection(in: results)
                }

            ZStack {
                if !queryText.isEmpty {
                    TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 20, iconSize: 13.5, isCircular: true) {
                        queryText = ""
                    }
                    .help(TroveL10n.t("search.clear", fallback: "清空搜索"))
                    .accessibilityLabel(TroveL10n.t("search.clear", fallback: "清空搜索"))
                }
            }
            .frame(width: 20, height: 20)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private func scopeTabsBar(resultCount: Int, animOn: Bool) -> some View {
        TroveGlassContainer(spacing: 6) {
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(QuickJumpTab.allCases) { tab in
                            let isSel = activeTab == tab
                            let isHov = hoveredTab == tab
                            Button {
                                troveWithAnimation(enabled: animOn, reduceMotion: reduceMotion, TroveMotion.selection) {
                                    activeTab = tab
                                    selectedIdx = 0
                                }
                                scrollTrigger &+= 1
                                searchFocused = true
                            } label: {
                                Text(tab.label)
                                    .font(.caption.weight(isSel ? .semibold : .regular))
                                    .foregroundStyle(isSel ? Color.primary : Color.secondary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(
                                        isSel
                                            ? TroveGlassTokens.rowSelectedFill
                                            : (isHov ? TroveGlassTokens.rowHoverFill : Color.clear),
                                        in: Capsule()
                                    )
                                    .contentShape(Capsule())
                            }
                            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                            .troveNoFocusRing()
                            .troveGlassID(tab.rawValue, in: tabNS)
                            .onHover { hovering in
                                hoveredTab = hovering ? tab : (hoveredTab == tab ? nil : hoveredTab)
                            }
                        }
                    }
                }
                .frame(minWidth: 0, maxWidth: .infinity)

                Text(TroveL10n.f("wall.section.item_count", fallback: "%d 项", resultCount))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .fixedSize()
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .troveMotion(TroveMotion.hover, value: hoveredTab, enabled: animOn)
    }

    @ViewBuilder
    private func resultsSection(results: [QuickJumpItem], animOn: Bool) -> some View {
        if results.isEmpty {
            ContentUnavailableView(
                TroveL10n.t("quickjump.empty.title", fallback: "没有匹配的结果"),
                systemImage: "magnifyingglass",
                description: Text(TroveL10n.t("quickjump.empty.desc", fallback: "尝试更换关键词，或切换分类查看全部命令。"))
            )
            .frame(maxWidth: .infinity, minHeight: 240)
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 2) {
                        let clampedSel = min(selectedIdx, max(0, results.count - 1))
                        ForEach(Array(results.enumerated()), id: \.element.id) { idx, item in
                            QuickJumpResultRow(
                                itemId: item.id,
                                rowIndex: idx,
                                title: item.title,
                                subtitle: item.subtitle,
                                icon: item.icon,
                                iconTint: item.iconTint,
                                badgeText: item.badgeText,
                                isShortcutBadge: item.isShortcutBadge,
                                isSelected: idx == clampedSel,
                                onSelect: {
                                    selectedIdx = idx
                                    execute(item)
                                },
                                onHoverSelect: {
                                    let curLoc = NSEvent.mouseLocation
                                    let moved = hypot(curLoc.x - lastPointerScreenLoc.x, curLoc.y - lastPointerScreenLoc.y) > 2.0
                                    if allowHoverSelect || moved {
                                        allowHoverSelect = true
                                        lastPointerScreenLoc = curLoc
                                        selectedIdx = idx
                                    }
                                }
                            )
                            .equatable()
                            .id(idx)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 360)
                .troveSoftVerticalScrollEdges()
                .onChange(of: scrollTrigger) { _, _ in
                    let target = min(selectedIdx, max(0, results.count - 1))
                    troveWithAnimation(enabled: animOn, reduceMotion: reduceMotion, TroveMotion.hover) {
                        proxy.scrollTo(target, anchor: .center)
                    }
                }
            }
        }
    }

    private var keyboardHintsFooter: some View {
        HStack(spacing: 14) {
            Text(TroveL10n.t("quickjump.hint.select", fallback: "↑↓ 选择"))
            Text(TroveL10n.t("quickjump.hint.open", fallback: "⏎ 打开"))
            Text(TroveL10n.t("quickjump.hint.tab", fallback: "Tab / ⇧Tab 切换分类"))
            Spacer()
            Text(TroveL10n.t("quickjump.hint.close", fallback: "Esc 关闭"))
        }
        .font(.caption2)
        .foregroundStyle(.tertiary)
        .padding(.horizontal, 16)
        .padding(.vertical, 7)
        .troveGlassFooterDock()
    }

    private func performVaultSafeAssetSearch() async {
        let trimmed = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let lib = appState.libHandle else {
            if !matchedAssets.isEmpty {
                matchedAssets = []
                matchedAssetsVersion &+= 1
            }
            return
        }
        let hiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        let vaultClause = appState.vaultExclusionQueryClause(hiddenIds: hiddenVaultIds)
        let effectiveQuery = vaultClause.isEmpty ? trimmed : "(\(trimmed)) \(vaultClause)"
        try? await Task.sleep(nanoseconds: 70_000_000)
        guard !Task.isCancelled else { return }
        let found: [(id: String, name: String, ext: String, dims: String)] = await Task.detached(priority: .userInitiated) {
            guard let qh = lib.runQueryV2(q: effectiveQuery) else { return [] }
            let cap = min(qh.total, 8)
            var out: [(String, String, String, String)] = []
            out.reserveCapacity(cap)
            for pos in 0..<cap {
                guard let idx = qh.itemIdx(at: pos),
                      let brief = lib.itemBrief(itemIdx: idx)
                else { continue }
                if !hiddenVaultIds.isEmpty,
                   brief.folders.contains(where: { hiddenVaultIds.contains($0) })
                {
                    continue
                }
                let w = Int((brief.width ?? 0).rounded())
                let h = Int((brief.height ?? 0).rounded())
                let dims = (w > 0 && h > 0) ? "\(w)×\(h)" : ""
                out.append((brief.id, brief.name, brief.ext, dims))
            }
            return out
        }.value
        guard !Task.isCancelled else { return }
        matchedAssets = found.map { entry in
            let sub = [entry.ext.uppercased(), entry.dims, TroveL10n.t("quickjump.asset.sub", fallback: "直达并选中素材")]
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            return QuickJumpItem(
                id: "asset.\(entry.id)",
                tab: .assets,
                title: entry.name,
                subtitle: sub,
                icon: TroveFormat.sfSymbol(forExt: entry.ext),
                iconTint: .accentColor,
                badgeText: entry.ext.isEmpty ? nil : entry.ext.uppercased(),
                isShortcutBadge: true,
                searchKeyLower: "\(entry.name) \(entry.ext)".lowercased()
            ) { st in
                st.revealAndSelectItem(itemId: entry.id)
            }
        }
        matchedAssetsVersion &+= 1
    }

    private func executeSelection(in results: [QuickJumpItem]) {
        guard !results.isEmpty else { return }
        let idx = min(selectedIdx, results.count - 1)
        execute(results[idx])
    }

    private func execute(_ item: QuickJumpItem) {
        recordMRU(for: item.id)
        appState.showQuickJump = false
        item.action(appState)
    }

    private func buildCatalog() -> [QuickJumpItem] {
        var items: [QuickJumpItem] = []

        func appendItem(
            id: String,
            tab: QuickJumpTab,
            title: String,
            subtitle: String,
            icon: String,
            iconTint: Color = .secondary,
            badgeText: String? = nil,
            isShortcutBadge: Bool = false,
            searchKey: String,
            action: @escaping (AppState) -> Void
        ) {
            items.append(QuickJumpItem(
                id: id,
                tab: tab,
                title: title,
                subtitle: subtitle,
                icon: icon,
                iconTint: iconTint,
                badgeText: badgeText,
                isShortcutBadge: isShortcutBadge,
                searchKeyLower: "\(title) \(searchKey)".lowercased(),
                action: action
            ))
        }

        // Views & Quick Filter Presets
        appendItem(
            id: "v.all", tab: .views,
            title: TroveL10n.t("quickjump.v.all", fallback: "全部素材"),
            subtitle: TroveL10n.t("quickjump.v.all.sub", fallback: "清除所有筛选并查看全库"),
            icon: "square.grid.2x2", badgeText: "\(appState.aliveCount)",
            searchKey: "全部素材 all"
        ) { st in
            st.filters.clear()
            st.cloudFilterMode = .all
            st.searchText = ""
            if st.isSemanticInputActive {
                st.exitSemanticSearch()
            } else if st.activeSimilarityBanner != nil || st.activeWhitelistIds != nil {
                st.clearSimilarityMode()
            }
            if st.scope != .all {
                st.setScope(.all)
            } else {
                st.runQueryAndLayout()
            }
        }
        appendItem(
            id: "v.inbox", tab: .views,
            title: TroveL10n.t("quickjump.v.inbox", fallback: "待整理收件箱"),
            subtitle: TroveL10n.t("quickjump.v.inbox.sub", fallback: "未分类且尚未审片或评分的待整理队列"),
            icon: "tray.and.arrow.down", badgeText: "\(appState.inboxCount)",
            searchKey: "收件箱 inbox 待整理"
        ) { $0.setScope(.inbox) }
        appendItem(
            id: "v.pick", tab: .views,
            title: TroveL10n.t("inspector.triage.pick", fallback: "精选"),
            subtitle: TroveL10n.t("quickjump.v.pick.sub", fallback: "已标记精选的素材"),
            icon: "checkmark.circle", iconTint: .green.opacity(0.85), badgeText: "\(appState.extendedMeta.triagePickIds.count)",
            searchKey: "精选 pick triage"
        ) { $0.setScope(.triagePick) }
        appendItem(
            id: "v.reject", tab: .views,
            title: TroveL10n.t("inspector.triage.reject", fallback: "淘汰"),
            subtitle: TroveL10n.t("quickjump.v.reject.sub", fallback: "待清理的淘汰素材"),
            icon: "xmark.circle", iconTint: .red.opacity(0.85), badgeText: "\(appState.extendedMeta.triageRejectIds.count)",
            searchKey: "淘汰 reject triage"
        ) { $0.setScope(.triageReject) }
        appendItem(
            id: "v.stacks", tab: .views,
            title: TroveL10n.t("quickjump.v.stacks", fallback: "叠放组"),
            subtitle: TroveL10n.t("quickjump.v.stacks.sub", fallback: "查看版本连拍与叠放合集"),
            icon: "square.stack.3d.up", badgeText: "\(appState.extendedMeta.doc.stacks.count)",
            searchKey: "叠放 stack"
        ) { $0.setScope(.stacks) }
        appendItem(
            id: "v.people", tab: .views,
            title: TroveL10n.t("inspector.intelligence.people", fallback: "人物"),
            subtitle: TroveL10n.t("quickjump.v.people.sub", fallback: "按人物浏览与管理人脸"),
            icon: "person.2",
            badgeText: "\(appState.faceEngine.visiblePeopleCount > 0 ? appState.faceEngine.visiblePeopleCount : appState.currentFacets.peopleCounts.count)",
            searchKey: "人物 人脸 people face"
        ) { $0.setScope(.people) }
        appendItem(
            id: "v.mood", tab: .views,
            title: TroveL10n.t("quickjump.v.mood", fallback: "情绪板画布"),
            subtitle: TroveL10n.f("quickjump.v.mood.sub_n", fallback: "自由画板与色调排布（%d 个）", appState.extendedMeta.doc.moodboards.count),
            icon: "rectangle.3.group", badgeText: "⇧⌘M", isShortcutBadge: true,
            searchKey: "情绪板 moodboard"
        ) { $0.setScope(.moodboards) }
        appendItem(
            id: "v.unfiled", tab: .views,
            title: TroveL10n.t("quickjump.v.unfiled", fallback: "未分类素材"),
            subtitle: TroveL10n.t("quickjump.v.unfiled.sub", fallback: "尚未归入任何文件夹"),
            icon: "tray", badgeText: "\(appState.unfiledCount)",
            searchKey: "未分类 unfiled inbox"
        ) { $0.setScope(.unfiled) }
        appendItem(
            id: "v.untagged", tab: .views,
            title: TroveL10n.t("quickjump.v.untagged", fallback: "无标签素材"),
            subtitle: TroveL10n.t("quickjump.v.untagged.sub", fallback: "尚未添加标签"),
            icon: "tag.slash", badgeText: "\(appState.untaggedCount)",
            searchKey: "无标签 untagged"
        ) { $0.setScope(.untagged) }
        if appState.missingCount > 0 {
            appendItem(
                id: "v.missing", tab: .views,
                title: TroveL10n.t("quickjump.v.missing", fallback: "缺失文件"),
                subtitle: TroveL10n.t("quickjump.v.missing.sub", fallback: "原文件缺失检查"),
                icon: "exclamationmark.triangle", iconTint: .orange.opacity(0.9), badgeText: "\(appState.missingCount)",
                searchKey: "缺失 missing"
            ) { $0.setScope(.missing) }
        }
        appendItem(
            id: "v.trash", tab: .views, title: appState.trashScopeTitle,
            subtitle: appState.isInPlaceLibrary
                ? TroveL10n.t("quickjump.v.trash_inplace.sub", fallback: "已从索引隐藏的素材（未动磁盘文件）")
                : TroveL10n.t("quickjump.v.trash.sub", fallback: "已标记删除的素材"),
            icon: appState.isInPlaceLibrary ? "eye.slash" : "trash",
            iconTint: appState.isInPlaceLibrary ? .secondary : .red.opacity(0.85),
            badgeText: "\(appState.deletedCount)",
            searchKey: "废纸篓 已隐藏素材 trash hidden"
        ) { $0.setScope(.trash) }

        // Quick filter presets
        appendItem(
            id: "p.star5", tab: .views,
            title: TroveL10n.t("quickjump.p.star5", fallback: "筛选：5 星素材"),
            subtitle: TroveL10n.t("quickjump.p.star5.sub", fallback: "仅查看 5 星评价素材"),
            icon: "star.fill", iconTint: .orange.opacity(0.85),
            searchKey: "5星 精选 star 5"
        ) { st in
            st.filters.minRating = nil
            st.filters.exactRating = 5
            st.showFilterBar = true
            st.runQueryAndLayout()
        }
        appendItem(
            id: "p.star4", tab: .views,
            title: TroveL10n.t("quickjump.p.star4", fallback: "筛选：4 星及以上"),
            subtitle: TroveL10n.t("quickjump.p.star4.sub", fallback: "4 星及以上评价素材"),
            icon: "star.leadinghalf.filled", iconTint: .orange.opacity(0.85),
            searchKey: "4星 高分 star 4"
        ) { st in
            st.filters.exactRating = nil
            st.filters.minRating = 4
            st.showFilterBar = true
            st.runQueryAndLayout()
        }
        appendItem(
            id: "p.week7", tab: .views,
            title: TroveL10n.t("quickjump.p.week7", fallback: "筛选：近 7 天导入"),
            subtitle: TroveL10n.t("quickjump.p.week7.sub", fallback: "最近一周新入库素材"),
            icon: "calendar",
            searchKey: "最近 7天 本周 recent 7d"
        ) { st in
            st.filters.dateRange = .week7
            st.showFilterBar = true
            st.runQueryAndLayout()
        }
        appendItem(
            id: "p.uhd", tab: .views,
            title: TroveL10n.t("quickjump.p.uhd", fallback: "筛选：4K 及以上"),
            subtitle: TroveL10n.t("quickjump.p.uhd.sub", fallback: "宽 ≥ 3840 或高 ≥ 2160"),
            icon: "4k.tv",
            searchKey: "4k uhd 高清 分辨率"
        ) { st in
            st.filters.resolution = .uhd
            st.showFilterBar = true
            st.runQueryAndLayout()
        }
        appendItem(
            id: "p.land", tab: .views,
            title: TroveL10n.t("quickjump.p.land", fallback: "筛选：横图"),
            subtitle: TroveL10n.t("quickjump.p.land.sub", fallback: "横向比例素材"),
            icon: "rectangle",
            searchKey: "横图 landscape"
        ) { st in
            st.filters.shape = .landscape
            st.showFilterBar = true
            st.runQueryAndLayout()
        }
        appendItem(
            id: "p.port", tab: .views,
            title: TroveL10n.t("quickjump.p.port", fallback: "筛选：竖图"),
            subtitle: TroveL10n.t("quickjump.p.port.sub", fallback: "纵向比例素材"),
            icon: "rectangle.portrait",
            searchKey: "竖图 portrait"
        ) { st in
            st.filters.shape = .portrait
            st.showFilterBar = true
            st.runQueryAndLayout()
        }

        // Smart Folders
        for sf in appState.smartFolders {
            appendItem(
                id: "sf.\(sf.id)", tab: .folders, title: sf.name,
                subtitle: TroveL10n.t("quickjump.sub.smart_folder", fallback: "智能文件夹"),
                icon: "sparkles.rectangle.stack", iconTint: .accentColor.opacity(0.85),
                badgeText: sf.count.map { "\($0)" },
                searchKey: "智能文件夹 smart \(sf.name)"
            ) { $0.setScope(.smartFolder(sf.id)) }
        }

        // All Folders (excluding locked Private Vault folders & their descendants)
        let hiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        for f in appState.flatFolders {
            if !hiddenVaultIds.isEmpty && hiddenVaultIds.contains(f.id) { continue }
            appendItem(
                id: "f.\(f.id)", tab: .folders, title: f.name,
                subtitle: f.depth > 0
                    ? TroveL10n.f("quickjump.sub.subfolder_lvl", fallback: "第 %d 层子文件夹", f.depth + 1)
                    : TroveL10n.t("quickjump.sub.root_folder", fallback: "根文件夹"),
                icon: "folder.fill", iconTint: .accentColor.opacity(0.85),
                badgeText: "\(f.count)",
                searchKey: "文件夹 folder \(f.name)"
            ) { $0.setScope(.folder(f.id)) }
        }

        // All 8 User-Facing Asset Domains
        let domainCountMap = Dictionary(uniqueKeysWithValues: appState.domainCounts.map { ($0.domain, $0.count) })
        for dom in AssetDomain.userFacingDomains {
            let cnt = domainCountMap[dom] ?? 0
            appendItem(
                id: "dom.\(dom.wireKey)", tab: .views,
                title: TroveL10n.f("quickjump.dom.title", fallback: "资产域：%@", dom.displayName),
                subtitle: TroveL10n.t("quickjump.dom.sub", fallback: "按多模态资产域浏览"),
                icon: dom.sfSymbol, iconTint: dom.accentColor,
                badgeText: cnt > 0 ? "\(cnt)" : nil,
                searchKey: "资产域 domain \(dom.displayName) \(dom.wireKey)"
            ) { $0.setScope(.domain(dom)) }
        }

        // Format Categories
        for fmt in appState.formatCounts {
            appendItem(
                id: "fmt.\(fmt.key)", tab: .views,
                title: TroveL10n.f("quickjump.fmt.title", fallback: "格式：%@", fmt.label),
                subtitle: TroveL10n.t("quickjump.fmt.sub", fallback: "按媒体类型查看"),
                icon: TroveFormat.sfSymbol(forFormatKey: fmt.key),
                badgeText: "\(fmt.count)",
                searchKey: "格式 format \(fmt.label) \(fmt.key)"
            ) { $0.setScope(.format(fmt.key)) }
        }

        // ALL Tags (full catalog)
        for t in appState.tags {
            appendItem(
                id: "t.\(t.name)", tab: .tags, title: "# \(t.name)",
                subtitle: TroveL10n.t("quickjump.sub.tag", fallback: "标签"),
                icon: "number",
                badgeText: "\(t.count)",
                searchKey: "标签 tag \(t.name)"
            ) { $0.setScope(.tag(t.name)) }
        }

        // People (filtered against locked Private Vault items)
        let livePeople = appState.faceEngine
            .visiblePeople { appState.isItemHiddenInLockedVault(itemId: $0) }
            .filter { !($0.hidden ?? false) && $0.n > 0 }
        if !livePeople.isEmpty {
            for p in livePeople {
                appendItem(
                    id: "ppl.\(p.id)", tab: .views,
                    title: TroveL10n.f("quickjump.ppl.title", fallback: "人物：%@", p.displayLabel),
                    subtitle: TroveL10n.f("quickjump.ppl.sub_n", fallback: "按人物筛选 (%d 张)", p.n),
                    icon: "person",
                    badgeText: "\(p.n)",
                    searchKey: "人物 person \(p.displayLabel) \(p.name)"
                ) { $0.setScope(.person(p.displayLabel)) }
            }
        } else {
            for p in appState.currentFacets.peopleCounts {
                appendItem(
                    id: "ppl.\(p.key)", tab: .views,
                    title: TroveL10n.f("quickjump.ppl.title", fallback: "人物：%@", p.label),
                    subtitle: TroveL10n.t("quickjump.ppl.sub", fallback: "按人物筛选"),
                    icon: "person",
                    badgeText: "\(p.count)",
                    searchKey: "人物 person \(p.label)"
                ) { $0.setScope(.person(p.key)) }
            }
        }

        // Commands
        appendItem(
            id: "cmd.mcp.settings", tab: .commands,
            title: TroveL10n.t("menu.mcp_settings", fallback: "MCP 与 AI 接入设置…"),
            subtitle: TroveL10n.t("quickjump.cmd.mcp.sub", fallback: "配置 Claude / Cursor / Antigravity / Raycast 一键接入与隐私防火墙"),
            icon: "terminal", iconTint: .orange,
            badgeText: nil,
            searchKey: "mcp agent claude cursor antigravity raycast ai 隐私 防火墙 设置"
        ) { $0.openSettings(tab: .mcp) }
        appendItem(
            id: "cmd.ingest.settings", tab: .commands,
            title: TroveL10n.t("menu.ingest_and_mcp", fallback: "采集与监控设置…"),
            subtitle: TroveL10n.t("quickjump.cmd.ingest.sub", fallback: "管理浏览器扩展 127.0.0.1 采集服务与自动监控文件夹"),
            icon: "tray.and.arrow.down", iconTint: .teal,
            badgeText: nil,
            searchKey: "采集 监控 ingest watch 浏览器扩展 extension 端口 设置"
        ) { $0.openSettings(tab: .ingest) }
        appendItem(
            id: "cmd.icloud.settings", tab: .commands,
            title: TroveL10n.t("icloud.action.sync_settings", fallback: "iCloud 与同步设置…"),
            subtitle: TroveL10n.t("quickjump.cmd.icloud.sub", fallback: "查看 iCloud 状态、优化储存空间与活动诊断日志"),
            icon: "icloud", iconTint: .accentColor,
            badgeText: appState.isICloudLibrary ? appState.cloudSyncState.compactBadgeLabel : nil,
            searchKey: "icloud 同步 云同步 sync cloud 状态 设置"
        ) { $0.openSettings(tab: .sync) }
        if appState.cloudOnlyCount > 0 || appState.isICloudLibrary {
            appendItem(
                id: "cmd.icloud.cloudonly", tab: .views,
                title: TroveL10n.t("quickjump.v.cloudonly", fallback: "仅云端素材（未下载）"),
                subtitle: TroveL10n.t("quickjump.v.cloudonly.sub", fallback: "查看位于 iCloud 尚未下载到本地的占位素材"),
                icon: "icloud.and.arrow.down", iconTint: .accentColor,
                badgeText: "\(appState.cloudOnlyCount)",
                searchKey: "仅云端 未下载 icloud dataless cloud only 占位"
            ) { $0.setScope(.cloudOnly) }
        }
        if appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty {
            appendItem(
                id: "cmd.icloud.conflict", tab: .commands,
                title: TroveL10n.t("icloud.action.resolve_conflict", fallback: "检视并解决冲突…"),
                subtitle: TroveL10n.t("quickjump.cmd.conflict.sub", fallback: "对比主库、冲突副本与 NSFileVersion 并安全合并或归档"),
                icon: "exclamationmark.triangle.fill", iconTint: .red,
                searchKey: "同步冲突 conflict 冲突 恢复 合并 icloud"
            ) { $0.openBatchSheet(.syncConflict) }
        }
        if appState.libHandle != nil && appState.libraryKind == .troveManaged && !appState.hasSyncConflict && appState.cloudConflictVersions.isEmpty {
            appendItem(
                id: "cmd.icloud.move", tab: .commands,
                title: appState.isICloudLibrary
                    ? TroveL10n.t("icloud.action.move_to_local", fallback: "移回本地磁盘…")
                    : TroveL10n.t("icloud.action.move_to_icloud", fallback: "移至 iCloud Drive…"),
                subtitle: TroveL10n.t("quickjump.cmd.cloudmove.sub", fallback: "引导式原子迁移 .trovelib，保留缩略图与 AI 索引"),
                icon: appState.isICloudLibrary ? "internaldrive" : "icloud.and.arrow.up",
                iconTint: .accentColor,
                searchKey: "移至 icloud 移回本地 迁移 move cloud local"
            ) { $0.openBatchSheet(.cloudMove) }
        }
        appendItem(
            id: "cmd.aistudio", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.aistudio", fallback: "智能中心"),
            subtitle: TroveL10n.t("quickjump.cmd.aistudio.sub", fallback: "管理本地模型、索引状态与存储空间"),
            icon: "sparkles", iconTint: .accentColor, badgeText: "⌥⌘A", isShortcutBadge: true,
            searchKey: "智能中心 智能 ai 模型 语义 人脸 ocr studio"
        ) { $0.openAIStudio(tab: .overview) }
        appendItem(
            id: "cmd.semmode", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.semmode", fallback: "语义搜图"),
            subtitle: TroveL10n.t("quickjump.cmd.semmode.sub", fallback: "按画面内容、风格与场景搜索"),
            icon: "sparkle.magnifyingglass", iconTint: .accentColor, badgeText: "⇧⌘S", isShortcutBadge: true,
            searchKey: "语义搜图 语义检索 semantic search ai"
        ) { $0.toggleSearchMode() }
        appendItem(
            id: "cmd.sembuild", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.sembuild", fallback: "更新语义索引"),
            subtitle: TroveL10n.t("quickjump.cmd.sembuild.sub", fallback: "建立或增量更新画面语义搜图索引"),
            icon: "sparkle.magnifyingglass",
            searchKey: "更新语义索引 siglip 语义索引 build semantic index"
        ) { st in st.semanticEngine.buildIndex(appState: st, packId: st.aiModels.activeSemanticPackId) }
        appendItem(
            id: "cmd.facescan", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.facescan", fallback: "扫描人物"),
            subtitle: TroveL10n.t("quickjump.cmd.facescan.sub", fallback: "自动识别素材中的人物并聚类分组"),
            icon: "person.2",
            searchKey: "扫描人物 人脸 扫描 聚类 face scan cluster people"
        ) { st in st.faceEngine.scanLibrary(appState: st) }
        for mode in WallLayoutMode.allCases {
            appendItem(
                id: "cmd.lay.\(mode.rawValue)", tab: .commands,
                title: TroveL10n.f("quickjump.cmd.layout", fallback: "切换布局：%@", mode.label),
                subtitle: TroveL10n.t("quickjump.cmd.layout.sub", fallback: "视图模式"),
                icon: mode.sfSymbol, badgeText: "⌘\(mode.rawValue + 1)", isShortcutBadge: true,
                searchKey: "布局 layout \(mode.label)"
            ) { $0.setLayoutMode(mode) }
        }
        for lens in WorkspaceLens.selectableCases {
            appendItem(
                id: "cmd.lens.\(lens.rawValue)", tab: .commands,
                title: TroveL10n.f("quickjump.cmd.lens", fallback: "切换视角：%@", lens.displayName),
                subtitle: TroveL10n.t("quickjump.cmd.lens.sub", fallback: "工作台专业视角"),
                icon: lens.sfSymbol,
                iconTint: appState.lensState.resolvedLens == lens ? .accentColor : .secondary,
                searchKey: "视角 工作台 lens \(lens.displayName) \(lens.rawValue)"
            ) { $0.setWorkspaceLens(lens) }
        }
        appendItem(
            id: "cmd.viewopt", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.viewopt", fallback: "显示选项…"),
            subtitle: TroveL10n.t("quickjump.cmd.viewopt.sub", fallback: "调整卡片间距、圆角、显示信息与分组"),
            icon: "slider.horizontal.3", badgeText: "⌘J", isShortcutBadge: true,
            searchKey: "视图选项 显示选项 间距 圆角 分组 view options"
        ) { $0.showViewOptions.toggle() }
        appendItem(
            id: "cmd.shelf", tab: .commands,
            title: appState.showShelf
                ? TroveL10n.t("quickjump.cmd.shelf_hide", fallback: "隐藏暂存架")
                : TroveL10n.t("quickjump.cmd.shelf_show", fallback: "打开暂存架"),
            subtitle: TroveL10n.t("quickjump.cmd.shelf.sub", fallback: "跨视图中转收集箱"),
            icon: "tray.full", badgeText: "B", isShortcutBadge: true,
            searchKey: "暂存架 shelf"
        ) { $0.showShelf.toggle() }
        appendItem(
            id: "cmd.export", tab: .commands,
            title: TroveL10n.t("menu.export_assets", fallback: "导出所选素材…"),
            subtitle: TroveL10n.t("quickjump.cmd.export.sub", fallback: "原图导出或转码缩放为 JPEG/PNG/WebP/HEIC"),
            icon: "square.and.arrow.up", iconTint: .accentColor, badgeText: "⇧⌘E", isShortcutBadge: true,
            searchKey: "导出 转码 缩放 export jpeg png webp heic"
        ) { st in
            if st.selectedItemIndices.isEmpty && !st.shelfItemIds.isEmpty {
                st.openExportSheet(itemIds: st.shelfItemIds)
            } else {
                st.openExportSheet()
            }
        }
        appendItem(
            id: "cmd.dup", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.dup", fallback: "查找重复与相似素材…"),
            subtitle: TroveL10n.t("quickjump.cmd.dup.sub", fallback: "精确 SHA-1 查重与 dHash 视觉相似查重合并"),
            icon: "doc.on.doc", iconTint: .accentColor, badgeText: "⇧⌘D", isShortcutBadge: true,
            searchKey: "重复 相似 查重 合并 duplicates phash dhash sha1"
        ) { $0.openBatchSheet(.duplicates) }
        appendItem(
            id: "cmd.tagmgr", tab: .commands,
            title: TroveL10n.t("menu.tag_workbench", fallback: "标签管理…"),
            subtitle: TroveL10n.t("quickjump.cmd.tagmgr.sub", fallback: "标签总览、标签组、本体层级树与孤立清理"),
            icon: "tag.fill", iconTint: .accentColor, badgeText: "⇧⌘T", isShortcutBadge: true,
            searchKey: "标签 标签组 合并 重命名 删除 本体 层级 tag manager group ontology"
        ) { $0.openBatchSheet(.tagManager) }
        if !appState.selectedItemIndices.isEmpty && appState.isWritable {
            appendItem(
                id: "cmd.batchrename", tab: .commands,
                title: TroveL10n.t("quickjump.cmd.rename", fallback: "批量重命名选中素材…"),
                subtitle: TroveL10n.f("quickjump.cmd.rename.sub", fallback: "前后缀、正则替换与序号模板（已选 %d 项）", appState.selectedItemIndices.count),
                icon: "pencil.and.list.clipboard", badgeText: "⇧⌘B", isShortcutBadge: true,
                searchKey: "批量 重命名 编号 模板 正则 batch rename"
            ) { $0.openBatchSheet(.batchRename) }
        }
        if appState.isWritable {
            appendItem(
                id: "cmd.newsmart", tab: .commands,
                title: TroveL10n.t("quickjump.cmd.newsmart", fallback: "新建智能文件夹…"),
                subtitle: TroveL10n.t("quickjump.cmd.newsmart.sub", fallback: "自定义多条件动态筛选规则"),
                icon: "sparkles.rectangle.stack",
                searchKey: "新建 智能文件夹 条件 smart folder"
            ) { $0.openBatchSheet(.smartFolderEditor(editingId: nil)) }
        }
        appendItem(
            id: "cmd.maint", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.maint", fallback: "库快照与缺失文件修复…"),
            subtitle: TroveL10n.t("quickjump.cmd.maint.sub", fallback: "创建一致性 SQLite 快照或自动重定位缺失文件"),
            icon: "wrench.and.screwdriver",
            searchKey: "快照 备份 缺失 重定位 维护 snapshot relink missing maintenance"
        ) { $0.openBatchSheet(.maintenance) }
        if !appState.isInPlaceLibrary && appState.isWritable && appState.deletedCount > 0 {
            appendItem(
                id: "cmd.emptytrash", tab: .commands,
                title: TroveL10n.t("term.empty_trash", fallback: "清空废纸篓…"),
                subtitle: TroveL10n.f("quickjump.cmd.emptytrash.sub", fallback: "清空废纸篓中的 %d 项素材", appState.deletedCount),
                icon: "trash.slash", iconTint: .red,
                searchKey: "清空 废纸篓 清理 empty trash"
            ) { st in
                TroveBatchConfirm.confirmAndEmptyTrash(appState: st)
            }
        }
        appendItem(
            id: "cmd.ont", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.ont", fallback: "标签关系与管理…"),
            subtitle: TroveL10n.t("quickjump.cmd.ont.sub", fallback: "同义词、上下级关系与影子标签"),
            icon: "point.3.connected.trianglepath.dotted",
            searchKey: "标签 本体 关系 ontology synonym parent"
        ) { $0.showTagOntologySheet = true }
        appendItem(
            id: "cmd.rules", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.rules", fallback: "手动规则集与互斥组…"),
            subtitle: TroveL10n.t("quickjump.cmd.rules.sub", fallback: "配置手动规则集（点按立即应用）与互斥文件夹组"),
            icon: "wand.and.stars", badgeText: "⇧⌘A", isShortcutBadge: true,
            searchKey: "规则 自动 手动 互斥 smart rules"
        ) { $0.showSmartRulesSheet = true }
        if appState.vision.isIndexingOCR {
            appendItem(
                id: "cmd.ocr", tab: .commands,
                title: TroveL10n.t("quickjump.cmd.ocr_pause", fallback: "暂停图片文字识别 (OCR)"),
                subtitle: TroveL10n.t("quickjump.cmd.ocr_pause.sub", fallback: "暂停当前 OCR 扫描并保留已识别文字"),
                icon: "text.viewfinder", iconTint: .orange,
                searchKey: "暂停 取消 图片文字识别 图内文字 ocr 文字识别 cancel"
            ) { st in st.vision.cancelOCR() }
        } else {
            appendItem(
                id: "cmd.ocr", tab: .commands,
                title: TroveL10n.t("quickjump.cmd.ocr", fallback: "图片文字识别 (OCR)"),
                subtitle: TroveL10n.t("quickjump.cmd.ocr.sub", fallback: "全库识别图片中的多语言文字以支持全局搜索"),
                icon: "text.viewfinder",
                searchKey: "图片文字识别 图内文字 ocr 文字识别 index"
            ) { st in st.vision.runOCR(appState: st, allLibrary: true) }
        }
        if appState.vision.isIndexingVision {
            appendItem(
                id: "cmd.vis", tab: .commands,
                title: TroveL10n.t("quickjump.cmd.vis_pause", fallback: "暂停构建视觉特征索引"),
                subtitle: TroveL10n.t("quickjump.cmd.vis_pause.sub", fallback: "暂停当前视觉特征构建并保存已完成进度"),
                icon: "eye", iconTint: .orange,
                searchKey: "暂停 取消 视觉特征 featureprint knn cancel"
            ) { st in st.vision.cancelFeaturePrints() }
        } else {
            appendItem(
                id: "cmd.vis", tab: .commands,
                title: TroveL10n.t("quickjump.cmd.vis", fallback: "构建全库视觉特征索引"),
                subtitle: TroveL10n.t("quickjump.cmd.vis.sub", fallback: "全库构建离线视觉相似特征，未装语义模型时作兜底"),
                icon: "eye",
                searchKey: "视觉特征 featureprint knn index 全库"
            ) { st in st.vision.indexFeaturePrints(appState: st, allLibrary: true) }
        }
        appendItem(
            id: "cmd.filter", tab: .commands,
            title: appState.showFilterBar
                ? TroveL10n.t("quickjump.cmd.filter_hide", fallback: "隐藏筛选栏")
                : TroveL10n.t("quickjump.cmd.filter_show", fallback: "显示筛选栏"),
            subtitle: TroveL10n.t("quickjump.cmd.filter.sub", fallback: "顶部动态筛选条"),
            icon: "line.3.horizontal.decrease.circle", badgeText: "⇧⌘F", isShortcutBadge: true,
            searchKey: "筛选栏 filter"
        ) { $0.showFilterBar.toggle() }
        appendItem(
            id: "cmd.insp", tab: .commands,
            title: appState.showInspector
                ? TroveL10n.t("quickjump.cmd.insp_hide", fallback: "隐藏检查器")
                : TroveL10n.t("quickjump.cmd.insp_show", fallback: "显示检查器"),
            subtitle: TroveL10n.t("quickjump.cmd.insp.sub", fallback: "右侧属性面板"),
            icon: "sidebar.trailing", badgeText: "⌥⌘I", isShortcutBadge: true,
            searchKey: "检查器 inspector"
        ) { $0.toggleInspector() }
        appendItem(
            id: "cmd.manage_libraries", tab: .commands,
            title: TroveL10n.t("menu.manage_libraries", fallback: "管理资源库…"),
            subtitle: TroveL10n.t("sidebar.lib.switcher_help", fallback: "管理或切换资源库 (⌘L)"),
            icon: "books.vertical", iconTint: .accentColor, badgeText: "⌘L", isShortcutBadge: true,
            searchKey: "管理 切换 置顶 资源库 libraries manager switch pin"
        ) { $0.openLibraryManager() }
        appendItem(
            id: "cmd.open", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.open", fallback: "打开其他资源库…"),
            subtitle: TroveL10n.t("quickjump.cmd.open.sub", fallback: "切换或载入资源库"),
            icon: "folder.badge.plus", badgeText: "⌘O", isShortcutBadge: true,
            searchKey: "打开 open library"
        ) { $0.openLibraryPanel() }
        appendItem(
            id: "cmd.settings", tab: .commands,
            title: TroveL10n.t("quickjump.cmd.settings", fallback: "打开设置…"),
            subtitle: TroveL10n.t("quickjump.cmd.settings.sub", fallback: "外观、语言、画布浏览、本地智能与同步偏好"),
            icon: "gearshape", badgeText: "⌘,", isShortcutBadge: true,
            searchKey: "设置 偏好 settings preferences config"
        ) { $0.openSettings(tab: .general) }
        appendItem(
            id: "cmd.new_window", tab: .commands,
            title: TroveL10n.t("menu.new_window", fallback: "新建独立窗口"),
            subtitle: TroveL10n.t("quickjump.cmd.new_window.sub", fallback: "在独立窗口中并排浏览当前或其他资源库"),
            icon: "macwindow.badge.plus", badgeText: "⇧⌘N", isShortcutBadge: true,
            searchKey: "新建 窗口 独立多窗 new window multi"
        ) { st in
            let seed = st.libraryPath.isEmpty ? nil : st.libraryPath
            _ = WorkspaceWindowManager.shared.openNewWindow(libraryPath: seed)
        }
        appendItem(
            id: "cmd.boss_key", tab: .commands,
            title: TroveL10n.t("menu.privacy_shield", fallback: "一键隐身遮罩"),
            subtitle: TroveL10n.t("quickjump.cmd.boss_key.sub", fallback: "老板键：立即模糊整窗并静音音视频播放"),
            icon: "lock.shield", iconTint: .orange, badgeText: "⌘⇧H", isShortcutBadge: true,
            searchKey: "老板键 隐身 遮罩 隐私 boss key privacy shield hide"
        ) { _ in
            PrivacyVaultController.shared.togglePrivacyShield()
        }
        appendItem(
            id: "cmd.reload", tab: .commands,
            title: appState.isInPlaceLibrary
                ? TroveL10n.t("menu.rescan_inplace", fallback: "立即扫描对账")
                : TroveL10n.t("quickjump.cmd.reload", fallback: "刷新索引"),
            subtitle: appState.isInPlaceLibrary
                ? TroveL10n.t("quickjump.cmd.rescan_inplace.sub", fallback: "重新扫描磁盘目录并与原位索引对账")
                : TroveL10n.t("quickjump.cmd.reload.sub", fallback: "重新扫描同步外部修改"),
            icon: "arrow.clockwise", badgeText: "⇧⌘R", isShortcutBadge: true,
            searchKey: "刷新 扫描 对账 reload refresh rescan"
        ) { st in
            if st.isInPlaceLibrary {
                st.triggerInPlaceRescan()
            } else {
                st.reloadLibrary()
            }
        }
        if appState.canUndo && appState.isWritable {
            appendItem(
                id: "cmd.undo", tab: .commands,
                title: appState.undoMenuTitle,
                subtitle: TroveL10n.t("quickjump.cmd.undo.sub", fallback: "恢复到上一次编辑前的状态"),
                icon: "arrow.uturn.backward", badgeText: "⌘Z", isShortcutBadge: true,
                searchKey: "撤销 undo"
            ) { $0.undoLast() }
        }
        if appState.supportsRedo && appState.canRedo && appState.isWritable {
            appendItem(
                id: "cmd.redo", tab: .commands,
                title: appState.redoMenuTitle,
                subtitle: TroveL10n.t("quickjump.cmd.redo.sub", fallback: "恢复已撤销的编辑操作"),
                icon: "arrow.uturn.forward", badgeText: "⇧⌘Z", isShortcutBadge: true,
                searchKey: "重做 redo"
            ) { $0.redoLast() }
        }
        // Recent Libraries instant switch
        for recent in appState.recentLibraries where recent.path != appState.libraryPath {
            let kindBadge = recent.isApplePhotos
                ? TroveL10n.t("libmgr.badge.apple_photos", fallback: "Apple 照片")
                : recent.resolvedKind.badgeLabel
            let targetPath = recent.path
            let displayPath = recent.isApplePhotos
                ? TroveL10n.t("libmgr.path.apple_photos", fallback: "系统照片图库")
                : targetPath
            appendItem(
                id: "lib.\(targetPath)", tab: .commands,
                title: TroveL10n.f("quickjump.cmd.switch_lib", fallback: "切换资源库：%@", recent.name),
                subtitle: "\(kindBadge) · \(displayPath)",
                icon: recent.isApplePhotos ? "photo.on.rectangle.angled" : recent.resolvedKind.sfSymbol,
                iconTint: recent.isApplePhotos ? .pink : .accentColor,
                badgeText: kindBadge,
                isShortcutBadge: true,
                searchKey: "切换 资源库 最近 library switch recent \(recent.name) \(kindBadge)"
            ) { st in
                st.openLibrary(path: targetPath)
            }
        }
        for mode in AppearanceMode.allCases {
            appendItem(
                id: "cmd.app.\(mode.rawValue)", tab: .commands,
                title: TroveL10n.f("quickjump.cmd.appearance", fallback: "外观：%@", mode.label),
                subtitle: TroveL10n.t("quickjump.cmd.appearance.sub", fallback: "切换浅色或深色外观"),
                icon: "circle.lefthalf.filled",
                searchKey: "外观 theme dark light \(mode.label)"
            ) { $0.appearanceMode = mode }
        }

        return items
    }

    private func computeFilteredItems() -> [QuickJumpItem] {
        let rawQ = queryText.trimmingCharacters(in: .whitespacesAndNewlines)
        let q = rawQ.lowercased()
        if activeTab == .assets {
            return matchedAssets
        }
        let scoped = activeTab == .all ? catalog : catalog.filter { $0.tab == activeTab }
        if q.isEmpty {
            let scored = scoped.enumerated().map { idx, item in
                (item: item, mru: mruCounts[item.id] ?? 0, origIdx: idx)
            }.sorted { a, b in
                if a.mru != b.mru { return a.mru > b.mru }
                return a.origIdx < b.origIdx
            }
            return Array(scored.prefix(60).map(\.item))
        }
        let terms = q.split(separator: " ").map(String.init)

        func matchStrength(_ item: QuickJumpItem) -> Int {
            let rawTitle = item.title.lowercased()
            let cleanTitle = rawTitle.hasPrefix("# ") ? String(rawTitle.dropFirst(2)) : rawTitle
            if cleanTitle == q || rawTitle == q { return 3 }
            if cleanTitle.hasPrefix(q) || rawTitle.hasPrefix(q) { return 2 }
            if item.searchKeyLower.split(separator: " ").contains(where: { $0.hasPrefix(q) }) {
                return 1
            }
            return 0
        }

        // Schwartzian transform: precompute matchStrength + MRU once per candidate before sorting
        var scored: [(item: QuickJumpItem, strength: Int, mru: Int, origIdx: Int)] = []
        scored.reserveCapacity(min(scoped.count, 128))
        for (idx, item) in scoped.enumerated() {
            guard terms.allSatisfy({ item.searchKeyLower.contains($0) }) else { continue }
            scored.append((item, matchStrength(item), mruCounts[item.id] ?? 0, idx))
        }

        scored.sort { a, b in
            if a.strength != b.strength { return a.strength > b.strength }
            if a.mru != b.mru { return a.mru > b.mru }
            return a.origIdx < b.origIdx
        }

        let strongCatalogCount = scored.prefix(while: { $0.strength > 0 }).count
        var matched = scored.map(\.item)

        // Inject direct asset filename matches when searching in All tab (after strong command/folder/tag matches)
        if activeTab == .all && !matchedAssets.isEmpty {
            let insertAt = min(matched.count, max(strongCatalogCount, 3))
            matched.insert(contentsOf: matchedAssets, at: insertAt)
        }

        if activeTab == .all || activeTab == .commands {
            let semAction = QuickJumpItem(
                id: "dynamic.semantic.\(rawQ)",
                tab: .commands,
                title: TroveL10n.f("quickjump.sem.query", fallback: "语义搜图「%@」", rawQ),
                subtitle: TroveL10n.t("quickjump.cmd.semmode.sub", fallback: "按画面内容、风格与场景搜索"),
                icon: "sparkle.magnifyingglass",
                iconTint: .accentColor,
                badgeText: TroveL10n.t("search.semantic_badge", fallback: "语义"),
                isShortcutBadge: true,
                searchKeyLower: q
            ) { st in
                st.triggerSemanticSearch(query: rawQ)
            }
            if matched.isEmpty {
                matched.append(semAction)
            } else {
                // Keep exact/prefix commands, folders, tags, and assets ahead of semantic fallback.
                if matched.count >= 80 {
                    matched = Array(matched.prefix(79))
                }
                matched.append(semAction)
            }
        }
        return Array(matched.prefix(80))
    }
}

private struct QuickJumpResultRow: View, Equatable {
    let itemId: String
    let rowIndex: Int
    let title: String
    let subtitle: String
    let icon: String
    let iconTint: Color
    let badgeText: String?
    let isShortcutBadge: Bool
    let isSelected: Bool
    let onSelect: () -> Void
    let onHoverSelect: () -> Void

    static func == (lhs: QuickJumpResultRow, rhs: QuickJumpResultRow) -> Bool {
        lhs.itemId == rhs.itemId
            && lhs.rowIndex == rhs.rowIndex
            && lhs.title == rhs.title
            && lhs.subtitle == rhs.subtitle
            && lhs.icon == rhs.icon
            && lhs.iconTint == rhs.iconTint
            && lhs.badgeText == rhs.badgeText
            && lhs.isShortcutBadge == rhs.isShortcutBadge
            && lhs.isSelected == rhs.isSelected
    }

    var body: some View {
        Button(action: onSelect) {
            HStack(spacing: 11) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .regular))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(isSelected ? Color.accentColor : iconTint)
                    .frame(width: 22, height: 22)

                VStack(alignment: .leading, spacing: 1.5) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 8)

                if let badge = badgeText {
                    if isShortcutBadge {
                        Text(badge)
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                TroveGlassTokens.recessedWellFill,
                                in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                            )
                    } else {
                        Text(badge)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }
                }

                Image(systemName: "return")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 14)
                    .opacity(isSelected ? 1 : 0)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7.5)
            .background(
                isSelected ? TroveGlassTokens.rowSelectedFill : Color.clear,
                in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .troveNoFocusRing()
        .onHover { hovering in
            if hovering {
                onHoverSelect()
            }
        }
    }
}
