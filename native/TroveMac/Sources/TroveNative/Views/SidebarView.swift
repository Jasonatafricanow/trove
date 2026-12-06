import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct SidebarView: View {
    @ObservedObject var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @AppStorage("trove.v08.sb.expLibrary") private var expLibrary = true
    @AppStorage("trove.v08.sb.expPinned") private var expPinned = true
    @AppStorage("trove.v08.sb.expOrganize") private var expOrganize = true
    @AppStorage("trove.v08.sb.expSmartFolders") private var expSmartFolders = true
    @AppStorage("trove.v08.sb.expPhysicalFolders") private var expPhysicalFolders = true
    @AppStorage("trove.v08.sb.expVirtualFolders") private var expVirtualFolders = true
    @AppStorage("trove.v08.sb.expFolders") private var expFolders = true
    @AppStorage("trove.v085.sb.expPrivateVault") private var expPrivateVault = true
    @AppStorage("trove.v09.sb.expDomains") private var expDomains = true
    @AppStorage("trove.v08.sb.expFormats") private var expFormats = false
    @AppStorage("trove.v08.sb.expTagGroups") private var expTagGroups = true
    @AppStorage("trove.v08.sb.expTags") private var expTags = false

    @ViewState private var pinnedFolderIds: [String] = []
    @ViewState private var pinnedTagNames: [String] = []
    @ViewState private var folderFilterText = ""
    @ViewState private var tagFilterText = ""
    @ViewState private var renamingTagName: String? = nil
    @ViewState private var renamingTagDraft = ""
    @ViewState private var movingFolderRequest: MoveFolderRequest? = nil
    @ViewState private var isLibraryCardHovered = false
    @ViewState private var isLibraryMenuHovered = false
    @ViewState private var isRootFolderDropTargeted = false

    private static let pinnedFoldersByLibKey = "trove.v09.sb.pinnedFoldersByLib"
    private static let pinnedTagsByLibKey = "trove.v09.sb.pinnedTagsByLib"
    private static let legacyPinnedFoldersKey = "trove.v08.sb.pinnedFolders"
    private static let legacyPinnedTagsKey = "trove.v08.sb.pinnedTags"

    private struct MoveFolderRequest: Identifiable {
        let node: FolderTreeNode
        let parentId: String?
        var id: String { node.id }
    }

    private static let folderIdDropType = UTType(exportedAs: "com.trove.folder-id", conformingTo: .utf8PlainText)

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    private var activeLibraryPinScopeKey: String {
        let trimmed = appState.libraryPath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "__default__" }
        return URL(fileURLWithPath: trimmed).standardizedFileURL.path
    }

    private func loadPinnedFavoritesForCurrentLibrary() {
        let ud = UserDefaults.standard
        let libKey = activeLibraryPinScopeKey
        if let map = ud.dictionary(forKey: Self.pinnedFoldersByLibKey) as? [String: [String]] {
            pinnedFolderIds = map[libKey] ?? []
        } else if let legacy = ud.string(forKey: Self.legacyPinnedFoldersKey), !legacy.isEmpty {
            pinnedFolderIds = legacy.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        } else {
            pinnedFolderIds = []
        }

        if let map = ud.dictionary(forKey: Self.pinnedTagsByLibKey) as? [String: [String]] {
            pinnedTagNames = map[libKey] ?? []
        } else if let legacy = ud.string(forKey: Self.legacyPinnedTagsKey), !legacy.isEmpty {
            pinnedTagNames = legacy.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
        } else {
            pinnedTagNames = []
        }
    }

    private func persistPinnedFolders(_ list: [String]) {
        guard appState.shouldPersistUserPreferences else { return }
        let ud = UserDefaults.standard
        var map = (ud.dictionary(forKey: Self.pinnedFoldersByLibKey) as? [String: [String]]) ?? [:]
        map[activeLibraryPinScopeKey] = list
        ud.set(map, forKey: Self.pinnedFoldersByLibKey)
    }

    private func persistPinnedTags(_ list: [String]) {
        guard appState.shouldPersistUserPreferences else { return }
        let ud = UserDefaults.standard
        var map = (ud.dictionary(forKey: Self.pinnedTagsByLibKey) as? [String: [String]]) ?? [:]
        map[activeLibraryPinScopeKey] = list
        ud.set(map, forKey: Self.pinnedTagsByLibKey)
    }

    private func togglePinFolder(_ id: String) {
        var list = pinnedFolderIds
        if list.contains(id) {
            list.removeAll { $0 == id }
        } else {
            list.append(id)
        }
        pinnedFolderIds = list
        persistPinnedFolders(list)
    }

    private func togglePinTag(_ name: String) {
        var list = pinnedTagNames
        if list.contains(name) {
            list.removeAll { $0 == name }
        } else {
            list.append(name)
        }
        pinnedTagNames = list
        persistPinnedTags(list)
    }

    private static func filterFolderTree(_ nodes: [FolderTreeNode], query: String) -> [FolderTreeNode] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !q.isEmpty else { return nodes }
        return nodes.compactMap { node in
            let filteredChildren = filterFolderTree(node.children, query: q)
            if node.name.lowercased().contains(q) || !filteredChildren.isEmpty {
                return node.withChildren(filteredChildren)
            }
            return nil
        }
    }

    private static func countNodes(_ nodes: [FolderTreeNode]) -> Int {
        nodes.reduce(0) { $0 + 1 + countNodes($1.children) }
    }

    private func selectScope(_ next: SidebarScope) {
        if appState.scope != next {
            appState.setScope(next)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            // Pinned borderless Library Workspace Header — decoupled from section collapse
            // so hovering the switcher button never triggers a disclosure chevron or horizontal shift.
            librarySwitcherCard
                .padding(.horizontal, 8)
                .padding(.top, 2)
                .padding(.bottom, 6)

            TroveGlassDivider(inset: 12)

            ScrollView(.vertical, showsIndicators: true) {
                LazyVStack(alignment: .leading, spacing: 10) {
                    libraryCoreSection
                    pinnedFavoritesSection
                    organizeSection
                    if appState.libHandle != nil {
                        smartFoldersSection
                    }
                    if appState.libHandle != nil && !appState.flatFolders.isEmpty {
                        TroveGlassTextField(
                            placeholder: TroveL10n.t("sidebar.filter_folders.placeholder", fallback: "快速过滤文件夹…"),
                            text: $folderFilterText,
                            leadingIcon: "magnifyingglass",
                            font: .caption,
                            showsClearButton: true,
                            cornerRadius: TroveGlassTokens.controlRadius,
                            paddingH: 8,
                            paddingV: 4.5,
                            accessibilityLabelText: TroveL10n.t("sidebar.filter_folders.a11y", fallback: "过滤侧边栏文件夹")
                        )
                        .padding(.horizontal, 2)
                        .padding(.vertical, 2)
                    }
                    foldersSections
                    if appState.libHandle != nil && appState.privacyVault.hasVaultFolders(forLibraryKey: appState.currentVaultLibraryKey) {
                        privateVaultSection
                    }
                    if appState.libHandle != nil {
                        domainsSection
                    }
                    if !appState.formatCounts.isEmpty && visibleDomainStats.isEmpty {
                        formatsSection
                    }
                    if !appState.tagGroups.isEmpty {
                        tagGroupsSection
                    }
                    if !appState.tags.isEmpty {
                        tagsSection
                    }
                }
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 12)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
            }
            .scrollIndicators(.automatic)
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            VStack(spacing: 0) {
                TroveGlassDivider(inset: 10)
                SidebarActivityFooter(
                    appState: appState,
                    importController: appState.importController,
                    aiModels: appState.aiModels,
                    semanticEngine: appState.semanticEngine,
                    faceEngine: appState.faceEngine,
                    vision: appState.vision,
                    cloudHydration: appState.cloudHydration,
                    cloudMigrator: appState.cloudMigrator
                )
                ICloudSidebarStatusStrip(
                    appState: appState,
                    hydration: appState.cloudHydration
                )
                .troveNoFocusRing()
                .padding(.horizontal, 4)
                SidebarIngestStatusStrip(
                    appState: appState,
                    ingest: WorkspaceWindowManager.shared.sharedHTTPIngestManager ?? appState.ingestManager
                )
                .troveNoFocusRing()
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
            }
            .padding(.bottom, 2)
        }
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        .troveGlassPanel(edge: .leading)
        .navigationSplitViewColumnWidth(
            min: TroveGlassTokens.sidebarMinWidth,
            ideal: TroveGlassTokens.sidebarIdealWidth,
            max: TroveGlassTokens.sidebarMaxWidth
        )
        .sheet(isPresented: Binding(
            get: { renamingTagName != nil },
            set: { if !$0 { renamingTagName = nil } }
        )) {
            if let oldTag = renamingTagName {
                TextInputSheet(
                    title: TroveL10n.f("sidebar.rename_tag.title", fallback: "重命名标签「#%@」", oldTag),
                    placeholder: TroveL10n.t("sidebar.rename_tag.placeholder", fallback: "输入新标签名…"),
                    confirmTitle: TroveL10n.t("sidebar.rename_tag.confirm", fallback: "重命名"),
                    text: $renamingTagDraft,
                    onCancel: { renamingTagName = nil },
                    onConfirm: {
                        let newName = renamingTagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                        renamingTagName = nil
                        guard !newName.isEmpty, newName != oldTag else { return }
                        Task { @MainActor in
                            _ = await appState.renameGlobalTag(from: oldTag, to: newName)
                        }
                    }
                )
            }
        }
        .sheet(item: $movingFolderRequest) { req in
            SidebarMoveFolderSheet(
                node: req.node,
                parentId: req.parentId,
                appState: appState,
                onDismiss: { movingFolderRequest = nil }
            )
        }
        .onAppear {
            loadPinnedFavoritesForCurrentLibrary()
        }
        .troveOnChange(of: appState.libraryPath) { _, _ in
            tagFilterText = ""
            loadPinnedFavoritesForCurrentLibrary()
        }
    }

    // MARK: - Pinned Borderless Library Workspace Header

    private var libraryIconTint: Color {
        guard appState.libHandle != nil else { return .accentColor }
        if appState.isApplePhotosLibrary { return .pink }
        switch appState.libraryKind {
        case .troveManaged: return .accentColor
        case .inPlaceFolder: return .teal
        case .eagleLegacy: return .orange
        }
    }

    private var librarySwitcherCard: some View {
        let hasLib = appState.libHandle != nil
        let iconName: String = {
            guard hasLib else { return "books.vertical" }
            return appState.isApplePhotosLibrary ? "photo.on.rectangle.angled" : appState.libraryKind.sfSymbol
        }()
        let headerShape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
        let switcherHelp = TroveL10n.t("sidebar.lib.switcher_help", fallback: "管理或切换资源库 (⌘L)")

        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Button {
                    appState.openLibraryManager()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: iconName)
                            .font(.callout.weight(.semibold))
                            .symbolRenderingMode(.hierarchical)
                            .foregroundStyle(libraryIconTint)
                            .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                        Text(hasLib ? appState.libraryName : TroveL10n.t("sidebar.section.library", fallback: "图库"))
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(switcherHelp)
                .accessibilityLabel(switcherHelp)

                if hasLib {
                    HStack(spacing: 6) {
                        if appState.isApplePhotosLibrary {
                            quietLibraryKindTag(TroveL10n.t("libmgr.badge.apple_photos", fallback: "Apple 照片"))
                                .help(TroveL10n.t("libmgr.path.apple_photos", fallback: "系统照片图库"))
                        } else if appState.libraryKind == .eagleLegacy {
                            Button {
                                appState.openSetupWizard(.migrate(preselectedSource: appState.libraryPath))
                            } label: {
                                quietLibraryKindTag(appState.libraryKind.badgeLabel)
                            }
                            .buttonStyle(.plain)
                            .help(TroveL10n.t("sidebar.lib.eagle_upgrade_help", fallback: "当前为 Eagle 兼容库，点按一键无损升级为 Trove 原生库"))
                        } else if appState.libraryKind == .inPlaceFolder {
                            quietLibraryKindTag(appState.libraryKind.badgeLabel)
                                .help(TroveL10n.f("sidebar.lib.inplace_root_help", fallback: "原位模式 · 磁盘根目录：%@", appState.libraryPath))
                        } else {
                            quietLibraryKindTag(appState.libraryKind.badgeLabel)
                                .help(appState.libraryPath)
                        }
                        ICloudStatusCompactPill(appState: appState)
                    }
                    .padding(.leading, TroveGlassTokens.sidebarIconSlot + 8)
                } else {
                    Text(TroveL10n.t("sidebar.lib.none_open", fallback: "未打开资源库"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .padding(.leading, TroveGlassTokens.sidebarIconSlot + 8)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            // Fixed-width trailing switcher slot — borderless and immovable on hover.
            Button {
                appState.openLibraryManager()
            } label: {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isLibraryMenuHovered ? TroveGlassTokens.rowHoverFill : Color.clear)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(isLibraryMenuHovered ? Color.primary : Color.secondary)
                }
                .frame(width: 24, height: 24)
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(switcherHelp)
            .help(switcherHelp)
            .frame(width: 24, height: 24)
            .fixedSize()
            .onHover { hovering in
                isLibraryMenuHovered = hovering
            }
            .troveMotion(TroveMotion.hover, value: isLibraryMenuHovered, enabled: animationsEnabled)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(isLibraryCardHovered ? TroveGlassTokens.rowHoverFill : Color.clear, in: headerShape)
        .contentShape(headerShape)
        .onHover { hovering in
            isLibraryCardHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isLibraryCardHovered, enabled: animationsEnabled)
        .contextMenu {
            librarySwitcherContextMenuItems
        }
    }

    private func quietLibraryKindTag(_ label: String) -> some View {
        Text(label)
            .font(.caption2.weight(.medium))
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(TroveGlassTokens.recessedWellFill, in: Capsule())
            .fixedSize()
    }

    @ViewBuilder
    private var librarySwitcherContextMenuItems: some View {
        Button {
            appState.openLibraryManager()
        } label: {
            Label(TroveL10n.t("menu.manage_libraries", fallback: "管理资源库…"), systemImage: "books.vertical")
        }

        let pinnedLibs = appState.recentLibraries.filter(\.pinned)
        let recentUnpinned = Array(appState.recentLibraries.filter { !$0.pinned }.prefix(5))
        if !pinnedLibs.isEmpty || !recentUnpinned.isEmpty {
            Divider()
            if !pinnedLibs.isEmpty {
                Section(TroveL10n.t("libmgr.section.pinned", fallback: "置顶")) {
                    ForEach(pinnedLibs) { rec in
                        quickSwitchLibraryContextItem(rec)
                    }
                }
            }
            if !recentUnpinned.isEmpty {
                Section(TroveL10n.t("toolbar.menu.recent", fallback: "最近打开")) {
                    ForEach(recentUnpinned) { rec in
                        quickSwitchLibraryContextItem(rec)
                    }
                }
            }
        }

        Divider()
        Button {
            appState.openSetupWizard(.create)
        } label: {
            Label(TroveL10n.t("toolbar.menu.new_lib", fallback: "新建资源库…"), systemImage: "plus.rectangle.on.folder")
        }
        Button {
            appState.openLibraryPanel()
        } label: {
            Label(TroveL10n.t("menu.open_library", fallback: "打开资源库…"), systemImage: "folder.badge.plus")
        }
        Button {
            appState.openSetupWizard(.mountInPlace)
        } label: {
            Label(TroveL10n.t("toolbar.menu.mount_folder", fallback: "挂载本地文件夹…"), systemImage: "folder.badge.gearshape")
        }
        Button {
            appState.openSetupWizard(.mountApplePhotos)
        } label: {
            Label(TroveL10n.t("toolbar.menu.mount_apple_photos", fallback: "挂载 Apple 照片…"), systemImage: "photo.on.rectangle.angled")
        }
    }

    private func quickSwitchLibraryContextItem(_ rec: RecentLibraryEntry) -> some View {
        let badge = rec.isApplePhotos
            ? TroveL10n.t("libmgr.badge.apple_photos", fallback: "Apple 照片")
            : rec.resolvedKind.badgeLabel
        let recCanon = URL(fileURLWithPath: rec.path).standardizedFileURL.path
        let curCanon = appState.libraryPath.isEmpty ? "" : URL(fileURLWithPath: appState.libraryPath).standardizedFileURL.path
        let isCurrent = appState.libHandle != nil && recCanon == curCanon
        let symbol = isCurrent
            ? "checkmark"
            : (rec.isApplePhotos ? "photo.on.rectangle.angled" : rec.resolvedKind.sfSymbol)
        return Button {
            guard !isCurrent else { return }
            appState.openLibrary(path: rec.path)
        } label: {
            Label("\(rec.name) · \(badge) (\(rec.itemCount))", systemImage: symbol)
        }
        .disabled(isCurrent)
    }

    // MARK: - Sections

    private var libraryCoreSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                TroveL10n.t("sidebar.section.library", fallback: "图库"),
                isExpanded: $expLibrary,
                animationsEnabled: animationsEnabled
            )
            .padding(.horizontal, 4)

            if expLibrary {
                VStack(alignment: .leading, spacing: 2) {
                    SidebarDroppableRootRow(
                        title: TroveL10n.t("scope.all", fallback: "全部素材"),
                        icon: "square.grid.2x2",
                        count: appState.aliveCount,
                        iconTint: .accentColor,
                        scope: .all,
                        appState: appState
                    )
                    let isPeopleScopeActive: Bool = {
                        switch appState.scope {
                        case .people, .person: return true
                        default: return false
                        }
                    }()
                    SidebarPeopleRow(
                        faceEngine: appState.faceEngine,
                        fallbackCount: appState.currentFacets.peopleCounts.count,
                        isSelected: isPeopleScopeActive,
                        animationsEnabled: animationsEnabled
                    ) {
                        selectScope(.people)
                    }
                    SidebarItemDropTargetRow(
                        title: TroveL10n.t("scope.moodboards", fallback: "情绪板"),
                        icon: "rectangle.3.group",
                        count: appState.extendedMeta.doc.moodboards.count,
                        iconTint: .pink,
                        scope: .moodboards,
                        appState: appState,
                        animationsEnabled: animationsEnabled,
                        onSelect: { selectScope(.moodboards) },
                        onDropItemIds: { ids in
                            _ = appState.addItemIdsToMoodboard(ids, boardId: appState.activeMoodboardId)
                        }
                    )
                    SidebarItemDropTargetRow(
                        title: appState.trashScopeTitle,
                        icon: appState.trashScopeSymbol,
                        count: appState.deletedCount,
                        iconTint: appState.isInPlaceLibrary ? .teal : Color.red.opacity(0.82),
                        scope: .trash,
                        appState: appState,
                        animationsEnabled: animationsEnabled,
                        canAcceptItemDrop: appState.scope != .trash,
                        onSelect: { selectScope(.trash) },
                        onDropItemIds: { ids in
                            guard appState.scope != .trash else { return }
                            appState.moveItemIdsToTrash(ids)
                        }
                    )
                    .help(
                        appState.isInPlaceLibrary
                            ? TroveL10n.t("sidebar.trash.inplace_help", fallback: "已从 Trove 索引隐藏的原位素材（磁盘原文件未改动，可随时还原）")
                            : TroveL10n.t("term.trash", fallback: "废纸篓")
                    )
                    .contextMenu {
                        if !appState.isInPlaceLibrary {
                            Button(TroveL10n.t("term.empty_trash", fallback: "清空废纸篓…"), role: .destructive) {
                                TroveBatchConfirm.confirmAndEmptyTrash(appState: appState)
                            }
                            .disabled(!appState.isWritable || appState.deletedCount == 0)
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private var pinnedFavoritesSection: some View {
        let hiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        let activePinnedFolders = pinnedFolderIds.compactMap { fid -> FlatFolderItem? in
            if hiddenVaultIds.contains(fid) { return nil }
            return appState.flatFolders.first(where: { $0.id == fid })
        }
        let activePinnedTags = pinnedTagNames.compactMap { tName in
            appState.tags.first(where: { $0.name == tName })
        }
        let totalPinned = activePinnedFolders.count + activePinnedTags.count

        if totalPinned > 0 {
            VStack(alignment: .leading, spacing: 2) {
                TroveGlassSectionHeader(
                    TroveL10n.t("sidebar.section.pinned", fallback: "置顶收藏"),
                    count: totalPinned,
                    isExpanded: $expPinned,
                    animationsEnabled: animationsEnabled
                )
                .padding(.horizontal, 4)

                if expPinned {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(activePinnedFolders) { f in
                            SidebarItemDropTargetRow(
                                title: f.name,
                                icon: f.isPhysicalFS ? "folder" : "pin.fill",
                                count: f.count,
                                iconTint: TroveFormat.colorFromName(appState.effectiveFolderColor(folderId: f.id, fallback: nil)) ?? .orange,
                                scope: .folder(f.id),
                                appState: appState,
                                animationsEnabled: animationsEnabled,
                                canAcceptItemDrop: !f.isPhysicalFS,
                                blockedItemDropToast: f.isPhysicalFS
                                    ? TroveL10n.t("sidebar.drop.err_physical_item", fallback: "物理磁盘目录为只读镜像，如需多归类请拖入「虚拟合集」")
                                    : nil,
                                onSelect: { selectScope(.folder(f.id)) },
                                onDropItemIds: { ids in
                                    appState.addItems(ids: ids, toFolder: f.id)
                                },
                                onDropFileURLs: { urls in
                                    appState.importExternalURLs(urls, targetFolderId: f.id)
                                }
                            )
                            .contextMenu {
                                Button(TroveL10n.t("sidebar.action.unpin", fallback: "取消置顶")) { togglePinFolder(f.id) }
                            }
                        }
                        ForEach(activePinnedTags) { t in
                            SidebarItemDropTargetRow(
                                title: t.name,
                                icon: "number",
                                count: t.count,
                                iconTint: .orange,
                                scope: .tag(t.name),
                                appState: appState,
                                animationsEnabled: animationsEnabled,
                                onSelect: { selectScope(.tag(t.name)) },
                                onDropItemIds: { ids in
                                    appState.appendTags([t.name], toItemIds: ids)
                                }
                            )
                            .contextMenu {
                                Button(TroveL10n.t("sidebar.action.unpin", fallback: "取消置顶")) { togglePinTag(t.name) }
                            }
                        }
                    }
                    .transition(.opacity)
                }
            }
        }
    }

    private var organizeSection: some View {
        SidebarOrganizeSectionView(
            appState: appState,
            isExpanded: $expOrganize,
            animationsEnabled: animationsEnabled,
            onSelectScope: { selectScope($0) }
        )
    }

    private var smartFoldersSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                TroveL10n.t("sidebar.section.smart_folders", fallback: "智能文件夹"),
                count: appState.smartFolders.count,
                isExpanded: $expSmartFolders,
                animationsEnabled: animationsEnabled
            ) {
                TroveGlassIconButton(
                    systemImage: "plus",
                    size: TroveGlassTokens.sidebarActionSlot,
                    iconSize: 11,
                    iconWeight: .semibold,
                    isDisabled: !appState.isWritable
                ) {
                    appState.openBatchSheet(.smartFolderEditor(editingId: nil))
                }
                .help(appState.isWritable ? TroveL10n.t("toolbar.menu.new_smart_folder", fallback: "新建智能文件夹…") : appState.readOnlyReasonMessage)
                .accessibilityLabel(TroveL10n.t("sidebar.smart.new_a11y", fallback: "新建智能文件夹"))
            }
            .padding(.horizontal, 4)

            if expSmartFolders {
                VStack(alignment: .leading, spacing: 2) {
                    if appState.smartFolders.isEmpty {
                        sidebarEmptyPlaceholder(TroveL10n.t("sidebar.smart.empty", fallback: "暂无智能文件夹"))
                    } else {
                        ForEach(appState.smartFolders) { sf in
                            sidebarRow(
                                sf.name,
                                icon: "sparkles.rectangle.stack",
                                count: sf.count,
                                iconTint: TroveFormat.colorFromName(sf.iconColor) ?? .indigo,
                                tag: .smartFolder(sf.id)
                            )
                            .contextMenu {
                                Button(TroveL10n.t("sidebar.smart.edit", fallback: "编辑条件…")) {
                                    appState.openBatchSheet(.smartFolderEditor(editingId: sf.id))
                                }
                                .disabled(!appState.isWritable)

                                Divider()

                                Button(TroveL10n.t("sidebar.smart.delete", fallback: "删除智能文件夹"), role: .destructive) {
                                    confirmDeleteSmartFolder(sf)
                                }
                                .disabled(!appState.isWritable)
                            }
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }

    @ViewBuilder
    private var foldersSections: some View {
        let isFilteringFolders = !folderFilterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let vaultRootIds = appState.privacyVault.vaultFolderIds(forLibraryKey: appState.currentVaultLibraryKey)
        if appState.isInPlaceLibrary {
            let visiblePhys = Self.pruneFolders(appState.physicalFolderTree, excluding: vaultRootIds)
            let physTree = Self.filterFolderTree(visiblePhys, query: folderFilterText)
            let physCount = Self.countNodes(physTree)
            VStack(alignment: .leading, spacing: 2) {
                TroveGlassSectionHeader(
                    TroveL10n.t("sidebar.section.disk_folders", fallback: "磁盘目录"),
                    count: physCount,
                    isExpanded: $expPhysicalFolders,
                    animationsEnabled: animationsEnabled
                ) {
                    TroveGlassIconButton(
                        systemImage: "arrow.clockwise",
                        size: TroveGlassTokens.sidebarActionSlot,
                        iconSize: 11,
                        iconWeight: .semibold,
                        isDisabled: appState.isReconcilingInPlace
                    ) {
                        appState.triggerInPlaceRescan()
                    }
                    .help(
                        appState.isReconcilingInPlace
                            ? TroveL10n.t("toolbar.menu.reconciling", fallback: "正在扫描对账…")
                            : TroveL10n.t("sidebar.disk.reconcile_help", fallback: "立即扫描对账物理目录")
                    )
                    .accessibilityLabel(TroveL10n.t("sidebar.disk.reconcile_a11y", fallback: "扫描对账磁盘目录"))
                }
                .padding(.horizontal, 4)

                if expPhysicalFolders {
                    VStack(alignment: .leading, spacing: 2) {
                        if physTree.isEmpty {
                            sidebarEmptyPlaceholder(
                                folderFilterText.isEmpty
                                    ? TroveL10n.t("sidebar.disk.empty", fallback: "暂无子目录（素材位于根目录）")
                                    : TroveL10n.t("sidebar.disk.empty_filter", fallback: "无匹配磁盘目录")
                            )
                        } else {
                            let physIds = physTree.map(\.id)
                            let pinnedSet = Set(pinnedFolderIds)
                            ForEach(Array(physTree.enumerated()), id: \.element.id) { idx, node in
                                FolderTreeRow(
                                    node: node,
                                    depth: 0,
                                    parentId: nil,
                                    siblingIds: physIds,
                                    siblingIndex: idx,
                                    appState: appState,
                                    pinnedFolderIds: pinnedSet,
                                    forceExpand: isFilteringFolders,
                                    onTogglePin: { togglePinFolder($0) }
                                )
                            }
                        }
                    }
                    .transition(.opacity)
                }
            }

            let visibleVirt = Self.pruneFolders(appState.virtualFolderTree, excluding: vaultRootIds)
            let virtTree = Self.filterFolderTree(visibleVirt, query: folderFilterText)
            let virtCount = Self.countNodes(virtTree)
            VStack(alignment: .leading, spacing: 2) {
                TroveGlassSectionHeader(
                    TroveL10n.t("sidebar.section.vcols", fallback: "虚拟合集"),
                    count: virtCount,
                    isExpanded: $expVirtualFolders,
                    animationsEnabled: animationsEnabled
                ) {
                    TroveGlassIconButton(
                        systemImage: "plus",
                        size: TroveGlassTokens.sidebarActionSlot,
                        iconSize: 11,
                        iconWeight: .semibold,
                        isDisabled: !appState.isWritable
                    ) {
                        appState.newFolderParentId = nil
                        appState.newFolderNameDraft = ""
                        appState.showNewFolderSheet = true
                    }
                    .help(appState.isWritable ? TroveL10n.t("sheet.new_vcol.title", fallback: "新建虚拟合集") : appState.readOnlyReasonMessage)
                    .accessibilityLabel(TroveL10n.t("sheet.new_vcol.title", fallback: "新建虚拟合集"))
                }
                .padding(.horizontal, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isRootFolderDropTargeted && appState.isWritable ? Color.accentColor.opacity(0.18) : Color.clear)
                )
                .onDrop(of: [Self.folderIdDropType], isTargeted: $isRootFolderDropTargeted) { providers in
                    handleDropFolderToRoot(providers: providers)
                }

                if expVirtualFolders {
                    VStack(alignment: .leading, spacing: 2) {
                        if virtTree.isEmpty {
                            sidebarEmptyPlaceholder(
                                folderFilterText.isEmpty
                                    ? TroveL10n.t("sidebar.vcols.empty", fallback: "暂无虚拟合集（可自由多归类，不改磁盘目录）")
                                    : TroveL10n.t("sidebar.vcols.empty_filter", fallback: "无匹配虚拟合集")
                            )
                        } else {
                            let virtIds = virtTree.map(\.id)
                            let pinnedSet = Set(pinnedFolderIds)
                            ForEach(Array(virtTree.enumerated()), id: \.element.id) { idx, node in
                                FolderTreeRow(
                                    node: node,
                                    depth: 0,
                                    parentId: nil,
                                    siblingIds: virtIds,
                                    siblingIndex: idx,
                                    appState: appState,
                                    pinnedFolderIds: pinnedSet,
                                    forceExpand: isFilteringFolders,
                                    onTogglePin: { togglePinFolder($0) },
                                    onRequestMoveFolder: { n, pid in
                                        movingFolderRequest = MoveFolderRequest(node: n, parentId: pid)
                                    }
                                )
                            }
                        }
                    }
                    .transition(.opacity)
                }
            }
        } else {
            let visibleFolders = Self.pruneFolders(appState.folderTree, excluding: vaultRootIds)
            let filteredFolders = Self.filterFolderTree(visibleFolders, query: folderFilterText)
            let visibleCount = Self.countNodes(visibleFolders)
            VStack(alignment: .leading, spacing: 2) {
                TroveGlassSectionHeader(
                    TroveL10n.t("sidebar.section.folders", fallback: "文件夹"),
                    count: visibleCount,
                    isExpanded: $expFolders,
                    animationsEnabled: animationsEnabled
                ) {
                    TroveGlassIconButton(
                        systemImage: "plus",
                        size: TroveGlassTokens.sidebarActionSlot,
                        iconSize: 11,
                        iconWeight: .semibold,
                        isDisabled: !appState.isWritable
                    ) {
                        appState.newFolderParentId = nil
                        appState.newFolderNameDraft = ""
                        appState.showNewFolderSheet = true
                    }
                    .help(appState.isWritable ? TroveL10n.t("sheet.new_folder.title", fallback: "新建文件夹") : appState.readOnlyReasonMessage)
                    .accessibilityLabel(TroveL10n.t("sheet.new_folder.title", fallback: "新建文件夹"))
                }
                .padding(.horizontal, 4)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isRootFolderDropTargeted && appState.isWritable ? Color.accentColor.opacity(0.18) : Color.clear)
                )
                .onDrop(of: [Self.folderIdDropType], isTargeted: $isRootFolderDropTargeted) { providers in
                    handleDropFolderToRoot(providers: providers)
                }

                if expFolders {
                    VStack(alignment: .leading, spacing: 2) {
                        if filteredFolders.isEmpty {
                            sidebarEmptyPlaceholder(
                                folderFilterText.isEmpty
                                    ? TroveL10n.t("sidebar.folders.empty", fallback: "暂无文件夹")
                                    : TroveL10n.t("sidebar.folders.empty_filter", fallback: "无匹配文件夹")
                            )
                        } else {
                            let rootIds = filteredFolders.map(\.id)
                            let pinnedSet = Set(pinnedFolderIds)
                            ForEach(Array(filteredFolders.enumerated()), id: \.element.id) { idx, node in
                                FolderTreeRow(
                                    node: node,
                                    depth: 0,
                                    parentId: nil,
                                    siblingIds: rootIds,
                                    siblingIndex: idx,
                                    appState: appState,
                                    pinnedFolderIds: pinnedSet,
                                    forceExpand: isFilteringFolders,
                                    onTogglePin: { togglePinFolder($0) },
                                    onRequestMoveFolder: { n, pid in
                                        movingFolderRequest = MoveFolderRequest(node: n, parentId: pid)
                                    }
                                )
                            }
                        }
                    }
                    .transition(.opacity)
                }
            }
        }
    }

    private var privateVaultSection: some View {
        let vaultKey = appState.currentVaultLibraryKey
        let vaultRootIds = appState.privacyVault.vaultFolderIds(forLibraryKey: vaultKey)
        let isUnlocked = appState.privacyVault.isVaultUnlocked(forLibraryKey: vaultKey)
        let vaultNodes = Self.collectVaultRootNodes(from: appState.folderTree, vaultRootIds: vaultRootIds)
        let isFilteringFolders = !folderFilterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let displayedVaultNodes = isUnlocked ? Self.filterFolderTree(vaultNodes, query: folderFilterText) : []

        return SidebarPrivateVaultSectionView(
            appState: appState,
            vaultKey: vaultKey,
            vaultRootCount: vaultRootIds.count,
            isUnlocked: isUnlocked,
            isFilteringFolders: isFilteringFolders,
            displayedVaultNodes: displayedVaultNodes,
            pinnedFolderIds: Set(pinnedFolderIds),
            animationsEnabled: animationsEnabled,
            isExpanded: $expPrivateVault,
            onTogglePin: { togglePinFolder($0) },
            onRequestMoveFolder: { n, pid in
                movingFolderRequest = MoveFolderRequest(node: n, parentId: pid)
            }
        )
    }

    private static func pruneFolders(_ nodes: [FolderTreeNode], excluding excludedIds: Set<String>) -> [FolderTreeNode] {
        guard !excludedIds.isEmpty else { return nodes }
        var out: [FolderTreeNode] = []
        out.reserveCapacity(nodes.count)
        for node in nodes {
            if excludedIds.contains(node.id) { continue }
            let keptChildren = pruneFolders(node.children, excluding: excludedIds)
            out.append(node.withChildren(keptChildren))
        }
        return out
    }

    private static func collectVaultRootNodes(
        from nodes: [FolderTreeNode],
        vaultRootIds: Set<String>
    ) -> [FolderTreeNode] {
        guard !vaultRootIds.isEmpty else { return [] }
        var found: [FolderTreeNode] = []
        func walk(_ list: [FolderTreeNode]) {
            for node in list {
                if vaultRootIds.contains(node.id) {
                    found.append(node)
                } else {
                    walk(node.children)
                }
            }
        }
        walk(nodes)
        return found
    }

    private var visibleDomainStats: [DomainStat] {
        appState.domainCounts.filter { $0.count > 0 }
    }

    private var domainsSection: some View {
        let nonEmptyDomains = visibleDomainStats
        return VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                TroveL10n.t("sidebar.section.domains", fallback: "资产域"),
                count: nonEmptyDomains.isEmpty ? nil : nonEmptyDomains.count,
                isExpanded: $expDomains,
                animationsEnabled: animationsEnabled
            ) {
                Menu {
                    ForEach(VirtualPayloadKind.creatableKinds) { kind in
                        Button {
                            appState.showCreateVirtualSheetKind = kind
                        } label: {
                            Label(kind.displayName, systemImage: kind.sfSymbol)
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(appState.isWritable ? Color.secondary : Color.secondary.opacity(0.4))
                        .frame(width: TroveGlassTokens.sidebarActionSlot, height: TroveGlassTokens.sidebarActionSlot)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: TroveGlassTokens.sidebarActionSlot, height: TroveGlassTokens.sidebarActionSlot)
                .fixedSize()
                .disabled(!appState.isWritable)
                .help(
                    appState.isWritable
                        ? TroveL10n.t("virtual.new.tooltip", fallback: "新建轻量内联资产（Prompt / 色板 / 曲线 / 代码 / 书签）")
                        : appState.readOnlyReasonMessage
                )
                .accessibilityLabel(TroveL10n.t("virtual.new.title", fallback: "新建轻量资产"))
            }
            .padding(.horizontal, 4)

            if expDomains {
                VStack(alignment: .leading, spacing: 2) {
                    if nonEmptyDomains.isEmpty {
                        sidebarEmptyPlaceholder(TroveL10n.t("sidebar.domains.empty", fallback: "暂无已分类资产域，点右上角 + 可新建轻量资产"))
                    } else {
                        ForEach(nonEmptyDomains) { stat in
                            sidebarRow(
                                stat.label,
                                icon: stat.sfSymbol,
                                count: stat.count,
                                iconTint: stat.domain.accentColor,
                                tag: .domain(stat.domain)
                            )
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }

    private static func formatIconTint(for key: String) -> Color {
        switch key {
        case "image": return .accentColor
        case "raw": return .orange
        case "design": return .pink
        case "video": return .purple
        case "audio": return .teal
        case "doc": return .red
        case "font": return .indigo
        case "3d": return .cyan
        default: return .secondary
        }
    }

    private var formatsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                TroveL10n.t("sidebar.section.formats", fallback: "媒体类型"),
                count: appState.formatCounts.count,
                isExpanded: $expFormats,
                animationsEnabled: animationsEnabled
            )
            .padding(.horizontal, 4)

            if expFormats {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(appState.formatCounts) { fmt in
                        sidebarRow(
                            fmt.label,
                            icon: TroveFormat.sfSymbol(forFormatKey: fmt.key),
                            count: fmt.count,
                            iconTint: Self.formatIconTint(for: fmt.key),
                            tag: .format(fmt.key)
                        )
                    }
                }
                .transition(.opacity)
            }
        }
    }

    private var tagGroupsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                TroveL10n.t("sidebar.section.tag_groups", fallback: "标签组"),
                count: appState.tagGroups.count,
                isExpanded: $expTagGroups,
                animationsEnabled: animationsEnabled
            ) {
                TroveGlassIconButton(
                    systemImage: "slider.horizontal.3",
                    size: TroveGlassTokens.sidebarActionSlot,
                    iconSize: 11,
                    iconWeight: .medium
                ) {
                    appState.openBatchSheet(.tagManager)
                }
                .help(TroveL10n.t("sidebar.tag_groups.manage_help", fallback: "管理标签与标签组…"))
                .accessibilityLabel(TroveL10n.t("sidebar.tag_groups.manage_a11y", fallback: "管理标签与标签组"))
            }
            .padding(.horizontal, 4)

            if expTagGroups {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(appState.tagGroups) { grp in
                        SidebarTagGroupRow(group: grp, appState: appState)
                    }
                }
                .transition(.opacity)
            }
        }
    }

    private var tagsSection: some View {
        VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                TroveL10n.t("sidebar.section.tags", fallback: "标签"),
                count: appState.tags.count,
                isExpanded: $expTags,
                animationsEnabled: animationsEnabled
            ) {
                TroveGlassIconButton(
                    systemImage: "slider.horizontal.3",
                    size: TroveGlassTokens.sidebarActionSlot,
                    iconSize: 11,
                    iconWeight: .medium
                ) {
                    appState.openBatchSheet(.tagManager)
                }
                .help(TroveL10n.f("sidebar.tags.open_manager_help", fallback: "打开%@", TroveL10n.termTagManager))
                .accessibilityLabel(TroveL10n.termTagManager)
            }
            .padding(.horizontal, 4)

            if expTags {
                let tagQuery = tagFilterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let filteredTags = tagQuery.isEmpty
                    ? Array(appState.tags.prefix(32))
                    : Array(appState.tags.filter { $0.name.lowercased().contains(tagQuery) }.prefix(64))

                VStack(alignment: .leading, spacing: 2) {
                    if appState.tags.count > 32 {
                        TroveGlassTextField(
                            placeholder: TroveL10n.t("sidebar.filter_tags.placeholder", fallback: "快速过滤标签…"),
                            text: $tagFilterText,
                            leadingIcon: "magnifyingglass",
                            font: .caption,
                            showsClearButton: true,
                            cornerRadius: TroveGlassTokens.controlRadius,
                            paddingH: 8,
                            paddingV: 4,
                            accessibilityLabelText: TroveL10n.t("sidebar.filter_tags.a11y", fallback: "过滤侧边栏标签")
                        )
                        .padding(.horizontal, 2)
                        .padding(.bottom, 3)
                    }

                    if filteredTags.isEmpty && !tagQuery.isEmpty {
                        sidebarEmptyPlaceholder(TroveL10n.t("sidebar.tags.empty_filter", fallback: "无匹配标签"))
                    } else {
                        ForEach(filteredTags) { t in
                            SidebarItemDropTargetRow(
                                title: t.name,
                                icon: "number",
                                count: t.count,
                                iconTint: .teal,
                                scope: .tag(t.name),
                                appState: appState,
                                animationsEnabled: animationsEnabled,
                                onSelect: { selectScope(.tag(t.name)) },
                                onDropItemIds: { ids in
                                    appState.appendTags([t.name], toItemIds: ids)
                                }
                            )
                            .contextMenu {
                                tagContextMenu(tagName: t.name)
                            }
                        }
                    }

                    SidebarActionLinkRow(
                        icon: "tag.fill",
                        title: appState.tags.count > 32
                            ? TroveL10n.f("sidebar.tags.manage_all", fallback: "管理全部 %d 个标签…", appState.tags.count)
                            : "\(TroveL10n.termTagManager)…",
                        animationsEnabled: animationsEnabled
                    ) {
                        appState.openBatchSheet(.tagManager)
                    }
                }
                .transition(.opacity)
            }
        }
    }

    // MARK: - Shared Row Helpers

    private func sidebarEmptyPlaceholder(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.tertiary)
            .lineLimit(2)
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
    }

    @ViewBuilder
    private func sidebarRow(
        _ title: String,
        icon: String,
        count: Int?,
        iconTint: Color? = nil,
        tag: SidebarScope
    ) -> some View {
        SidebarItemRow(
            title: title,
            icon: icon,
            count: count,
            iconTint: iconTint,
            isSelected: appState.scope == tag,
            animationsEnabled: animationsEnabled
        ) {
            selectScope(tag)
        }
    }

    @ViewBuilder
    private func tagContextMenu(tagName: String) -> some View {
        let isExcluded = appState.filters.excludedTags.contains(tagName)
        let isPinned = pinnedTagNames.contains(tagName)
        Button(TroveL10n.t("sidebar.tag.filter", fallback: "按此标签筛选")) {
            appState.setScope(.tag(tagName))
        }
        Button(
            isExcluded
                ? TroveL10n.t("sidebar.tag.unexclude", fallback: "取消排除此标签")
                : TroveL10n.t("sidebar.tag.exclude", fallback: "排除此标签")
        ) {
            if isExcluded {
                appState.filters.excludedTags.removeAll { $0 == tagName }
            } else {
                appState.filters.excludedTags.append(tagName)
                appState.showFilterBar = true
            }
            appState.runQueryAndLayout()
        }
        Button(
            isPinned
                ? TroveL10n.t("sidebar.action.unpin", fallback: "取消置顶")
                : TroveL10n.t("sidebar.action.pin", fallback: "置顶到收藏")
        ) {
            togglePinTag(tagName)
        }
        Divider()
        Button(TroveL10n.t("sidebar.tag.rename", fallback: "重命名标签…")) {
            renamingTagName = tagName
            renamingTagDraft = tagName
        }
        .disabled(!appState.isWritable)
        if !appState.tagGroups.isEmpty {
            Menu(TroveL10n.t("sidebar.tag.add_to_group", fallback: "加入标签组")) {
                ForEach(appState.tagGroups) { grp in
                    Button(grp.name) {
                        var nextTags = grp.tags
                        if !nextTags.contains(tagName) {
                            nextTags.append(tagName)
                            Task { @MainActor in
                                _ = await appState.updateTagGroup(
                                    id: grp.id,
                                    name: grp.name,
                                    color: grp.color,
                                    tags: nextTags
                                )
                            }
                        }
                    }
                }
            }
            .disabled(!appState.isWritable)
        }
        Divider()
        Button(TroveL10n.t("sidebar.tag.delete", fallback: "删除标签…"), role: .destructive) {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = TroveL10n.f("sidebar.tag.delete_title", fallback: "确认从全部素材移除标签「#%@」？", tagName)
            alert.informativeText = TroveL10n.t("sidebar.tag.delete_body", fallback: "此操作将从所有带有该标签的素材中移除它（可用 ⌘Z 撤销）。")
            alert.addButton(withTitle: TroveL10n.t("action.delete", fallback: "删除"))
            alert.addButton(withTitle: TroveL10n.t("common.cancel", fallback: "取消"))
            if alert.runModal() == .alertFirstButtonReturn {
                Task { @MainActor in
                    _ = await appState.deleteGlobalTag(tagName)
                }
            }
        }
        .disabled(!appState.isWritable)
    }

    private func confirmDeleteSmartFolder(_ sf: SmartFolderItem) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = TroveL10n.f("sidebar.smart.delete_title", fallback: "确认删除智能文件夹「%@」？", sf.name)
        alert.informativeText = TroveL10n.t("sidebar.smart.delete_body", fallback: "仅删除该智能文件夹规则本身，不会删除任何素材文件（可用 ⌘Z 撤销）。")
        alert.addButton(withTitle: TroveL10n.t("action.delete", fallback: "删除"))
        alert.addButton(withTitle: TroveL10n.t("common.cancel", fallback: "取消"))
        if alert.runModal() == .alertFirstButtonReturn {
            Task { @MainActor in
                _ = await appState.deleteSmartFolder(id: sf.id)
            }
        }
    }

    private func handleDropFolderToRoot(providers: [NSItemProvider]) -> Bool {
        guard appState.isWritable else { return false }
        let typeId = Self.folderIdDropType.identifier
        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(typeId) }) else {
            return false
        }
        provider.loadDataRepresentation(forTypeIdentifier: typeId) { data, _ in
            guard let data, let draggedId = String(data: data, encoding: .utf8), !draggedId.isEmpty else { return }
            Task { @MainActor in
                _ = await appState.moveFolder(id: draggedId, newParentId: nil)
            }
        }
        return true
    }
}

// MARK: - Unified Liquid Glass Sidebar Row Primitives

private struct SidebarRowContainer<Content: View>: View {
    let isSelected: Bool
    var isDropTargeted: Bool = false
    var leadingPadding: CGFloat = 8
    var animationsEnabled: Bool = true
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)

        Button(action: action) {
            content()
                .padding(.leading, leadingPadding)
                .padding(.trailing, 8)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: TroveGlassTokens.sidebarRowHeight, alignment: .leading)
                .background(fillColor, in: shape)
                .overlay(
                    shape
                        .strokeBorder(borderColor, lineWidth: isDropTargeted ? 1.0 : 0.6)
                        .allowsHitTesting(false)
                )
                .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
    }

    private var fillColor: Color {
        if isDropTargeted { return Color.accentColor.opacity(0.22) }
        if isSelected { return TroveGlassTokens.rowSelectedFill }
        if isHovered { return TroveGlassTokens.rowHoverFill }
        return .clear
    }

    private var borderColor: Color {
        if isDropTargeted { return Color.accentColor.opacity(0.55) }
        return .clear
    }
}

private struct SidebarItemRow: View {
    let title: String
    let icon: String
    let count: Int?
    var iconTint: Color? = nil
    let isSelected: Bool
    var isDropTargeted: Bool = false
    var leadingPadding: CGFloat = 8
    var animationsEnabled: Bool = true
    let action: () -> Void

    var body: some View {
        SidebarRowContainer(
            isSelected: isSelected,
            isDropTargeted: isDropTargeted,
            leadingPadding: leadingPadding,
            animationsEnabled: animationsEnabled,
            action: action
        ) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(iconTint ?? (isSelected ? Color.accentColor : Color.secondary))
                    .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                Text(title)
                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.92))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                if let count {
                    Text("\(count)")
                        .font(.system(size: 11, weight: isSelected ? .medium : .regular).monospacedDigit())
                        .foregroundStyle(isSelected ? Color.primary.opacity(0.75) : Color.secondary.opacity(0.80))
                        .fixedSize()
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(count.map { TroveL10n.f("sidebar.row.count_a11y", fallback: "%@，共 %d 项", title, $0) } ?? title)
    }
}

private struct SidebarActionLinkRow: View {
    let icon: String
    let title: String
    let animationsEnabled: Bool
    let action: () -> Void

    @ViewState private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                    .symbolRenderingMode(.hierarchical)
                    .frame(width: TroveGlassTokens.sidebarIconSlot, height: 16)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 8)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 26, alignment: .leading)
            .background(isHovered ? TroveGlassTokens.rowHoverFill : Color.clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
    }
}

// MARK: - Tag Group Tree Row (Fixed Leading Chevron Slot)

private struct SidebarTagGroupRow: View {
    let group: TagGroupItem
    @ObservedObject var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var isExpanded = false
    @ViewState private var isHovered = false

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    var body: some View {
        let groupColor = TroveFormat.colorFromName(group.color) ?? Color.accentColor
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)

        VStack(alignment: .leading, spacing: 2) {
            Button {
                troveWithAnimation(
                    enabled: animationsEnabled,
                    reduceMotion: reduceMotion,
                    TroveMotion.disclosure
                ) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(isHovered ? HierarchicalShapeStyle.secondary : HierarchicalShapeStyle.tertiary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: TroveGlassTokens.sidebarChevronSlot, height: 16)

                    Circle()
                        .fill(groupColor)
                        .frame(width: 7, height: 7)
                        .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                    Text(group.name)
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(Color.primary.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    Text("\(group.tags.count)")
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Color.secondary.opacity(0.80))
                        .fixedSize()
                }
                .padding(.horizontal, 6)
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: TroveGlassTokens.sidebarRowHeight, alignment: .leading)
                .background(isHovered ? TroveGlassTokens.rowHoverFill : Color.clear, in: shape)
                .contentShape(shape)
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .troveNoFocusRing()
            .onHover { hovering in
                isHovered = hovering
            }
            .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
            .contextMenu {
                Button(TroveL10n.t("sidebar.tag_group.edit", fallback: "编辑标签组…")) {
                    appState.openBatchSheet(.tagManager)
                }
            }

            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    if group.tags.isEmpty {
                        Text(TroveL10n.t("sidebar.tag_group.empty", fallback: "分组内暂无标签"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .padding(.leading, 30)
                            .padding(.vertical, 3)
                    } else {
                        ForEach(group.tags, id: \.self) { tagName in
                            SidebarItemDropTargetRow(
                                title: tagName,
                                icon: "number",
                                count: appState.summary.tagCountByLower[tagName.lowercased()],
                                iconTint: TroveFormat.colorFromName(group.color) ?? Color.teal,
                                scope: .tag(tagName),
                                leadingPadding: 24,
                                appState: appState,
                                animationsEnabled: animationsEnabled,
                                onSelect: { appState.setScope(.tag(tagName)) },
                                onDropItemIds: { ids in
                                    appState.appendTags([tagName], toItemIds: ids)
                                }
                            )
                            .contextMenu {
                                let isEx = appState.filters.excludedTags.contains(tagName)
                                Button(TroveL10n.t("sidebar.tag.filter", fallback: "按此标签筛选")) { appState.setScope(.tag(tagName)) }
                                Button(
                                    isEx
                                        ? TroveL10n.t("sidebar.tag.unexclude", fallback: "取消排除此标签")
                                        : TroveL10n.t("sidebar.tag.exclude", fallback: "排除此标签")
                                ) {
                                    if isEx {
                                        appState.filters.excludedTags.removeAll { $0 == tagName }
                                    } else {
                                        appState.filters.excludedTags.append(tagName)
                                        appState.showFilterBar = true
                                    }
                                    appState.runQueryAndLayout()
                                }
                                Divider()
                                Button(TroveL10n.t("sidebar.tag.edit_in_manager", fallback: "在标签管理中编辑…")) {
                                    appState.openBatchSheet(.tagManager)
                                }
                            }
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }
}

// MARK: - Recursive Folder Tree Row (Fixed Leading Chevron Slot & Zero Hover Shift)

private struct FolderTreeRow: View {
    let node: FolderTreeNode
    let depth: Int
    let parentId: String?
    let siblingIds: [String]
    let siblingIndex: Int
    @ObservedObject var appState: AppState
    var pinnedFolderIds: Set<String> = []
    var forceExpand: Bool = false
    var onTogglePin: ((String) -> Void)? = nil
    var onRequestMoveFolder: ((FolderTreeNode, String?) -> Void)? = nil

    private var isPinned: Bool {
        pinnedFolderIds.contains(node.id)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var isExpanded = false
    @ViewState private var didLoadExpandState = false
    @ViewState private var isHovered = false
    @ViewState private var isChevronHovered = false
    @ViewState private var isDropTargeted = false
    @ViewState private var showBlueprintPopover = false
    @ViewState private var bpTagsDraft = ""
    @ViewState private var bpStar = 0
    @ViewState private var bpTriage: TriageFlag = .none

    private static let itemIdType = UTType(exportedAs: "com.trove.item-id", conformingTo: .utf8PlainText)
    private static let folderIdType = UTType(exportedAs: "com.trove.folder-id", conformingTo: .utf8PlainText)
    private static let folderColorChoices: [(key: String, fallback: String, hex: String)] = [
        ("sidebar.color.red", "红色", "#FF3B30"),
        ("sidebar.color.orange", "橙色", "#FF9500"),
        ("sidebar.color.yellow", "黄色", "#FFCC00"),
        ("sidebar.color.green", "绿色", "#34C759"),
        ("sidebar.color.cyan", "青色", "#32ADE6"),
        ("sidebar.color.blue", "蓝色", "#007AFF"),
        ("sidebar.color.purple", "紫色", "#AF52DE"),
        ("sidebar.color.pink", "粉色", "#FF2D55"),
    ]

    private var expandDefaultsKey: String {
        "trove.v08.sb.fexp.\(node.id)"
    }

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    private var isSelected: Bool {
        appState.scope == .folder(node.id)
    }

    private var hasChildren: Bool {
        !node.children.isEmpty
    }

    private var effectiveExpanded: Bool {
        forceExpand || isExpanded
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            draggableRowLabel

            if hasChildren && effectiveExpanded {
                let childIds = node.children.map(\.id)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(node.children.enumerated()), id: \.element.id) { idx, child in
                        FolderTreeRow(
                            node: child,
                            depth: depth + 1,
                            parentId: node.id,
                            siblingIds: childIds,
                            siblingIndex: idx,
                            appState: appState,
                            pinnedFolderIds: pinnedFolderIds,
                            forceExpand: forceExpand,
                            onTogglePin: onTogglePin,
                            onRequestMoveFolder: onRequestMoveFolder
                        )
                    }
                }
                .transition(.opacity)
            }
        }
        .onAppear {
            if !didLoadExpandState {
                didLoadExpandState = true
                if hasChildren {
                    isExpanded = UserDefaults.standard.bool(forKey: expandDefaultsKey)
                }
            }
        }
        .troveOnChange(of: isExpanded) { _, next in
            if appState.shouldPersistUserPreferences {
                UserDefaults.standard.set(next, forKey: expandDefaultsKey)
            }
        }
    }

    @ViewBuilder
    private var draggableRowLabel: some View {
        if !node.isPhysicalFS && appState.isWritable {
            rowLabel
                .onDrag {
                    let provider = NSItemProvider()
                    let idData = Data(node.id.utf8)
                    provider.registerDataRepresentation(
                        forTypeIdentifier: Self.folderIdType.identifier,
                        visibility: .ownProcess
                    ) { completion in
                        completion(idData, nil)
                        return nil
                    }
                    return provider
                }
        } else {
            rowLabel
        }
    }

    private static func findNode(id: String, in nodes: [FolderTreeNode]) -> FolderTreeNode? {
        for n in nodes {
            if n.id == id { return n }
            if let hit = findNode(id: id, in: n.children) { return hit }
        }
        return nil
    }

    private static func collectSubtreeIds(_ node: FolderTreeNode, into set: inout Set<String>) {
        set.insert(node.id)
        for c in node.children {
            collectSubtreeIds(c, into: &set)
        }
    }

    private func moveSibling(delta: Int) {
        let nextIdx = siblingIndex + delta
        guard nextIdx >= 0, nextIdx < siblingIds.count else { return }
        var reordered = siblingIds
        reordered.swapAt(siblingIndex, nextIdx)
        Task { @MainActor in
            _ = await appState.reorderFolders(parentId: parentId, orderedIds: reordered)
        }
    }

    private var rowLabel: some View {
        let ownPrivacy = appState.folderPrivacyState(for: node.id)
        let effPrivacy = appState.effectiveFolderPrivacy(for: node.id)
        let supportsPrivacy = appState.libraryKind != .eagleLegacy
        let iconName = node.isPhysicalFS ? "folder" : "folder.fill"
        let resolvedColorHex = appState.effectiveFolderColor(folderId: node.id, fallback: node.iconColor)
        let customColor = TroveFormat.colorFromName(resolvedColorHex)
        let iconColor: Color = customColor ?? (node.isPhysicalFS ? Color.teal : Color.accentColor)
        let effectiveDropTargeted = isDropTargeted && appState.isWritable
        let isOptionReorderDrop = effectiveDropTargeted && !node.isPhysicalFS && NSEvent.modifierFlags.contains(.option)
        let indent = CGFloat(min(depth, 5)) * 12.0
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)

        let bgColor: Color = {
            if effectiveDropTargeted && !isOptionReorderDrop { return Color.accentColor.opacity(0.22) }
            if isSelected { return TroveGlassTokens.rowSelectedFill }
            if isHovered { return TroveGlassTokens.rowHoverFill }
            return .clear
        }()
        let borderColor: Color = {
            if effectiveDropTargeted && !isOptionReorderDrop { return Color.accentColor.opacity(0.55) }
            return .clear
        }()

        return HStack(spacing: 4) {
            // Fixed 14pt leading tree disclosure slot so parent & leaf folder icons align identically.
            ZStack {
                if hasChildren {
                    Button {
                        troveWithAnimation(
                            enabled: animationsEnabled,
                            reduceMotion: reduceMotion,
                            TroveMotion.disclosure
                        ) {
                            isExpanded.toggle()
                        }
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(isChevronHovered || isHovered ? HierarchicalShapeStyle.secondary : HierarchicalShapeStyle.tertiary)
                            .rotationEffect(.degrees(effectiveExpanded ? 90 : 0))
                            .frame(width: TroveGlassTokens.sidebarChevronSlot, height: 20)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .troveNoFocusRing()
                    .onHover { isChevronHovered = $0 }
                    .accessibilityLabel(
                        effectiveExpanded
                            ? TroveL10n.f("sidebar.folder.collapse_a11y", fallback: "收起 %@", node.name)
                            : TroveL10n.f("sidebar.folder.expand_a11y", fallback: "展开 %@", node.name)
                    )
                }
            }
            .frame(width: TroveGlassTokens.sidebarChevronSlot, height: 20)

            Button {
                if appState.scope != .folder(node.id) {
                    appState.setScope(.folder(node.id))
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: iconName)
                        .font(.system(size: 13, weight: .medium))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(iconColor)
                        .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                    Text(node.name)
                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                        .foregroundStyle(isSelected ? Color.primary : Color.primary.opacity(0.92))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                    if appState.privacyVault.vaultFolderIds(forLibraryKey: appState.currentVaultLibraryKey).contains(node.id) {
                        Image(systemName: "lock.shield.fill")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.orange.opacity(0.92))
                            .frame(width: 14, height: 14)
                            .help(TroveL10n.t("privacy.vault.badge_hint", fallback: "私密空间文件夹（锁定时自动隐藏）"))
                    } else if supportsPrivacy && effPrivacy.isRestricted {
                        Image(systemName: !effPrivacy.mcpVisible ? "eye.slash" : "lock.shield")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Color.orange.opacity(0.92))
                            .frame(width: 14, height: 14)
                            .help(Self.privacyTooltip(own: ownPrivacy, effective: effPrivacy))
                    }

                    Text("\(node.count)")
                        .font(.system(size: 11, weight: isSelected ? .medium : .regular).monospacedDigit())
                        .foregroundStyle(isSelected ? Color.primary.opacity(0.75) : Color.secondary.opacity(0.80))
                        .fixedSize()
                }
                .frame(minWidth: 0, maxWidth: .infinity, minHeight: TroveGlassTokens.sidebarRowHeight, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .troveNoFocusRing()
            .accessibilityLabel(
                TroveL10n.f(
                    "sidebar.folder.row_a11y",
                    fallback: "%@ %@，共 %d 项",
                    node.isPhysicalFS
                        ? TroveL10n.t("sidebar.section.disk_folders", fallback: "磁盘目录")
                        : TroveL10n.t("sidebar.section.folders", fallback: "文件夹"),
                    node.name,
                    node.count
                )
            )
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
        .padding(.leading, 6 + indent)
        .padding(.trailing, 8)
        .frame(minWidth: 0, maxWidth: .infinity, minHeight: TroveGlassTokens.sidebarRowHeight, alignment: .leading)
        .background(bgColor, in: shape)
        .overlay(
            shape
                .strokeBorder(borderColor, lineWidth: effectiveDropTargeted && !isOptionReorderDrop ? 1.0 : 0.6)
                .allowsHitTesting(false)
        )
        .overlay(alignment: .top) {
            if isOptionReorderDrop {
                HStack(spacing: 0) {
                    Circle().fill(Color.accentColor).frame(width: 5, height: 5)
                    Rectangle().fill(Color.accentColor).frame(height: 2)
                }
                .offset(y: -2)
            }
        }
        .onHover { hovering in
            isHovered = hovering
        }
        .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            TroveL10n.f(
                "sidebar.folder.row_a11y",
                fallback: "%@ %@，共 %d 项",
                node.isPhysicalFS
                    ? TroveL10n.t("sidebar.section.disk_folders", fallback: "磁盘目录")
                    : TroveL10n.t("sidebar.section.folders", fallback: "文件夹"),
                node.name,
                node.count
            )
        )
        .contextMenu {
            if let onTogglePin {
                Button(
                    isPinned
                        ? TroveL10n.t("sidebar.action.unpin", fallback: "取消置顶")
                        : TroveL10n.t("sidebar.action.pin", fallback: "置顶到收藏")
                ) {
                    onTogglePin(node.id)
                }
            }
            Menu(TroveL10n.t("sidebar.folder.icon_color", fallback: "图标颜色")) {
                Button(TroveL10n.t("sidebar.folder.reset_color", fallback: "恢复默认颜色")) {
                    appState.setCustomFolderColor(nil, for: node.id)
                }
                Divider()
                ForEach(Self.folderColorChoices, id: \.hex) { choice in
                    Button(TroveL10n.t(choice.key, fallback: choice.fallback)) {
                        appState.setCustomFolderColor(choice.hex, for: node.id)
                    }
                }
            }
            let isInVault = appState.privacyVault.vaultFolderIds(forLibraryKey: appState.currentVaultLibraryKey).contains(node.id)
            Button {
                appState.toggleFolderInVault(node.id)
            } label: {
                Label(
                    isInVault
                        ? TroveL10n.t("privacy.vault.menu.remove", fallback: "移出私密空间")
                        : TroveL10n.t("privacy.vault.menu.add", fallback: "设为私密空间"),
                    systemImage: isInVault ? "lock.open" : "lock.shield"
                )
            }
            .disabled(!appState.isWritable)
            Divider()
            if node.isPhysicalFS {
                Button {
                    if let url = appState.physicalFolderDiskURL(for: node.id) {
                        NSWorkspace.shared.activateFileViewerSelecting([url])
                    }
                } label: {
                    Label(TroveL10n.t("action.reveal_finder", fallback: "在 Finder 中显示"), systemImage: "folder")
                }

                Button {
                    appState.triggerInPlaceRescan(forFolderId: node.id)
                } label: {
                    Label(TroveL10n.t("sidebar.folder.refresh_dir", fallback: "刷新目录"), systemImage: "arrow.clockwise")
                }
                .disabled(appState.isReconcilingInPlace)

                if supportsPrivacy {
                    Divider()
                    privacyBoundaryMenu(own: ownPrivacy, effective: effPrivacy)
                }

                if appState.isICloudLibrary {
                    Divider()
                    folderCloudStorageMenu()
                }

                Divider()
                Button(TroveL10n.t("sidebar.folder.blueprint_menu", fallback: "配置文件夹蓝图（自动标签/星级/审片）…")) {
                    let bp = appState.extendedMeta.blueprint(for: node.id)
                    bpTagsDraft = bp?.autoTags.joined(separator: ", ") ?? ""
                    bpStar = bp?.autoStar ?? 0
                    bpTriage = bp?.autoTriage ?? .none
                    showBlueprintPopover = true
                }
                .disabled(!appState.isWritable)
                .help(appState.isWritable ? TroveL10n.t("sidebar.folder.blueprint_help", fallback: "配置自动标签、星级与审片规则") : appState.readOnlyReasonMessage)
            } else {
                Button(
                    appState.isInPlaceLibrary
                        ? TroveL10n.t("sidebar.folder.new_subvcol", fallback: "新建子合集…")
                        : TroveL10n.t("sidebar.folder.new_subfolder", fallback: "新建子文件夹…")
                ) {
                    appState.newFolderParentId = node.id
                    appState.newFolderNameDraft = ""
                    appState.showNewFolderSheet = true
                }
                .disabled(!appState.isWritable)

                Button(TroveL10n.t("sidebar.folder.rename", fallback: "重命名…")) {
                    appState.renameFolderId = node.id
                    appState.renameFolderDraft = node.name
                }
                .disabled(!appState.isWritable)

                Divider()

                Menu(TroveL10n.t("sidebar.folder.arrange", fallback: "调整位置与层级")) {
                    if siblingIndex > 0 {
                        Button {
                            moveSibling(delta: -1)
                        } label: {
                            Label(TroveL10n.t("sidebar.folder.move_up", fallback: "上移一位"), systemImage: "arrow.up")
                        }
                    }
                    if siblingIndex + 1 < siblingIds.count {
                        Button {
                            moveSibling(delta: 1)
                        } label: {
                            Label(TroveL10n.t("sidebar.folder.move_down", fallback: "下移一位"), systemImage: "arrow.down")
                        }
                    }
                    if parentId != nil {
                        Divider()
                        Button {
                            Task { @MainActor in
                                _ = await appState.moveFolder(id: node.id, newParentId: nil)
                            }
                        } label: {
                            Label(TroveL10n.t("sidebar.folder.move_top", fallback: "移至顶层"), systemImage: "arrow.up.to.line")
                        }
                    }
                    if appState.summary.writableFolders.count > 1 {
                        Divider()
                        Button {
                            onRequestMoveFolder?(node, parentId)
                        } label: {
                            Label(TroveL10n.t("sidebar.folder.move_into", fallback: "移入其他文件夹"), systemImage: "folder")
                        }
                    }
                }
                .disabled(!appState.isWritable)

                Menu(TroveL10n.t("sidebar.folder.sort_order", fallback: "文件夹排序方式")) {
                    ForEach(FolderOrderByOption.allCases) { opt in
                        if opt == .global || opt == .manual {
                            Button(opt.label) {
                                Task { @MainActor in
                                    _ = await appState.setFolderOrderBy(id: node.id, orderBy: opt.rawValue, increasing: false)
                                }
                            }
                        } else {
                            Menu(opt.label) {
                                Button(TroveL10n.t("sidebar.folder.sort_desc", fallback: "降序（从高到低 / 最新优先）")) {
                                    Task { @MainActor in
                                        _ = await appState.setFolderOrderBy(id: node.id, orderBy: opt.rawValue, increasing: false)
                                    }
                                }
                                Button(TroveL10n.t("sidebar.folder.sort_asc", fallback: "升序（从低到高 / A–Z）")) {
                                    Task { @MainActor in
                                        _ = await appState.setFolderOrderBy(id: node.id, orderBy: opt.rawValue, increasing: true)
                                    }
                                }
                            }
                        }
                    }
                }
                .disabled(!appState.isWritable)

                Button(TroveL10n.t("sidebar.folder.blueprint_menu", fallback: "配置文件夹蓝图（自动标签/星级/审片）…")) {
                    let bp = appState.extendedMeta.blueprint(for: node.id)
                    bpTagsDraft = bp?.autoTags.joined(separator: ", ") ?? ""
                    bpStar = bp?.autoStar ?? 0
                    bpTriage = bp?.autoTriage ?? .none
                    showBlueprintPopover = true
                }
                .disabled(!appState.isWritable)
                .help(appState.isWritable ? TroveL10n.t("sidebar.folder.blueprint_help", fallback: "配置自动标签、星级与审片规则") : appState.readOnlyReasonMessage)

                if supportsPrivacy {
                    Divider()
                    privacyBoundaryMenu(own: ownPrivacy, effective: effPrivacy)
                }

                if appState.isICloudLibrary {
                    Divider()
                    folderCloudStorageMenu()
                }

                Divider()
                Button(
                    appState.isInPlaceLibrary
                        ? TroveL10n.t("sidebar.folder.delete_vcol", fallback: "删除虚拟合集…")
                        : TroveL10n.t("sidebar.folder.delete_folder", fallback: "删除文件夹…"),
                    role: .destructive
                ) {
                    confirmDeleteFolder()
                }
                .disabled(!appState.isWritable)
            }
        }
        .popover(isPresented: $showBlueprintPopover) {
            VStack(alignment: .leading, spacing: 11) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(TroveL10n.f("sidebar.blueprint.title", fallback: "文件夹蓝图：%@", node.name))
                        .font(.system(size: 13.5, weight: .semibold))
                        .lineLimit(1)
                    Text(TroveL10n.t("sidebar.blueprint.subtitle", fallback: "拖入或归档到此文件夹时，自动追加标签、设置星级与审片标记"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                TroveGlassDivider()

                VStack(alignment: .leading, spacing: 9) {
                    TroveGlassTextField(
                        placeholder: TroveL10n.t("sidebar.blueprint.tags_placeholder", fallback: "自动标签 (逗号分隔)"),
                        text: $bpTagsDraft,
                        leadingIcon: "tag",
                        font: .callout,
                        showsClearButton: true
                    )

                    Picker(TroveL10n.t("sidebar.blueprint.auto_rating", fallback: "自动星级"), selection: $bpStar) {
                        Text(TroveL10n.t("sidebar.blueprint.rating_unchanged", fallback: "不修改星级")).tag(0)
                        ForEach(1...5, id: \.self) { n in Text("★\(n)").tag(n) }
                    }
                    .troveNoFocusRing()

                    Picker(TroveL10n.t("sidebar.blueprint.auto_triage", fallback: "自动审片"), selection: $bpTriage) {
                        Text(TroveL10n.t("sidebar.blueprint.triage_unchanged", fallback: "不修改审片状态")).tag(TriageFlag.none)
                        Text(TroveL10n.t("sidebar.blueprint.triage_pick", fallback: "自动标记精选 (Pick)")).tag(TriageFlag.pick)
                        Text(TroveL10n.t("sidebar.blueprint.triage_reject", fallback: "自动标记淘汰 (Reject)")).tag(TriageFlag.reject)
                    }
                    .troveNoFocusRing()
                }

                TroveGlassDivider()

                HStack(spacing: 8) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("sidebar.blueprint.clear", fallback: "清除蓝图"),
                        style: .subtle,
                        isDisabled: !appState.isWritable,
                        compact: true
                    ) {
                        if appState.extendedMeta.setBlueprint(nil, for: node.id) {
                            showBlueprintPopover = false
                        } else if !appState.isWritable || appState.activeReadOnlyReason != nil {
                            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                        }
                    }
                    .help(appState.isWritable ? TroveL10n.t("sidebar.blueprint.clear_help", fallback: "清除此文件夹蓝图规则") : appState.readOnlyReasonMessage)
                    Spacer()
                    TroveGlassPillButton(
                        title: TroveL10n.t("common.save", fallback: "保存"),
                        style: .accent,
                        isDisabled: !appState.isWritable,
                        compact: true
                    ) {
                        let tags = TroveFormat.parseTags(bpTagsDraft)
                        let ok = appState.extendedMeta.setBlueprint(
                            FolderBlueprint(
                                autoTags: tags,
                                autoStar: bpStar > 0 ? bpStar : nil,
                                autoTriage: bpTriage == .none ? nil : bpTriage
                            ),
                            for: node.id
                        )
                        if ok {
                            showBlueprintPopover = false
                        } else if !appState.isWritable || appState.activeReadOnlyReason != nil {
                            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                        }
                    }
                    .help(appState.isWritable ? TroveL10n.t("sidebar.blueprint.save_help", fallback: "保存文件夹蓝图规则") : appState.readOnlyReasonMessage)
                }
            }
            .padding(14)
            .frame(width: 304)
            .troveGlassPanel(edge: .floating)
        }
        .onDrop(of: [Self.folderIdType, Self.itemIdType, .fileURL, .folder], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
    }

    private func confirmDeleteFolder() {
        var subtreeIds = Set<String>()
        Self.collectSubtreeIds(node, into: &subtreeIds)
        let descendantCount = max(0, subtreeIds.count - 1)
        let kindLabel = appState.isInPlaceLibrary
            ? TroveL10n.t("sidebar.folder.vcol_noun", fallback: "虚拟合集")
            : TroveL10n.t("sidebar.folder.folder_noun", fallback: "文件夹")
        let childLabel = appState.isInPlaceLibrary
            ? TroveL10n.t("sidebar.folder.subvcol_noun", fallback: "子合集")
            : TroveL10n.t("sidebar.folder.subfolder_noun", fallback: "子文件夹")

        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = TroveL10n.f("sidebar.folder.delete_title", fallback: "确认删除%@「%@」？", kindLabel, node.name)
        if descendantCount > 0 {
            alert.informativeText = TroveL10n.f("sidebar.folder.delete_body_children", fallback: "将同时递归删除其下 %d 个%@。此操作仅移除分类归属，不会删除素材原文件（可用 ⌘Z 撤销）。", descendantCount, childLabel)
        } else {
            alert.informativeText = TroveL10n.f("sidebar.folder.delete_body_single", fallback: "此操作将移除该%@及其可能包含的所有子级分类，不会删除素材原文件（可用 ⌘Z 撤销）。", kindLabel)
        }
        alert.addButton(withTitle: TroveL10n.t("action.delete", fallback: "删除"))
        alert.addButton(withTitle: TroveL10n.t("common.cancel", fallback: "取消"))
        if alert.runModal() == .alertFirstButtonReturn {
            if case .folder(let curId) = appState.scope, subtreeIds.contains(curId) {
                appState.setScope(.all)
            }
            appState.deleteFolder(id: node.id)
        }
    }

    @ViewBuilder
    private func folderCloudStorageMenu() -> some View {
        Menu {
            Button {
                guard let lib = appState.libHandle else { return }
                let folderId = node.id
                let targetAppState = appState
                Task { @MainActor in
                    let ids = await Task.detached(priority: .userInitiated) {
                        Self.collectFolderItemIds(lib: lib, folderId: folderId)
                    }.value
                    guard !ids.isEmpty, targetAppState.libHandle === lib else { return }
                    _ = await targetAppState.hydrateItems(ids: ids)
                }
            } label: {
                Label(TroveL10n.t("sidebar.cloud.keep_all_local", fallback: "全部下载到本地（保留副本）"), systemImage: "icloud.and.arrow.down")
            }

            Button {
                guard let lib = appState.libHandle else { return }
                let folderId = node.id
                let targetAppState = appState
                Task { @MainActor in
                    let ids = await Task.detached(priority: .userInitiated) {
                        Self.collectFolderItemIds(lib: lib, folderId: folderId)
                    }.value
                    guard !ids.isEmpty, targetAppState.libHandle === lib else { return }
                    _ = await targetAppState.evictItems(ids: ids)
                }
            } label: {
                Label(TroveL10n.t("icloud.action.remove_download", fallback: "移除本地下载（释放空间）"), systemImage: "icloud.slash")
            }
        } label: {
            Label(TroveL10n.t("sidebar.cloud.storage_menu", fallback: "iCloud 存储"), systemImage: "icloud")
        }
    }

    private nonisolated static func collectFolderItemIds(lib: TroveLibraryHandle, folderId: String) -> [String] {
        guard let qh = lib.runQueryV2(folder: folderId) else { return [] }
        let total = qh.total
        guard total > 0 else { return [] }
        var out: [String] = []
        out.reserveCapacity(total)
        for pos in 0..<total {
            if let idx = qh.itemIdx(at: pos), let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                out.append(iid)
            }
        }
        return out
    }

    @ViewBuilder
    private func privacyBoundaryMenu(own: FolderPrivacyState, effective: FolderPrivacyState) -> some View {
        Menu {
            Button {
                appState.setFolderPrivacy(
                    folderId: node.id,
                    aiIndexingAllowed: !own.aiIndexingAllowed,
                    mcpVisible: own.mcpVisible
                )
            } label: {
                let inheritedBlock = !effective.aiIndexingAllowed && own.aiIndexingAllowed
                Label(
                    inheritedBlock
                        ? TroveL10n.t("sidebar.privacy.ai_inherited_off", fallback: "允许 AI 索引（父目录已禁用）")
                        : TroveL10n.t("sidebar.privacy.ai_allow", fallback: "允许 AI 索引"),
                    systemImage: effective.aiIndexingAllowed ? "checkmark" : "nosign"
                )
            }
            .disabled(!appState.isWritable)

            Button {
                appState.setFolderPrivacy(
                    folderId: node.id,
                    aiIndexingAllowed: own.aiIndexingAllowed,
                    mcpVisible: !own.mcpVisible
                )
            } label: {
                let inheritedHide = !effective.mcpVisible && own.mcpVisible
                Label(
                    inheritedHide
                        ? TroveL10n.t("sidebar.privacy.mcp_inherited_off", fallback: "对 MCP Agent 可见（父目录已隐藏）")
                        : TroveL10n.t("sidebar.privacy.mcp_visible", fallback: "对 MCP Agent 可见"),
                    systemImage: effective.mcpVisible ? "checkmark" : "eye.slash"
                )
            }
            .disabled(!appState.isWritable)
        } label: {
            Label(TroveL10n.t("sidebar.privacy.menu", fallback: "隐私边界"), systemImage: effective.isRestricted ? "lock.shield.fill" : "lock.shield")
        }
    }

    private static func privacyTooltip(own: FolderPrivacyState, effective: FolderPrivacyState) -> String {
        var parts: [String] = []
        if !effective.aiIndexingAllowed {
            parts.append(
                own.aiIndexingAllowed
                    ? TroveL10n.t("sidebar.privacy.tip_ai_inherited", fallback: "禁止 AI 索引（继承自父目录）")
                    : TroveL10n.t("sidebar.privacy.tip_ai_off", fallback: "禁止 AI 索引")
            )
        }
        if !effective.mcpVisible {
            parts.append(
                own.mcpVisible
                    ? TroveL10n.t("sidebar.privacy.tip_mcp_inherited", fallback: "对 MCP Agent 隐藏（继承自父目录）")
                    : TroveL10n.t("sidebar.privacy.tip_mcp_off", fallback: "对 MCP Agent 隐藏")
            )
        }
        return parts.joined(separator: " · ")
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let folderProviders = providers.filter { $0.hasItemConformingToTypeIdentifier(Self.folderIdType.identifier) }
        let itemProviders = providers.filter { $0.hasItemConformingToTypeIdentifier("com.trove.item-id") }
        let fileProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || $0.hasItemConformingToTypeIdentifier(UTType.folder.identifier)
        }

        if let folderProvider = folderProviders.first {
            if node.isPhysicalFS {
                appState.showToast(TroveL10n.t("sidebar.drop.err_physical_folder", fallback: "不能将文件夹移入只读磁盘物理目录"))
                return false
            }
            guard appState.isWritable else { return false }
            let targetNodeId = node.id
            let targetParentId = parentId
            let siblingsSnapshot = siblingIds
            let targetSiblingIndex = siblingIndex
            let optionPressed = NSEvent.modifierFlags.contains(.option)
            folderProvider.loadDataRepresentation(forTypeIdentifier: Self.folderIdType.identifier) { data, _ in
                guard let data, let draggedId = String(data: data, encoding: .utf8), !draggedId.isEmpty else { return }
                Task { @MainActor in
                    guard draggedId != targetNodeId else { return }
                    if let draggedNode = Self.findNode(id: draggedId, in: appState.folderTree) {
                        var subtree = Set<String>()
                        Self.collectSubtreeIds(draggedNode, into: &subtree)
                        if subtree.contains(targetNodeId) {
                            appState.showToast(TroveL10n.t("sidebar.drop.err_self_child", fallback: "不能将文件夹移入其子文件夹中"))
                            return
                        }
                    }
                    if optionPressed,
                       let fromIdx = siblingsSnapshot.firstIndex(of: draggedId)
                    {
                        var reordered = siblingsSnapshot
                        reordered.remove(at: fromIdx)
                        let insertIdx = min(reordered.count, targetSiblingIndex)
                        reordered.insert(draggedId, at: insertIdx)
                        _ = await appState.reorderFolders(parentId: targetParentId, orderedIds: reordered)
                    } else {
                        _ = await appState.moveFolder(id: draggedId, newParentId: targetNodeId)
                    }
                }
            }
            return true
        }

        if !itemProviders.isEmpty {
            if node.isPhysicalFS {
                appState.showToast(TroveL10n.t("sidebar.drop.err_physical_item", fallback: "物理磁盘目录为只读镜像，如需多归类请拖入「虚拟合集」"))
                return false
            }
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return false
            }
            let group = DispatchGroup()
            let lock = NSLock()
            var foundIds: [String] = []
            for p in itemProviders {
                group.enter()
                p.loadDataRepresentation(forTypeIdentifier: "com.trove.item-id") { data, _ in
                    if let data, let id = String(data: data, encoding: .utf8), !id.isEmpty {
                        lock.lock()
                        foundIds.append(id)
                        lock.unlock()
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                if !foundIds.isEmpty {
                    appState.addItems(ids: foundIds, toFolder: node.id)
                }
            }
            return true
        }

        if !fileProviders.isEmpty {
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return false
            }
            let group = DispatchGroup()
            let lock = NSLock()
            var droppedURLs: [URL] = []
            for p in fileProviders {
                let typeId = p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                    ? UTType.fileURL.identifier
                    : UTType.folder.identifier
                group.enter()
                p.loadItem(forTypeIdentifier: typeId, options: nil) { item, _ in
                    var resolved: URL?
                    if let url = item as? URL {
                        resolved = url
                    } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                        resolved = URL(string: str)
                    } else if let str = item as? String {
                        resolved = URL(string: str)
                    }
                    if let resolved, resolved.isFileURL {
                        lock.lock()
                        droppedURLs.append(resolved)
                        lock.unlock()
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                if !droppedURLs.isEmpty {
                    appState.importExternalURLs(droppedURLs, targetFolderId: node.id)
                }
            }
            return true
        }

        return false
    }
}

// MARK: - Droppable Root Rows, Item Drop Target Rows & People Row

private struct SidebarItemDropTargetRow: View {
    private static let itemIdType = UTType(exportedAs: "com.trove.item-id")

    let title: String
    let icon: String
    let count: Int?
    var iconTint: Color? = nil
    let scope: SidebarScope
    var leadingPadding: CGFloat = 8
    @ObservedObject var appState: AppState
    let animationsEnabled: Bool
    var canAcceptItemDrop: Bool = true
    var blockedItemDropToast: String? = nil
    let onSelect: () -> Void
    let onDropItemIds: ([String]) -> Void
    var onDropFileURLs: (([URL]) -> Void)? = nil

    @ViewState private var isDropTargeted = false

    private var dropTypes: [UTType] {
        onDropFileURLs != nil ? [Self.itemIdType, .fileURL, .folder] : [Self.itemIdType]
    }

    var body: some View {
        SidebarItemRow(
            title: title,
            icon: icon,
            count: count,
            iconTint: iconTint,
            isSelected: appState.scope == scope,
            isDropTargeted: isDropTargeted && appState.isWritable && (canAcceptItemDrop || onDropFileURLs != nil),
            leadingPadding: leadingPadding,
            animationsEnabled: animationsEnabled,
            action: onSelect
        )
        .onDrop(of: dropTypes, isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        let itemProviders = providers.filter {
            $0.hasItemConformingToTypeIdentifier("com.trove.item-id")
        }
        if !itemProviders.isEmpty {
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return false
            }
            guard canAcceptItemDrop else {
                if let msg = blockedItemDropToast {
                    appState.showToast(msg)
                }
                return false
            }
            let group = DispatchGroup()
            let lock = NSLock()
            var foundIds: [String] = []
            for p in itemProviders {
                group.enter()
                p.loadDataRepresentation(forTypeIdentifier: "com.trove.item-id") { data, _ in
                    if let data, let id = String(data: data, encoding: .utf8), !id.isEmpty {
                        lock.lock()
                        foundIds.append(id)
                        lock.unlock()
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                if !foundIds.isEmpty {
                    onDropItemIds(foundIds)
                }
            }
            return true
        }

        if let onDropFileURLs {
            let fileProviders = providers.filter {
                $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                    || $0.hasItemConformingToTypeIdentifier(UTType.folder.identifier)
            }
            if !fileProviders.isEmpty {
                guard appState.isWritable else {
                    appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                    return false
                }
                let group = DispatchGroup()
                let lock = NSLock()
                var droppedURLs: [URL] = []
                for p in fileProviders {
                    let typeId = p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                        ? UTType.fileURL.identifier
                        : UTType.folder.identifier
                    group.enter()
                    p.loadItem(forTypeIdentifier: typeId, options: nil) { item, _ in
                        var resolved: URL?
                        if let url = item as? URL {
                            resolved = url
                        } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                            resolved = URL(string: str)
                        } else if let str = item as? String {
                            resolved = URL(string: str)
                        }
                        if let resolved, resolved.isFileURL {
                            lock.lock()
                            droppedURLs.append(resolved)
                            lock.unlock()
                        }
                        group.leave()
                    }
                }
                group.notify(queue: .main) {
                    if !droppedURLs.isEmpty {
                        onDropFileURLs(droppedURLs)
                    }
                }
                return true
            }
        }
        return false
    }
}

private struct SidebarDroppableRootRow: View {
    let title: String
    let icon: String
    let count: Int?
    var iconTint: Color? = nil
    let scope: SidebarScope
    @ObservedObject var appState: AppState
    @ViewState private var isDropTargeted = false

    var body: some View {
        SidebarItemRow(
            title: title,
            icon: icon,
            count: count,
            iconTint: iconTint,
            isSelected: appState.scope == scope,
            isDropTargeted: isDropTargeted && appState.isWritable,
            animationsEnabled: appState.displayOptions.enableAnimations
        ) {
            if appState.scope != scope {
                appState.setScope(scope)
            }
        }
        .onDrop(of: [.fileURL, .folder], isTargeted: $isDropTargeted) { providers in
            guard appState.isWritable else {
                appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                return false
            }
            let matching = providers.filter {
                $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                    || $0.hasItemConformingToTypeIdentifier(UTType.folder.identifier)
            }
            guard !matching.isEmpty else { return false }
            let group = DispatchGroup()
            let lock = NSLock()
            var urls: [URL] = []
            for p in matching {
                let typeId = p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                    ? UTType.fileURL.identifier
                    : UTType.folder.identifier
                group.enter()
                p.loadItem(forTypeIdentifier: typeId, options: nil) { item, _ in
                    var resolved: URL?
                    if let url = item as? URL {
                        resolved = url
                    } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                        resolved = URL(string: str)
                    } else if let str = item as? String {
                        resolved = URL(string: str)
                    }
                    if let resolved, resolved.isFileURL {
                        lock.lock()
                        urls.append(resolved)
                        lock.unlock()
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) {
                if !urls.isEmpty {
                    appState.importExternalURLs(urls, targetFolderId: nil)
                }
            }
            return true
        }
    }
}

private struct SidebarPeopleRow: View {
    @ObservedObject var faceEngine: FaceRecognitionEngine
    let fallbackCount: Int
    let isSelected: Bool
    let animationsEnabled: Bool
    let action: () -> Void

    var body: some View {
        let count = faceEngine.visiblePeopleCount > 0 ? faceEngine.visiblePeopleCount : fallbackCount
        SidebarItemRow(
            title: TroveL10n.t("scope.people", fallback: "人物"),
            icon: "person.2",
            count: count,
            iconTint: .indigo,
            isSelected: isSelected,
            animationsEnabled: animationsEnabled,
            action: action
        )
    }
}

// MARK: - Activity Footer & Queue Popover

private struct SidebarActivityFooter: View {
    @ObservedObject var appState: AppState
    @ObservedObject var importController: ImportPipelineController
    @ObservedObject var aiModels: AIModelManager
    @ObservedObject var semanticEngine: SemanticSearchEngine
    @ObservedObject var faceEngine: FaceRecognitionEngine
    @ObservedObject var vision: VisionIntelligence
    @ObservedObject var cloudHydration: ICloudHydrationManager
    @ObservedObject var cloudMigrator: ICloudLibraryMigrator
    @ObservedObject var scheduler: TroveBackgroundScheduler = .shared

    private var mergedQueueTasks: [ActivityTaskItem] {
        appState.mergedActivityTasks(schedulerTasks: scheduler.activeTasks)
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ViewState private var showQueuePopover: Bool = false
    @ViewState private var isCardHovered: Bool = false

    var body: some View {
        let queueTasks = mergedQueueTasks
        let animationsEnabled = appState.displayOptions.enableAnimations

        if let primary = queueTasks.first {
            let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)

            VStack(spacing: 0) {
                Button {
                    showQueuePopover.toggle()
                } label: {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Image(systemName: primary.kind.sfSymbol)
                                .font(.system(size: 11.5, weight: .medium))
                                .symbolRenderingMode(.hierarchical)
                                .foregroundStyle(Color.accentColor)
                                .frame(width: 14, height: 14)

                            Text(primary.title)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .layoutPriority(1)
                                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                            if queueTasks.count > 1 {
                                Text(TroveL10n.f("wall.section.item_count", fallback: "%d 项", queueTasks.count))
                                    .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                    .foregroundStyle(Color.accentColor)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                                    .fixedSize()
                            } else if !primary.detail.isEmpty {
                                Text(primary.detail)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                            }

                            Image(systemName: "chevron.up")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .frame(width: 12, height: 12)
                        }

                        if !primary.isIndeterminate {
                            ProgressView(value: min(1.0, max(0.0, primary.fraction)))
                                .progressViewStyle(.linear)
                                .controlSize(.small)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .controlSize(.small)
                        }
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 7)
                    .troveRecessedWell(
                        cornerRadius: TroveGlassTokens.controlRadius,
                        tint: isCardHovered ? TroveGlassTokens.rowHoverFill : nil
                    )
                    .contentShape(shape)
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .troveNoFocusRing()
                .onHover { isCardHovered = $0 }
                .troveMotion(TroveMotion.hover, value: isCardHovered, enabled: animationsEnabled)
                .help(TroveL10n.t("sidebar.activity.open_queue_help", fallback: "点按打开多任务活动队列，查看进度、切回任务窗口或取消单个后台任务"))
                .accessibilityLabel(TroveL10n.f("sidebar.activity.a11y", fallback: "后台活动任务：%@，共 %d 项", primary.title, max(1, queueTasks.count)))
                .popover(isPresented: $showQueuePopover, arrowEdge: .trailing) {
                    ActivityQueuePopoverContent(
                        appState: appState,
                        queueTasks: queueTasks,
                        onDismiss: { showQueuePopover = false }
                    )
                }
                .padding(.horizontal, 8)
                .padding(.top, 8)
                .padding(.bottom, 6)

                TroveGlassDivider(inset: 8)
            }
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .troveAnimation(
                TroveMotion.panelReveal,
                value: queueTasks.count,
                enabled: animationsEnabled,
                reduceMotion: reduceMotion
            )
        }
    }
}

/// Shared Liquid Glass Activity Queue Popover used by both `SidebarActivityFooter`
/// and `CollapsedSidebarActivityPill` so every long-running background task remains
/// visible, inspectable, jumpable, and cancellable even when the sidebar is collapsed.
struct ActivityQueuePopoverContent: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var scheduler = TroveBackgroundScheduler.shared
    let queueTasks: [ActivityTaskItem]
    let onDismiss: () -> Void

    private var throttleBadgeColor: Color {
        switch scheduler.throttleLevel {
        case .normal: return .green
        case .elevated: return .orange
        case .paused: return .red
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Label(TroveL10n.t("sidebar.activity.queue_title", fallback: "活动任务队列"), systemImage: "list.bullet.rectangle.portrait")
                    .font(.system(size: 13.5, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Image(systemName: scheduler.throttleLevel.sfSymbol)
                        .font(.system(size: 9.5, weight: .semibold))
                    Text(scheduler.throttleLevel.label)
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(throttleBadgeColor)
                .padding(.horizontal, 7)
                .padding(.vertical, 2.5)
                .background(throttleBadgeColor.opacity(0.12), in: Capsule())
                .help(
                    scheduler.isLowPowerMode
                        ? TroveL10n.f("sidebar.activity.thermal_low_power", fallback: "系统热状态：%@ · 低电量模式", scheduler.thermalStateDisplayLabel)
                        : TroveL10n.f("sidebar.activity.thermal_help", fallback: "系统热状态：%@", scheduler.thermalStateDisplayLabel)
                )
            }

            HStack {
                Text(TroveL10n.f("sidebar.activity.in_progress", fallback: "%d 项进行中", queueTasks.count))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Spacer()
                if scheduler.hasActiveAITasks {
                    TroveGlassPillButton(title: TroveL10n.t("sidebar.activity.cancel_all_ai", fallback: "取消全部 AI 任务"), style: .subtle, compact: true) {
                        scheduler.cancelAllAITasks()
                    }
                }
            }

            TroveGlassDivider()

            if queueTasks.isEmpty {
                Text(TroveL10n.t("sidebar.activity.empty", fallback: "当前无活跃后台任务"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 48)
            } else {
                ScrollView(.vertical, showsIndicators: queueTasks.count > 4) {
                    VStack(spacing: 8) {
                        ForEach(queueTasks) { item in
                            VStack(alignment: .leading, spacing: 5) {
                                HStack(spacing: 6) {
                                    Image(systemName: item.kind.sfSymbol)
                                        .font(.system(size: 11, weight: .medium))
                                        .symbolRenderingMode(.hierarchical)
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 14, height: 14)

                                    Text(item.title)
                                        .font(.callout.weight(.medium))
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                                    if !item.detail.isEmpty {
                                        Text(item.detail)
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                            .frame(maxWidth: 112, alignment: .trailing)
                                    }

                                    if let openUI = item.onOpenUI {
                                        TroveGlassIconButton(
                                            systemImage: "arrow.up.forward.square",
                                            size: 20,
                                            iconSize: 11.5
                                        ) {
                                            onDismiss()
                                            openUI()
                                        }
                                        .help(TroveL10n.t("sidebar.activity.open_ui_help", fallback: "查看任务详情"))
                                        .accessibilityLabel(TroveL10n.f("sidebar.activity.open_ui_a11y", fallback: "查看任务 %@ 的详情", item.title))
                                    }

                                    if item.canPause, let togglePause = item.onTogglePause {
                                        TroveGlassIconButton(
                                            systemImage: item.isPaused ? "play.circle.fill" : "pause.circle.fill",
                                            size: 20,
                                            iconSize: 12,
                                            isActive: item.isPaused
                                        ) {
                                            togglePause()
                                        }
                                        .help(
                                            item.isPaused
                                                ? TroveL10n.t("sidebar.activity.resume_help", fallback: "继续此任务")
                                                : TroveL10n.t("sidebar.activity.pause_help", fallback: "暂停此任务")
                                        )
                                        .accessibilityLabel(
                                            item.isPaused
                                                ? TroveL10n.f("sidebar.activity.resume_a11y", fallback: "继续任务 %@", item.title)
                                                : TroveL10n.f("sidebar.activity.pause_a11y", fallback: "暂停任务 %@", item.title)
                                        )
                                    }

                                    if item.canCancel, let cancel = item.onCancel {
                                        TroveGlassIconButton(
                                            systemImage: "xmark.circle.fill",
                                            size: 20,
                                            iconSize: 12
                                        ) {
                                            cancel()
                                        }
                                        .help(TroveL10n.t("sidebar.activity.cancel_help", fallback: "取消此任务"))
                                        .accessibilityLabel(TroveL10n.f("sidebar.activity.cancel_a11y", fallback: "取消任务 %@", item.title))
                                    }
                                }
                                if item.isIndeterminate {
                                    ProgressView()
                                        .progressViewStyle(.linear)
                                        .controlSize(.small)
                                } else {
                                    ProgressView(value: min(1.0, max(0.0, item.fraction)))
                                        .progressViewStyle(.linear)
                                        .controlSize(.small)
                                }
                            }
                            .padding(9)
                            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                        }
                    }
                }
                .frame(maxHeight: 300)
            }

            TroveGlassDivider()

            HStack(spacing: 8) {
                TroveGlassPillButton(title: TroveL10n.t("sidebar.activity.open_intel", fallback: "打开智能中心…"), systemImage: "sparkles", style: .subtle, compact: true) {
                    onDismiss()
                    appState.openAIStudio(tab: .overview)
                }
                Spacer()
                TroveGlassPillButton(title: TroveL10n.t("common.close", fallback: "关闭"), style: .subtle, compact: true) {
                    onDismiss()
                }
            }
        }
        .padding(14)
        .frame(width: 332)
        .troveGlassPanel(edge: .floating)
    }
}

/// Isolated floating Activity Queue pill shown in the bottom-leading corner of the canvas ONLY
/// when the sidebar is collapsed (`columnVisibility == .detailOnly`) and at least one background
/// task is active — keeps background progress reachable without modifying toolbar items (zero jitter).
struct CollapsedSidebarActivityPill: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var scheduler = TroveBackgroundScheduler.shared
    let isSidebarCollapsed: Bool

    @ViewState private var showPopover: Bool = false
    @ViewState private var isHovered: Bool = false

    var body: some View {
        let queueTasks = isSidebarCollapsed
            ? appState.mergedActivityTasks(schedulerTasks: scheduler.activeTasks)
            : []

        if isSidebarCollapsed, let primary = queueTasks.first {
            Button {
                showPopover.toggle()
            } label: {
                HStack(spacing: 7) {
                    ProgressView()
                        .controlSize(.mini)
                    Image(systemName: primary.kind.sfSymbol)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(primary.title)
                        .font(.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .frame(maxWidth: 150, alignment: .leading)
                    if queueTasks.count > 1 {
                        Text("\(queueTasks.count)")
                            .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            .foregroundStyle(Color.accentColor)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                    } else if !primary.isIndeterminate {
                        Text("\(Int((primary.fraction * 100).rounded()))%")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .troveGlassCapsule(interactive: true)
                .opacity(isHovered ? 1.0 : 0.94)
            }
            .buttonStyle(.plain)
            .troveNoFocusRing()
            .onHover { isHovered = $0 }
            .help(TroveL10n.t("sidebar.activity.open_queue_help", fallback: "点按打开多任务活动队列，查看进度、切回任务窗口或取消单个后台任务"))
            .accessibilityLabel(TroveL10n.f("sidebar.activity.a11y", fallback: "后台活动任务：%@，共 %d 项", primary.title, max(1, queueTasks.count)))
            .popover(isPresented: $showPopover, arrowEdge: .top) {
                ActivityQueuePopoverContent(
                    appState: appState,
                    queueTasks: queueTasks,
                    onDismiss: { showPopover = false }
                )
            }
            .padding(.leading, 14)
            .padding(.bottom, 14)
        }
    }
}

/// On-demand folder move target picker sheet, eliminating eager `O(F²)` submenu construction
/// inside every `FolderTreeRow` `.contextMenu` during normal sidebar renders.
private struct SidebarMoveFolderSheet: View {
    let node: FolderTreeNode
    let parentId: String?
    @ObservedObject var appState: AppState
    let onDismiss: () -> Void

    @ViewState private var filterText: String = ""

    private var targets: [FlatFolderItem] {
        var blocked = Set<String>([node.id])
        func collectSubtree(_ cur: FolderTreeNode) {
            blocked.insert(cur.id)
            for child in cur.children { collectSubtree(child) }
        }
        collectSubtree(node)
        if let parentId {
            blocked.insert(parentId)
        }
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return appState.summary.writableFolders.filter { target in
            guard !blocked.contains(target.id) else { return false }
            if q.isEmpty { return true }
            return target.name.lowercased().contains(q)
        }
    }

    var body: some View {
        let list = targets
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "folder")
                    .foregroundStyle(Color.accentColor)
                Text("\(TroveL10n.t("sidebar.folder.move_into", fallback: "移入其他文件夹")) · \(node.name)")
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer()
            }

            TroveGlassTextField(
                placeholder: TroveL10n.t("sidebar.filter_folders.placeholder", fallback: "快速过滤文件夹…"),
                text: $filterText,
                leadingIcon: "magnifyingglass",
                font: .callout,
                showsClearButton: true,
                autoFocusOnAppear: true
            )

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if parentId != nil && filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Button {
                            let fid = node.id
                            onDismiss()
                            Task { @MainActor in
                                _ = await appState.moveFolder(id: fid, newParentId: nil)
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "arrow.up.to.line")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 16)
                                Text(TroveL10n.t("sidebar.folder.move_top", fallback: "移至顶层"))
                                    .font(.callout)
                                Spacer()
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .troveNoFocusRing()

                        TroveGlassDivider()
                            .padding(.vertical, 2)
                    }

                    if list.isEmpty {
                        Text(TroveL10n.t("sidebar.folders.empty_filter", fallback: "无匹配文件夹"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 12)
                    } else {
                        ForEach(list) { target in
                            Button {
                                let fid = node.id
                                let dst = target.id
                                onDismiss()
                                Task { @MainActor in
                                    _ = await appState.moveFolder(id: fid, newParentId: dst)
                                }
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "folder.fill")
                                        .font(.caption)
                                        .foregroundStyle(Color.accentColor)
                                        .frame(width: 16)
                                    Text(target.name)
                                        .font(.callout)
                                        .lineLimit(1)
                                        .truncationMode(.tail)
                                    Spacer()
                                }
                                .padding(.leading, CGFloat(min(target.depth, 5)) * 12.0 + 8.0)
                                .padding(.trailing, 8)
                                .padding(.vertical, 6)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .troveNoFocusRing()
                        }
                    }
                }
            }
            .frame(minHeight: 160, maxHeight: 280)
            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)

            HStack {
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消"), action: onDismiss)
                    .keyboardShortcut(.cancelAction)
                    .troveNoFocusRing()
            }
        }
        .padding(18)
        .frame(width: 360)
    }
}

// MARK: - Extracted Sidebar Section Subviews (Shrinks SidebarView.__swift5_typeref)

private struct SidebarOrganizeSectionView: View {
    @ObservedObject var appState: AppState
    @Binding var isExpanded: Bool
    let animationsEnabled: Bool
    let onSelectScope: (SidebarScope) -> Void

    private func row(_ title: String, icon: String, count: Int?, iconTint: Color?, tag: SidebarScope) -> some View {
        SidebarItemRow(
            title: title,
            icon: icon,
            count: count,
            iconTint: iconTint,
            isSelected: appState.scope == tag,
            animationsEnabled: animationsEnabled
        ) {
            onSelectScope(tag)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                TroveL10n.t("sidebar.section.organize", fallback: "整理"),
                isExpanded: $isExpanded,
                animationsEnabled: animationsEnabled
            )
            .padding(.horizontal, 4)

            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    SidebarDroppableRootRow(
                        title: TroveL10n.t("scope.inbox", fallback: "收件箱"),
                        icon: "tray.and.arrow.down",
                        count: appState.inboxCount,
                        iconTint: .accentColor,
                        scope: .inbox,
                        appState: appState
                    )
                    .help(TroveL10n.t("sidebar.inbox.help", fallback: "待整理队列：尚未归类且未审片、未评分的素材（支持拖入文件或文件夹）"))

                    row(TroveL10n.t("scope.unfiled", fallback: "未分类"), icon: "tray", count: appState.unfiledCount, iconTint: .teal, tag: .unfiled)
                        .help(TroveL10n.t("sidebar.unfiled.help", fallback: "全部尚未归入任何文件夹的素材"))
                    row(TroveL10n.t("scope.untagged", fallback: "无标签"), icon: "tag.slash", count: appState.untaggedCount, iconTint: .orange, tag: .untagged)
                    SidebarItemDropTargetRow(
                        title: TroveL10n.t("scope.pick", fallback: "精选"),
                        icon: "checkmark.circle",
                        count: appState.extendedMeta.triagePickIds.count,
                        iconTint: .green,
                        scope: .triagePick,
                        appState: appState,
                        animationsEnabled: animationsEnabled,
                        onSelect: { onSelectScope(.triagePick) },
                        onDropItemIds: { ids in
                            appState.setTriage(.pick, forItemIds: ids)
                        }
                    )
                    SidebarItemDropTargetRow(
                        title: TroveL10n.t("scope.reject", fallback: "淘汰"),
                        icon: "xmark.circle",
                        count: appState.extendedMeta.triageRejectIds.count,
                        iconTint: .red,
                        scope: .triageReject,
                        appState: appState,
                        animationsEnabled: animationsEnabled,
                        onSelect: { onSelectScope(.triageReject) },
                        onDropItemIds: { ids in
                            appState.setTriage(.reject, forItemIds: ids)
                        }
                    )
                    row(TroveL10n.t("scope.stacks", fallback: "叠放组"), icon: "square.stack.3d.up", count: appState.extendedMeta.doc.stacks.count, iconTint: .purple, tag: .stacks)

                    if appState.cloudOnlyCount > 0 || appState.scope == .cloudOnly {
                        SidebarRowContainer(
                            isSelected: appState.scope == .cloudOnly,
                            animationsEnabled: animationsEnabled,
                            action: { onSelectScope(.cloudOnly) }
                        ) {
                            HStack(spacing: 6) {
                                Image(systemName: "icloud.and.arrow.down")
                                    .font(.system(size: 13, weight: .medium))
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(Color.cyan)
                                    .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                                Text(TroveL10n.t("icloud.scope.cloud_only", fallback: "仅云端"))
                                    .font(.system(size: 12.5, weight: appState.scope == .cloudOnly ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                                if appState.cloudOnlyCount > 0 {
                                    TroveGlassPillButton(
                                        title: TroveL10n.t("sidebar.cloud.download_all", fallback: "下载全部"),
                                        style: .subtle,
                                        compact: true
                                    ) {
                                        appState.hydrateAllCloudOnly()
                                    }
                                    .fixedSize()
                                    .help(TroveL10n.t("sidebar.cloud.download_all_help", fallback: "将所有仅云端占位素材下载到本地保留副本"))
                                }

                                Text("\(appState.cloudOnlyCount)")
                                    .font(.system(size: 11, weight: appState.scope == .cloudOnly ? .medium : .regular).monospacedDigit())
                                    .foregroundStyle(appState.scope == .cloudOnly ? Color.primary.opacity(0.75) : Color.secondary.opacity(0.80))
                                    .fixedSize()
                            }
                        }
                        .accessibilityLabel(TroveL10n.f("sidebar.cloud.a11y", fallback: "仅云端素材，共 %d 项", appState.cloudOnlyCount))
                        .contextMenu {
                            Button(TroveL10n.t("sidebar.cloud.keep_all_local", fallback: "全部下载到本地（保留副本）")) {
                                appState.hydrateAllCloudOnly()
                            }
                            .disabled(appState.cloudOnlyCount == 0)
                            Button(TroveL10n.t("icloud.action.sync_settings", fallback: "iCloud 与同步设置…")) {
                                appState.openSettings(tab: .sync)
                            }
                        }
                    }

                    if appState.missingCount > 0 {
                        SidebarRowContainer(
                            isSelected: appState.scope == .missing,
                            animationsEnabled: animationsEnabled,
                            action: { onSelectScope(.missing) }
                        ) {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle")
                                    .font(.system(size: 13, weight: .medium))
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(Color.orange)
                                    .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                                Text(TroveL10n.t("scope.missing", fallback: "缺失文件"))
                                    .font(.system(size: 12.5, weight: appState.scope == .missing ? .semibold : .regular))
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

                                TroveGlassPillButton(
                                    title: TroveL10n.t("sidebar.missing.repair_btn", fallback: "修复"),
                                    style: .subtle,
                                    compact: true
                                ) {
                                    appState.openBatchSheet(.maintenance)
                                }
                                .fixedSize()
                                .help(TroveL10n.t("sidebar.missing.repair_help", fallback: "打开缺失文件修复与自动重定位"))

                                Text("\(appState.missingCount)")
                                    .font(.system(size: 11, weight: appState.scope == .missing ? .medium : .regular).monospacedDigit())
                                    .foregroundStyle(appState.scope == .missing ? Color.primary.opacity(0.75) : Color.secondary.opacity(0.80))
                                    .fixedSize()
                            }
                        }
                        .accessibilityLabel(TroveL10n.f("sidebar.missing.a11y", fallback: "缺失文件，共 %d 项", appState.missingCount))
                        .contextMenu {
                            Button(TroveL10n.t("sidebar.missing.open_repair", fallback: "打开缺失文件修复…")) {
                                appState.openBatchSheet(.maintenance)
                            }
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }
}

private struct SidebarPrivateVaultSectionView: View {
    @ObservedObject var appState: AppState
    let vaultKey: String?
    let vaultRootCount: Int
    let isUnlocked: Bool
    let isFilteringFolders: Bool
    let displayedVaultNodes: [FolderTreeNode]
    let pinnedFolderIds: Set<String>
    let animationsEnabled: Bool
    @Binding var isExpanded: Bool
    let onTogglePin: (String) -> Void
    let onRequestMoveFolder: (FolderTreeNode, String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            TroveGlassSectionHeader(
                isUnlocked
                    ? TroveL10n.t("privacy.vault.sidebar.unlocked_header", fallback: "私密空间（已解锁）")
                    : TroveL10n.t("privacy.vault.sidebar.locked_header", fallback: "私密空间（已锁定）"),
                count: vaultRootCount,
                isExpanded: $isExpanded,
                animationsEnabled: animationsEnabled
            ) {
                TroveGlassIconButton(
                    systemImage: isUnlocked ? "lock.fill" : "lock.open",
                    size: TroveGlassTokens.sidebarActionSlot,
                    iconSize: 10.5,
                    iconWeight: .semibold
                ) {
                    if isUnlocked {
                        appState.privacyVault.lockVault(libraryKey: vaultKey)
                    } else {
                        Task { @MainActor in
                            let (_, errMsg) = await appState.privacyVault.authenticateAndUnlock(
                                reason: TroveL10n.t("privacy.vault.auth_reason", fallback: "验证身份以解锁私密保险箱文件夹"),
                                libraryKey: vaultKey
                            )
                            if let errMsg, !errMsg.isEmpty {
                                appState.showToast(errMsg, severity: .warning)
                            }
                        }
                    }
                }
                .help(
                    isUnlocked
                        ? TroveL10n.t("privacy.vault.toolbar.lock_hint", fallback: "锁定私密空间 (⌘⇧L)")
                        : TroveL10n.t("privacy.vault.toolbar.unlock_hint", fallback: "使用触控 ID 解锁私密空间")
                )
                .accessibilityLabel(
                    isUnlocked
                        ? TroveL10n.t("privacy.vault.toolbar.lock", fallback: "锁定私密空间")
                        : TroveL10n.t("privacy.vault.toolbar.unlock", fallback: "解锁私密空间")
                )
            }
            .padding(.horizontal, 4)

            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    if !isUnlocked {
                        Button {
                            Task { @MainActor in
                                let (_, errMsg) = await appState.privacyVault.authenticateAndUnlock(
                                    reason: TroveL10n.t("privacy.vault.auth_reason", fallback: "验证身份以解锁私密保险箱文件夹"),
                                    libraryKey: vaultKey
                                )
                                if let errMsg, !errMsg.isEmpty {
                                    appState.showToast(errMsg, severity: .warning)
                                }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "lock.shield")
                                    .font(.system(size: 12.5, weight: .medium))
                                    .symbolRenderingMode(.hierarchical)
                                    .foregroundStyle(Color.orange.opacity(0.9))
                                    .frame(width: TroveGlassTokens.sidebarIconSlot, height: 18)

                                Text(TroveL10n.t("privacy.vault.sidebar.unlock_row", fallback: "点击使用触控 ID 解锁"))
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)

                                Spacer(minLength: 4)

                                Image(systemName: "touchid")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: TroveGlassTokens.sidebarRowHeight)
                            .background(
                                TroveGlassTokens.recessedWellFill,
                                in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .troveNoFocusRing()
                        .help(TroveL10n.t("privacy.vault.toolbar.unlock_hint", fallback: "使用触控 ID 解锁私密空间"))
                        .accessibilityLabel(TroveL10n.t("privacy.vault.sidebar.unlock_row", fallback: "点击使用触控 ID 解锁"))
                    } else if displayedVaultNodes.isEmpty {
                        Text(TroveL10n.t("privacy.vault.sidebar.empty_filtered", fallback: "无匹配的私密文件夹"))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                    } else {
                        let ids = displayedVaultNodes.map(\.id)
                        ForEach(Array(displayedVaultNodes.enumerated()), id: \.element.id) { idx, node in
                            FolderTreeRow(
                                node: node,
                                depth: 0,
                                parentId: nil,
                                siblingIds: ids,
                                siblingIndex: idx,
                                appState: appState,
                                pinnedFolderIds: pinnedFolderIds,
                                forceExpand: isFilteringFolders,
                                onTogglePin: onTogglePin,
                                onRequestMoveFolder: onRequestMoveFolder
                            )
                        }
                    }
                }
                .transition(.opacity)
            }
        }
    }
}
