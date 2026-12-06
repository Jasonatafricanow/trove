import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var appState: AppState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.openWindow) private var openWindow
    @ViewState private var columnVisibility: NavigationSplitViewVisibility = .all
    @ViewState private var showSortPopover = false
    @ViewState private var showIntelligencePopover = false
    @ViewState private var showWorkspacePresetsPopover = false
    @ViewState private var isWelcomeDropTargeted = false
    @ViewState private var showSaveSmartFolderSheet = false
    @ViewState private var smartFolderDraftName = ""
    @ViewState private var pendingDroppedEagleURL: URL? = nil
    @ViewState private var dismissedCloudSyncTipPath: String? = nil
    @ViewState private var topSafeAreaInset: CGFloat = 52.0
    @ViewState private var measuredTopChromeHeight: CGFloat = 0.0
    @ViewState private var hasAmbientAudioDock: Bool = AmbientAudioEngine.shared.currentAssetId != nil
    @Namespace private var bottomHudNS

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            SidebarView(appState: appState)
        } detail: {
            InspectorHostingWrapper(inspector: appState.inspector, appState: appState) {
                centerStage
            }
        }
        .overlay(alignment: .topLeading) {
            windowBridgesAndShortcuts
        }
        .overlay {
            if appState.privacyVault.isPrivacyShieldActive {
                PrivacyShieldOverlayView {
                    appState.privacyVault.deactivatePrivacyShield()
                }
            }
        }
        .navigationTitle(appState.libHandle != nil ? appState.currentScopeTitle : "Trove")
        .navigationSubtitle(appState.currentScopeSubtitle)
        .troveOnChange(of: appState.searchText) { _, newVal in
            appState.onSearchTextChanged(newVal)
        }
        .troveOnChange(of: appState.preferredSidebarVisible) { _, nextVisible in
            guard let nextVisible else { return }
            let target: NavigationSplitViewVisibility = nextVisible ? .all : .detailOnly
            if columnVisibility != target {
                columnVisibility = target
            }
        }
        .troveOnChange(of: appState.isSemanticInputActive) { _, active in
            if active && appState.showDSLAssistPopover {
                appState.showDSLAssistPopover = false
            }
        }
        .troveOnChange(of: appState.scope) { _, nextScope in
            if nextScope == .people && appState.showDSLAssistPopover {
                appState.showDSLAssistPopover = false
            }
        }
        .toolbar {
            contentToolbar
        }
        .frame(minWidth: 980, minHeight: 640)
        .modifier(ContentSheetsModifier(
            appState: appState,
            pendingDroppedEagleURL: $pendingDroppedEagleURL,
            showSaveSmartFolderSheet: $showSaveSmartFolderSheet,
            smartFolderDraftName: $smartFolderDraftName
        ))
    }

    private var windowBridgesAndShortcuts: some View {
        ZStack {
            WindowChromeConfigurator()
            WindowClipboardFallbackBridge(appState: appState)
            WindowSessionLifecycleBridge(appState: appState)
            ContentWorkbenchKeyBridge(appState: appState)
            Button("") {
                appState.privacyVault.togglePrivacyShield()
            }
            .keyboardShortcut("h", modifiers: [.command, .shift])
            .opacity(0.001)
            .accessibilityHidden(true)

            Button("") {
                let vaultKey = appState.currentVaultLibraryKey
                if appState.privacyVault.isVaultUnlocked(forLibraryKey: vaultKey) {
                    appState.privacyVault.lockVault(libraryKey: vaultKey)
                }
            }
            .keyboardShortcut("l", modifiers: [.command, .shift])
            .opacity(0.001)
            .accessibilityHidden(true)
        }
        .frame(width: 0, height: 0)
        .allowsHitTesting(false)
    }

    @ToolbarContentBuilder
    private var contentToolbar: some ToolbarContent {
        ToolbarItemGroup(placement: .navigation) {
            ToolbarNavStepButton(
                title: TroveL10n.t("menu.nav_back", fallback: "后退"),
                systemImage: "chevron.left",
                isEnabled: appState.canGoBack,
                helpText: TroveL10n.t("toolbar.back.help", fallback: "后退 (⌘[)"),
                action: { appState.navBack() }
            )
            .equatable()

            ToolbarNavStepButton(
                title: TroveL10n.t("menu.nav_forward", fallback: "前进"),
                systemImage: "chevron.right",
                isEnabled: appState.canGoForward,
                helpText: TroveL10n.t("toolbar.forward.help", fallback: "前进 (⌘])"),
                action: { appState.navForward() }
            )
            .equatable()
        }

        #if TROVE_SDK_26
        if #available(macOS 26.0, *) {
            ToolbarSpacer(.fixed, placement: .navigation)
            ToolbarItem(placement: .navigation) {
                ToolbarGlassSearchBar(appState: appState)
                    .padding(.leading, 2)
                    .transaction { $0.animation = nil }
            }
            .sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .navigation) {
                ToolbarGlassSearchBar(appState: appState)
                    .transaction { $0.animation = nil }
            }
        }
        #else
        ToolbarItem(placement: .navigation) {
            ToolbarGlassSearchBar(appState: appState)
                .transaction { $0.animation = nil }
        }
        #endif

        ToolbarItemGroup(placement: .principal) {
            if appState.scope != .people {
                let domainTokenCount = CollapsibleFilterGlassBar.countDomainSearchTokens(in: appState.searchText)
                let activeVideoFilter = (appState.lensState.resolvedLens == .videoWall && appState.videoLensState.isAnyFilterActive) ? 1 : 0
                let activeFontFilter = (appState.lensState.resolvedLens == .fontTryoutWall && appState.fontLensState.hasActiveFontFilters) ? 1 : 0
                let extraActiveCount = domainTokenCount
                    + (appState.cloudFilterMode != .all ? 1 : 0)
                    + activeVideoFilter
                    + activeFontFilter
                let totalFilterCount = appState.filters.activeCount + extraActiveCount
                ToolbarFilterToggleButton(
                    showFilterBar: appState.showFilterBar,
                    filtersActive: appState.filters.isActive || extraActiveCount > 0,
                    activeCount: totalFilterCount,
                    onToggle: { appState.showFilterBar.toggle() }
                )
                .equatable()

                Button {
                    showSortPopover.toggle()
                } label: {
                    Label(TroveL10n.t("toolbar.sort", fallback: "排序"), systemImage: "arrow.up.arrow.down")
                        .frame(width: 18)
                }
                .help(TroveL10n.t("toolbar.sort.help", fallback: "排序与分组方式"))
                .accessibilityLabel(TroveL10n.t("toolbar.sort.a11y", fallback: "排序与分组"))
                .popover(isPresented: $showSortPopover, arrowEdge: .bottom) {
                    sortAndDisplayPopover
                }
                .troveNoFocusRing()
                .transaction { $0.animation = nil }
            }

            ToolbarIntelligenceButton(
                aiModels: appState.aiModels,
                semanticEngine: appState.semanticEngine,
                faceEngine: appState.faceEngine,
                vision: appState.vision,
                isSemanticActive: appState.isSemanticInputActive
            ) {
                showIntelligencePopover.toggle()
            }
            .help(TroveL10n.t("toolbar.intel.help", fallback: "智能搜索与本地分析"))
            .accessibilityLabel(TroveL10n.t("toolbar.intel.a11y", fallback: "本地智能中心"))
            .popover(isPresented: $showIntelligencePopover, arrowEdge: .bottom) {
                IntelligencePopoverView(appState: appState) {
                    showIntelligencePopover = false
                }
            }
            .troveNoFocusRing()
            .transaction { $0.animation = nil }

            if appState.libHandle != nil && appState.scope != .people {
                ToolbarShelfToggleButton(
                    showShelf: appState.showShelf,
                    shelfCount: appState.shelfItemIds.count,
                    onToggle: { appState.showShelf.toggle() }
                )
                .equatable()
            }

            let vaultKey = appState.currentVaultLibraryKey
            if appState.libHandle != nil && appState.privacyVault.hasVaultFolders(forLibraryKey: vaultKey) {
                let isVaultUnlocked = appState.privacyVault.isVaultUnlocked(forLibraryKey: vaultKey)
                ToolbarVaultToggleButton(
                    isUnlocked: isVaultUnlocked,
                    onToggle: {
                        if appState.privacyVault.isVaultUnlocked(forLibraryKey: vaultKey) {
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
                )
                .equatable()
            }

            if appState.painterSourceItemIdx != nil {
                Button {
                    appState.togglePainterSource(itemIdx: nil)
                } label: {
                    Label(TroveL10n.t("toolbar.painter", fallback: "格式刷"), systemImage: "paintbrush")
                        .symbolVariant(.fill)
                        .foregroundStyle(Color.accentColor)
                        .frame(width: 18)
                }
                .help(TroveL10n.t("toolbar.painter.close", fallback: "关闭格式刷"))
                .accessibilityLabel(TroveL10n.t("toolbar.painter.close", fallback: "关闭格式刷"))
                .disabled(appState.libHandle == nil)
                .troveNoFocusRing()
                .transaction { $0.animation = nil }
            }
        }

        ToolbarItemGroup(placement: .primaryAction) {
            if appState.scope != .people {
                Menu {
                    ForEach(WallLayoutMode.allCases) { mode in
                        Button {
                            appState.setLayoutMode(mode)
                        } label: {
                            if appState.layoutMode == mode {
                                Label("\(mode.label) (⌘\(mode.rawValue + 1))", systemImage: "checkmark")
                            } else {
                                Label("\(mode.label) (⌘\(mode.rawValue + 1))", systemImage: mode.sfSymbol)
                            }
                        }
                    }
                } label: {
                    Label(TroveL10n.t("toolbar.view_mode", fallback: "视图模式"), systemImage: appState.layoutMode.sfSymbol)
                }
                .help(TroveL10n.f("toolbar.view_mode.help", fallback: "视图模式：%@ (⌘1–⌘4)", appState.layoutMode.label))
                .accessibilityLabel(TroveL10n.t("toolbar.view_mode.a11y", fallback: "画布布局模式"))
                .accessibilityIdentifier("trove.toolbar.viewMode")
                .troveNoFocusRing()
                .transaction { $0.animation = nil }

                if appState.libHandle != nil {
                    ToolbarWorkspaceLensButton(appState: appState, lensState: appState.lensState)

                    Button {
                        showWorkspacePresetsPopover.toggle()
                    } label: {
                        Label(
                            TroveL10n.t("preset.v095.toolbar_label", fallback: "场景预设"),
                            systemImage: appState.activeWorkspacePresetId != nil
                                ? "rectangle.3.group.bubble.left.fill"
                                : "rectangle.3.group.bubble.left"
                        )
                        .foregroundStyle(appState.activeWorkspacePresetId != nil ? Color.accentColor : Color.primary)
                        .frame(width: 18)
                    }
                    .help(TroveL10n.t("preset.v095.toolbar_help", fallback: "切换或保存工作台场景预设"))
                    .accessibilityLabel(TroveL10n.t("preset.v095.toolbar_label", fallback: "工作台场景预设"))
                    .popover(isPresented: $showWorkspacePresetsPopover, arrowEdge: .bottom) {
                        WorkspacePresetsPopoverView(
                            appState: appState,
                            isSidebarVisible: columnVisibility != .detailOnly
                        ) {
                            showWorkspacePresetsPopover = false
                        }
                    }
                    .troveNoFocusRing()
                    .transaction { $0.animation = nil }
                }

                Button {
                    appState.showViewOptions.toggle()
                } label: {
                    Label(TroveL10n.t("toolbar.view_options", fallback: "视图选项"), systemImage: "slider.horizontal.3")
                        .frame(width: 18)
                }
                .help(TroveL10n.t("toolbar.view_options.help", fallback: "显示视图选项 (⌘J)"))
                .accessibilityLabel(TroveL10n.t("toolbar.view_options.a11y", fallback: "显示视图选项"))
                .popover(isPresented: $appState.showViewOptions, arrowEdge: .bottom) {
                    ViewOptionsPopover(appState: appState)
                }
                .troveNoFocusRing()
                .transaction { $0.animation = nil }
            }

            ToolbarMoreMenuView(appState: appState, selectionState: appState.selectionState)

            Button {
                appState.toggleInspector()
            } label: {
                Label(TroveL10n.termInspector, systemImage: "sidebar.trailing")
            }
            .help(TroveL10n.t("toolbar.inspector.help", fallback: "显示或隐藏检查器 (⌥⌘I)"))
            .accessibilityLabel(TroveL10n.t("menu.toggle_inspector", fallback: "显示或隐藏检查器"))
            .troveNoFocusRing()
            .transaction { $0.animation = nil }
        }
    }

    // `toolbarMoreMenu` is isolated in `ToolbarMoreMenuView` so selection changes only update
    // that leaf toolbar menu rather than invalidating `ContentView`.

    // MARK: - Center Canvas (Airtight Overlay Containment — Zero Sidebar Shift / Fullscreen Clipping)

    @ViewBuilder
    private var centerStage: some View {
        let totalTopInset = max(52.0, topSafeAreaInset)
        let hasLib = appState.libHandle != nil
        let isNonWall = appState.scope.isNonWallScope
        let showFilterVisible = hasLib && appState.showFilterBar && !isNonWall
        let showShelfBar = hasLib && appState.showShelf && !isNonWall
        let showCloudSyncTip = hasLib
            && appState.isCloudSyncedPath
            && !appState.syncSafeMode
            && appState.libraryKind == .troveManaged
            && !appState.hasSyncConflict
            && dismissedCloudSyncTipPath != appState.libraryPath
        let hasImportPill = hasLib && appState.importController.progress?.isActive == true
        let hasReadOnlyOrConflictBanner = appState.isHydratingLibraryIndex || (hasLib && (
            appState.hasSyncConflict
                || !appState.cloudConflictVersions.isEmpty
                || appState.cloudSoftLeasePeer != nil
                || appState.needsApplePhotosAuthorization
                || appState.isInPlaceOfflineReadOnly
                || !appState.isWritable
        ))
        let hasCriticalStatusAlert = appState.isHydratingLibraryIndex
            || (hasLib && (appState.isSafeModeActive || hasReadOnlyOrConflictBanner || hasImportPill))
        let hasSearchDSLCapsules = hasLib && !isNonWall && !appState.isSemanticInputActive
            && AppState.parseSearchDSLTokens(appState.searchText).contains(where: \.isStructuredOrNegated)
        let hasSearchOrModeStrip = hasLib && !isNonWall && (
            appState.isSemanticInputActive
                || appState.activeSimilarityBanner != nil
                || appState.painterSourceItemIdx != nil
                || hasSearchDSLCapsules
        )
        let activePersonScopeName: String? = {
            guard hasLib, case .person(let name) = appState.scope else { return nil }
            return name
        }()
        let hasActivePersonScope = activePersonScopeName != nil
        let hasActiveSpecializedLens = hasLib
            && !isNonWall
            && appState.lensState.resolvedLens.showsContextStrip
        let hasPassiveLensSuggestion = hasLib
            && !isNonWall
            && !hasActivePersonScope
            && !appState.lensState.resolvedLens.showsContextStrip
            && appState.lensState.suggestedLens != nil
        let hasStatusAlertRow = hasCriticalStatusAlert
            || (showCloudSyncTip && !hasSearchOrModeStrip && !hasActiveSpecializedLens && !hasActivePersonScope)
        let hasFunctionalStrip = hasActivePersonScope || hasSearchOrModeStrip || hasActiveSpecializedLens || hasPassiveLensSuggestion
        let hasContextBand = hasStatusAlertRow || hasFunctionalStrip
        let hasTopChrome = showFilterVisible || hasContextBand

        let estimatedContextRows: Int = {
            if hasStatusAlertRow {
                return hasFunctionalStrip ? 2 : 1
            }
            if hasActivePersonScope && (hasSearchOrModeStrip || hasActiveSpecializedLens) {
                return 2
            }
            if hasSearchOrModeStrip && hasActiveSpecializedLens {
                return 2
            }
            return hasFunctionalStrip ? 1 : 0
        }()
        let fallbackTopExtra: CGFloat = (showFilterVisible ? (44.0 + (appState.showAdvancedFilterDrawer ? 168.0 : 0.0)) : 0.0)
            + CGFloat(estimatedContextRows) * 42.0
        let floatingTopExtra: CGFloat = hasTopChrome
            ? (measuredTopChromeHeight > 1.0 ? (measuredTopChromeHeight + 8.0) : fallbackTopExtra)
            : 0.0
        let audioDockExtra: CGFloat = (hasLib && hasAmbientAudioDock) ? 56.0 : 0.0
        let floatingBottomExtra: CGFloat = (showShelfBar ? 124.0 : 0.0) + audioDockExtra
        let toastBottomPadding: CGFloat = {
            guard hasLib else { return 24.0 }
            let hudBase: CGFloat = isNonWall ? 20.0 : 64.0
            let shelfExtra: CGFloat = showShelfBar ? 110.0 : 0.0
            let audioExtra: CGFloat = hasAmbientAudioDock ? 56.0 : 0.0
            return hudBase + shelfExtra + audioExtra
        }()
        let showZoomSlider = appState.effectiveLayoutModeRaw != WallLayoutMode.list.rawValue
            && appState.lensState.resolvedLens != .audioStrip
        let animOn = appState.displayOptions.enableAnimations

        baseCanvasStage(
            totalTopInset: totalTopInset,
            floatingTopExtra: floatingTopExtra,
            floatingBottomExtra: floatingBottomExtra
        )
        .frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
        .onGeometryChange(for: CGFloat.self) { proxy in
            max(52.0, proxy.safeAreaInsets.top)
        } action: { nextTop in
            if abs(topSafeAreaInset - nextTop) > 0.5 {
                topSafeAreaInset = nextTop
            }
        }
        .troveOnChange(of: hasTopChrome) { _, visible in
            if !visible && measuredTopChromeHeight != 0.0 {
                measuredTopChromeHeight = 0.0
            }
        }
        .onReceive(
            AmbientAudioEngine.shared.$currentAssetId
                .map { $0 != nil }
                .removeDuplicates()
        ) { visible in
            if hasAmbientAudioDock != visible {
                hasAmbientAudioDock = visible
            }
        }
        // Top Floating Chrome (Measured VStack: optional Filter Bar + separated Status / Functional Context Band).
        // Mounted via `.overlay` + isolated `OverlayWidthScope` so width updates NEVER invalidate
        // `ContentView` / `SidebarView` / `InspectorView` / `MetalWallRepresentable` during live resize,
        // and filter / banner changes NEVER propagate minWidth to NavigationSplitView or .inspector.
        .overlay(alignment: .top) {
            if hasTopChrome {
                OverlayWidthScope(alignment: .top, horizontalInset: 28.0, quantizeStep: 16.0) { overlayAvailWidth in
                    VStack(spacing: 6) {
                        if showFilterVisible {
                            CollapsibleFilterGlassBar(
                                appState: appState,
                                availableWidth: overlayAvailWidth,
                                showSaveSmartFolderSheet: $showSaveSmartFolderSheet,
                                smartFolderDraftName: $smartFolderDraftName
                            )
                            .frame(maxWidth: .infinity, alignment: .top)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }

                        if hasContextBand {
                            unifiedTopContextBand(
                                hasLib: hasLib,
                                hasStatusAlertRow: hasStatusAlertRow,
                                hasImportPill: hasImportPill,
                                showCloudSyncTip: showCloudSyncTip,
                                activePersonScopeName: activePersonScopeName,
                                hasSearchOrModeStrip: hasSearchOrModeStrip,
                                hasActiveSpecializedLens: hasActiveSpecializedLens,
                                hasPassiveLensSuggestion: hasPassiveLensSuggestion,
                                availableWidth: overlayAvailWidth
                            )
                            .frame(maxWidth: .infinity, alignment: .top)
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 4)
                    .frame(maxWidth: .infinity, alignment: .top)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        ceil(proxy.size.height)
                    } action: { nextH in
                        if abs(measuredTopChromeHeight - nextH) > 1.0 {
                            measuredTopChromeHeight = nextH
                        }
                    }
                }
                .troveAnimation(
                    TroveMotion.panelReveal,
                    value: showFilterVisible,
                    enabled: animOn,
                    reduceMotion: reduceMotion
                )
            }
        }
        // Bottom Floating Shelf + Persistent Ambient Audio Audition Dock + Glass HUD
        .overlay(alignment: .bottomLeading) {
            CollapsedSidebarActivityPill(
                appState: appState,
                isSidebarCollapsed: columnVisibility == .detailOnly
            )
        }
        .overlay(alignment: .bottom) {
            if hasLib {
                VStack(spacing: 10) {
                    if showShelfBar {
                        ShelfTrayView(appState: appState)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }

                    AmbientAudioDockView(appState: appState)

                    if !isNonWall {
                        BottomFloatingHudView(
                            appState: appState,
                            hudState: appState.hudState,
                            layoutMode: appState.layoutMode,
                            showZoomSlider: showZoomSlider,
                            scope: appState.scope,
                            flatFolders: appState.writableFolders,
                            gapX: appState.displayOptions.gapX,
                            isWritable: appState.isWritable,
                            hudNamespace: bottomHudNS
                        )
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 14)
                .frame(maxWidth: .infinity, alignment: .bottom)
                .troveAnimation(
                    TroveMotion.panelReveal,
                    value: showShelfBar,
                    enabled: animOn,
                    reduceMotion: reduceMotion
                )
            }
        }
        // Interactive Toast Queue (clickable, hover-pause, inline Undo/View CTAs — ungated for Day-0 feedback)
        .overlay(alignment: .bottomTrailing) {
            if !appState.toastQueue.isEmpty {
                OverlayWidthScope(alignment: .bottomTrailing, horizontalInset: 36.0, quantizeStep: 32.0) { availW in
                    InteractiveToastQueueView(
                        appState: appState,
                        enableAnimations: animOn && !reduceMotion,
                        maxWidth: min(520.0, max(240.0, availW))
                    )
                    .padding(.horizontal, 18)
                    .padding(.bottom, toastBottomPadding)
                }
            }
        }
        // Library Indexing Spinner Pill (ungated for Day-0 opening feedback; top hydrating banner covers iCloud index hydration)
        .overlay {
            if appState.isLoadingLibrary && !appState.isHydratingLibraryIndex {
                HStack(spacing: 10) {
                    ProgressView()
                        .controlSize(.small)
                    Text(TroveL10n.t("banner.indexing_library", fallback: "正在索引资源库…"))
                        .font(.subheadline.weight(.medium))
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .troveGlassCapsule()
            }
        }
        // Floating Liquid Glass DSL v3 Syntax Assist & Live Completion Card (non-focus-stealing under toolbar search bar)
        .overlay(alignment: .topLeading) {
            if appState.showDSLAssistPopover && hasLib && appState.scope != .people && !appState.isSemanticInputActive {
                ZStack(alignment: .topLeading) {
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture {
                            appState.showDSLAssistPopover = false
                        }

                    DSLAssistPopoverView(appState: appState) {
                        appState.showDSLAssistPopover = false
                    }
                    .padding(.leading, 14)
                    .padding(.top, 6)
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
                .zIndex(46)
            }
        }
        // Full-Stage Review Overlays, Quick Jump Command Palette & Context-Aware Shortcut Cheat Sheet
        // Ordered bottom-to-top: Survey (52) -> Compare (54) -> Lightbox (58) -> QuickJump (64) -> Shortcuts (66)
        .overlay {
            ZStack {
                if let srvList = appState.surveyItemIndices {
                    SurveyOverlayView(appState: appState, itemIndices: srvList)
                        .transition(.opacity)
                        .zIndex(52)
                }

                if let cmpList = appState.compareItemIndices {
                    CompareOverlayView(appState: appState, itemIndices: cmpList)
                        .transition(.opacity)
                        .zIndex(54)
                }

                if let lbIdx = appState.lightboxItemIdx {
                    LightboxOverlayView(appState: appState, itemIdx: lbIdx)
                        .transition(.opacity)
                        .zIndex(58)
                }

                if appState.showQuickJump {
                    QuickJumpOverlay(appState: appState)
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                        .zIndex(64)
                }

                if appState.showShortcutCheatSheet {
                    ShortcutCheatSheetOverlay(appState: appState)
                        .transition(.opacity.combined(with: .scale(scale: 0.98)))
                        .zIndex(66)
                }
            }
            .troveAnimation(
                TroveMotion.panelReveal,
                value: appState.showQuickJump || appState.showShortcutCheatSheet,
                enabled: animOn,
                reduceMotion: reduceMotion
            )
        }
    }

    @ViewBuilder
    private func baseCanvasStage(
        totalTopInset: CGFloat,
        floatingTopExtra: CGFloat,
        floatingBottomExtra: CGFloat
    ) -> some View {
        ZStack {
            TroveGlassTokens.canvasBackground
                .ignoresSafeArea()

            if appState.libHandle == nil {
                welcomeView
            } else if appState.scope == .people {
                PeopleView(appState: appState)
                    .padding(.top, 8 + floatingTopExtra)
            } else if appState.scope == .moodboards {
                MoodboardCanvasView(appState: appState)
            } else if appState.matchedTotal == 0 && !appState.isLoadingLibrary {
                emptyQueryView
            } else if appState.lensState.resolvedLens == .audioStrip {
                SelectionAwareAudioStripHost(
                    appState: appState,
                    selectionState: appState.selectionState,
                    topContentInset: totalTopInset,
                    floatingTopExtra: floatingTopExtra,
                    floatingBottomExtra: floatingBottomExtra,
                    layoutRevision: appState.layoutRevision
                )
                .ignoresSafeArea(.container, edges: .top)
                .troveSoftTopScrollEdge()
            } else if appState.effectiveLayoutModeRaw == WallLayoutMode.list.rawValue {
                SelectionAwareListTableHost(
                    appState: appState,
                    selectionState: appState.selectionState,
                    topContentInset: totalTopInset,
                    floatingTopExtra: floatingTopExtra,
                    floatingBottomExtra: floatingBottomExtra,
                    layoutRevision: appState.layoutRevision
                )
                .ignoresSafeArea(.container, edges: .top)
                .troveSoftTopScrollEdge()
            } else {
                MetalWallRepresentable(
                    appState: appState,
                    topContentInset: totalTopInset,
                    floatingTopExtra: floatingTopExtra,
                    floatingBottomExtra: floatingBottomExtra,
                    layoutRevision: appState.layoutRevision,
                    selection: appState.selectedItemIndices,
                    primarySelectedIndex: appState.primarySelectedIndex,
                    displayOptions: appState.displayOptions,
                    appearanceMode: appState.appearanceMode,
                    collapsedGroupKeys: appState.collapsedGroupKeys
                )
                .ignoresSafeArea(.container, edges: .top)
                .troveSoftTopScrollEdge()
            }
        }
    }

    // MARK: - Separated Top Context Band (Status Alerts + Active Functional Strips, <= 2 Slim Rows)

    @ViewBuilder
    private func unifiedTopContextBand(
        hasLib: Bool,
        hasStatusAlertRow: Bool,
        hasImportPill: Bool,
        showCloudSyncTip: Bool,
        activePersonScopeName: String?,
        hasSearchOrModeStrip: Bool,
        hasActiveSpecializedLens: Bool,
        hasPassiveLensSuggestion: Bool,
        availableWidth: CGFloat
    ) -> some View {
        let maxBannerW = max(240.0, availableWidth)
        let hasActivePersonScope = activePersonScopeName != nil
        let compactModeDismissInStatusRow = hasStatusAlertRow && hasSearchOrModeStrip && (hasActiveSpecializedLens || hasActivePersonScope)

        VStack(spacing: 6) {
            if hasStatusAlertRow {
                if compactModeDismissInStatusRow {
                    HStack(spacing: 6) {
                        topStatusAlertRow(
                            hasLib: hasLib,
                            hasImportPill: hasImportPill,
                            showCloudSyncTip: false,
                            maxBannerW: max(220.0, maxBannerW - 140.0)
                        )
                        compactModeExitChips
                    }
                    .frame(maxWidth: maxBannerW)
                } else {
                    topStatusAlertRow(
                        hasLib: hasLib,
                        hasImportPill: hasImportPill,
                        showCloudSyncTip: showCloudSyncTip,
                        maxBannerW: maxBannerW
                    )
                }

                if let personName = activePersonScopeName {
                    PersonScopeContextStrip(
                        appState: appState,
                        faceEngine: appState.faceEngine,
                        personName: personName,
                        availableWidth: maxBannerW
                    )
                } else if hasActiveSpecializedLens {
                    WorkspaceLensContextStrip(
                        appState: appState,
                        lensState: appState.lensState,
                        maxWidth: maxBannerW
                    )
                } else if hasSearchOrModeStrip {
                    topSearchOrModeStrip(maxBannerW: maxBannerW)
                } else if hasPassiveLensSuggestion {
                    WorkspaceLensContextStrip(
                        appState: appState,
                        lensState: appState.lensState,
                        maxWidth: maxBannerW
                    )
                }
            } else if let personName = activePersonScopeName {
                PersonScopeContextStrip(
                    appState: appState,
                    faceEngine: appState.faceEngine,
                    personName: personName,
                    availableWidth: maxBannerW
                )
                if hasSearchOrModeStrip {
                    topSearchOrModeStrip(maxBannerW: maxBannerW)
                } else if hasActiveSpecializedLens {
                    WorkspaceLensContextStrip(
                        appState: appState,
                        lensState: appState.lensState,
                        maxWidth: maxBannerW
                    )
                }
            } else {
                if hasSearchOrModeStrip {
                    topSearchOrModeStrip(maxBannerW: maxBannerW)
                }
                if hasActiveSpecializedLens || (hasPassiveLensSuggestion && !hasSearchOrModeStrip) {
                    WorkspaceLensContextStrip(
                        appState: appState,
                        lensState: appState.lensState,
                        maxWidth: maxBannerW
                    )
                }
            }
        }
        .frame(maxWidth: maxBannerW)
    }

    @ViewBuilder
    private func topStatusAlertRow(
        hasLib: Bool,
        hasImportPill: Bool,
        showCloudSyncTip: Bool,
        maxBannerW: CGFloat
    ) -> some View {
        if hasLib && appState.isSafeModeActive {
            HStack(spacing: 8) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(TroveL10n.t("app.safe_mode.banner", fallback: "安全模式已启用 — 已跳过自动打开异常库并暂停后台索引"))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(title: TroveL10n.t("banner.safe_mode.exit_btn", fallback: "退出安全模式"), style: .accent, compact: true) {
                    appState.isSafeModeActive = false
                    appState.ingestManager.shouldAutoStartHTTP = true
                    appState.ingestManager.startIfNeeded()
                    appState.showToast(TroveL10n.t("banner.safe_mode.restored_toast", fallback: "已恢复正常模式"))
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true, tint: Color.orange.opacity(0.12))
            .accessibilityElement(children: .combine)
            .accessibilityLabel(TroveL10n.t("banner.safe_mode.a11y", fallback: "安全模式提示"))
        } else if hasLib && (appState.hasSyncConflict || !appState.cloudConflictVersions.isEmpty) {
            let conflictCount = max(1, appState.syncConflictFiles.count + appState.cloudConflictVersions.count)
            let conflictTooltip = appState.syncConflictFiles.isEmpty
                ? appState.readOnlyReasonMessage
                : TroveL10n.t("banner.sync_conflict.files_prefix", fallback: "冲突文件：\n") + appState.syncConflictFiles.prefix(8).joined(separator: "\n")
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.red)
                Text(TroveL10n.f("banner.sync_conflict.detail", fallback: "同步冲突只读保护：检测到 %d 处冲突，已暂停写入以防覆盖损坏库", conflictCount))
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(
                    title: TroveL10n.t("icloud.action.resolve_conflict", fallback: "检视并解决…"),
                    style: .destructive,
                    compact: true
                ) {
                    appState.openBatchSheet(.syncConflict)
                }
                .help(conflictTooltip)
                TroveGlassPillButton(title: TroveL10n.t("action.recheck", fallback: "重新检测"), style: .subtle, compact: true) {
                    appState.refreshWritableStatus()
                }
                .help(TroveL10n.t("banner.sync_conflict.recheck_help", fallback: "处理冲突副本后点击重新检测以恢复写入"))
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true, tint: Color.red.opacity(0.14))
            .overlay(
                Capsule()
                    .strokeBorder(Color.red.opacity(0.45), lineWidth: 1)
                    .allowsHitTesting(false)
            )
            .help(conflictTooltip)
            .accessibilityLabel(TroveL10n.t("banner.sync_conflict.a11y", fallback: "云同步冲突只读保护横幅"))
        } else if appState.isHydratingLibraryIndex {
            let hydrateTitle: String = {
                if case .hydratingIndex = appState.cloudSyncState {
                    return appState.cloudSyncState.label
                }
                return appState.readOnlyBannerShortTitle
            }()
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.mini)
                Text(hydrateTitle)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true, tint: Color.accentColor.opacity(0.10))
            .help(appState.readOnlyReasonMessage)
            .accessibilityLabel(TroveL10n.t("banner.icloud_hydrating.title", fallback: "正在从 iCloud 下载资源库索引"))
        } else if hasLib, let peer = appState.cloudSoftLeasePeer {
            HStack(spacing: 8) {
                Image(systemName: "lock.icloud.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(appState.readOnlyBannerShortTitle)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(title: TroveL10n.t("banner.icloud_lease.refresh", fallback: "刷新最新"), style: .subtle, compact: true) {
                    appState.refreshCloudStatus(silent: false)
                    appState.reloadLibrary()
                }
                .help(TroveL10n.f("banner.icloud_lease.refresh_help", fallback: "检查「%@」是否已关闭并同步最新索引", peer.hostName))
                TroveGlassPillButton(
                    title: TroveL10n.t("icloud.action.take_over_lease", fallback: "接管写入"),
                    style: .accent,
                    compact: true
                ) {
                    appState.takeOverCloudSoftLease()
                }
                .help(TroveL10n.t("banner.icloud_lease.takeover_help", fallback: "拉取最新目录并由本机接管编辑权"))
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true, tint: Color.orange.opacity(0.12))
            .help(appState.readOnlyReasonMessage)
            .accessibilityLabel(TroveL10n.t("banner.icloud_lease.a11y", fallback: "iCloud 多机写入保护提示"))
        } else if hasImportPill {
            ImportProgressGlassPill(importController: appState.importController, maxWidth: maxBannerW)
        } else if hasLib && appState.needsApplePhotosAuthorization {
            let isUndetermined = (appState.applePhotosAuthState == .notDetermined)
            let authHelp = TroveL10n.t(
                "apple_photos.banner.auth_help",
                fallback: "应用重新签名或权限被撤销后，macOS 会暂停「照片」访问权限。点按按钮重新授权或前往「系统设置 → 隐私与安全性 → 照片」开启 Trove，返回后将自动加载缩略图。"
            )
            HStack(spacing: 8) {
                Image(systemName: "photo.on.rectangle.angled")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.orange)
                Text(
                    isUndetermined
                        ? TroveL10n.t("apple_photos.banner.auth_needed", fallback: "需要系统「照片」访问权限以显示缩略图")
                        : TroveL10n.t("apple_photos.banner.auth_denied", fallback: "缺少系统「照片」访问权限，缩略图暂无法读取")
                )
                .font(.callout.weight(.medium))
                .lineLimit(1)
                .truncationMode(.tail)
                .layoutPriority(-1)
                TroveGlassPillButton(
                    title: isUndetermined
                        ? TroveL10n.t("apple_photos.banner.grant_btn", fallback: "授权访问")
                        : TroveL10n.t("apple_photos.banner.open_settings_btn", fallback: "打开系统设置…"),
                    style: .accent,
                    compact: true
                ) {
                    Task { @MainActor in
                        await appState.requestApplePhotosReauthorization()
                    }
                }
                .help(authHelp)
                TroveGlassPillButton(
                    title: TroveL10n.t("action.recheck", fallback: "重新检测"),
                    style: .subtle,
                    compact: true
                ) {
                    appState.refreshApplePhotosAuthorization(promptIfNotDetermined: false)
                }
                .help(TroveL10n.t("apple_photos.banner.recheck_help", fallback: "开启「照片」权限后点按重新检测以立即加载缩略图"))
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true, tint: Color.orange.opacity(0.12))
            .help(authHelp)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(TroveL10n.t("apple_photos.banner.a11y", fallback: "Apple 照片权限提示"))
        } else if hasLib && appState.isInPlaceOfflineReadOnly {
            HStack(spacing: 8) {
                Image(systemName: "externaldrive.badge.xmark")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.orange)
                Text(appState.readOnlyBannerShortTitle)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(
                    title: appState.isReconcilingInPlace
                        ? TroveL10n.t("banner.offline.scanning", fallback: "扫描中…")
                        : TroveL10n.t("banner.offline.rescan", fallback: "重新扫描"),
                    style: .subtle,
                    isDisabled: appState.isReconcilingInPlace,
                    compact: true
                ) {
                    Task {
                        _ = await appState.reconcileInPlaceLibrary(
                            changedPaths: [],
                            fullScan: true,
                            silent: false
                        )
                    }
                }
                .help(appState.readOnlyReasonMessage)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true)
            .accessibilityLabel(TroveL10n.t("banner.offline.a11y", fallback: "原位目录离线只读提示"))
        } else if hasLib && !appState.isWritable {
            HStack(spacing: 8) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.orange)
                Text(appState.readOnlyBannerShortTitle)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(title: TroveL10n.t("action.recheck", fallback: "重新检测"), style: .subtle, compact: true) {
                    appState.refreshWritableStatus()
                }
                .help(appState.readOnlyReasonMessage)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true)
            .help(appState.readOnlyReasonMessage)
            .accessibilityLabel(TroveL10n.t("banner.readonly.a11y", fallback: "资源库只读模式提示"))
        } else if showCloudSyncTip {
            HStack(spacing: 8) {
                Image(systemName: "icloud.and.arrow.up")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.t("banner.cloud_sync.tip_body", fallback: "检测到云同步盘目录，建议开启云同步安全模式以防 WAL 错位"))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(
                    title: TroveL10n.t("banner.cloud_sync.enable_safe", fallback: "开启安全模式"),
                    style: .accent,
                    compact: true
                ) {
                    appState.setSyncSafeMode(true)
                }
                TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 20, iconSize: 13, isCircular: true) {
                    dismissedCloudSyncTipPath = appState.libraryPath
                }
                .help(TroveL10n.t("banner.cloud_sync.dismiss_help", fallback: "本次会话不再提示"))
                .accessibilityLabel(TroveL10n.t("banner.cloud_sync.dismiss_a11y", fallback: "关闭云同步提示"))
            }
            .padding(.horizontal, 12)
            .frame(height: TroveGlassTokens.toolbarPillHeight)
            .frame(maxWidth: maxBannerW)
            .troveGlassCapsule(interactive: true)
        }
    }

    @ViewBuilder
    private func topSearchOrModeStrip(maxBannerW: CGFloat) -> some View {
        let hasSemantic = appState.isSemanticInputActive
        let hasSim = appState.activeSimilarityBanner != nil
        let hasPainter = appState.painterSourceItemIdx != nil
        let hasDSLCapsules = !hasSemantic
            && AppState.parseSearchDSLTokens(appState.searchText).contains(where: \.isStructuredOrNegated)

        VStack(spacing: 6) {
            if hasDSLCapsules {
                SearchDSLCapsuleStripView(appState: appState, maxWidth: maxBannerW)
            }
            if hasSemantic || hasSim || hasPainter {
                HStack(spacing: 8) {
                    if hasSemantic {
                        SemanticSearchFloatingBar(
                            appState: appState,
                            availableWidth: (hasSim || hasPainter) ? max(240.0, maxBannerW - 180.0) : maxBannerW
                        )
                    }
                    if let simMsg = appState.activeSimilarityBanner {
                        HStack(spacing: 8) {
                            Image(systemName: "sparkles")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                            Text(simMsg)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .layoutPriority(-1)
                            TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 20, iconSize: 13, isCircular: true) {
                                appState.clearSimilarityMode()
                            }
                            .help(TroveL10n.t("banner.similar.exit", fallback: "退出相似视图"))
                            .accessibilityLabel(TroveL10n.t("banner.similar.exit", fallback: "退出相似视图"))
                        }
                        .padding(.horizontal, 12)
                        .frame(height: TroveGlassTokens.toolbarPillHeight)
                        .troveGlassCapsule(interactive: true)
                    }
                    if hasPainter {
                        HStack(spacing: 8) {
                            Image(systemName: "paintbrush.fill")
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(Color.accentColor)
                            Text(
                                hasSemantic
                                    ? TroveL10n.t("toolbar.painter", fallback: "格式刷")
                                    : TroveL10n.t("banner.painter.active", fallback: "格式刷已启用 · 点按卡片复制评分与标签")
                            )
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                                .truncationMode(.tail)
                                .layoutPriority(-1)
                            TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 20, iconSize: 13, isCircular: true) {
                                appState.togglePainterSource(itemIdx: nil)
                            }
                            .help(TroveL10n.t("toolbar.painter.close", fallback: "关闭格式刷"))
                            .accessibilityLabel(TroveL10n.t("toolbar.painter.close", fallback: "关闭格式刷"))
                        }
                        .padding(.horizontal, 12)
                        .frame(height: TroveGlassTokens.toolbarPillHeight)
                        .troveGlassCapsule(interactive: true)
                    }
                }
                .frame(maxWidth: maxBannerW)
            }
        }
        .frame(maxWidth: maxBannerW)
    }

    @ViewBuilder
    private var compactModeExitChips: some View {
        HStack(spacing: 6) {
            if appState.isSemanticInputActive {
                HStack(spacing: 5) {
                    Image(systemName: "sparkle.magnifyingglass")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(TroveL10n.t("banner.semantic.chip", fallback: "语义搜图"))
                        .font(.system(size: 11.5, weight: .semibold))
                        .lineLimit(1)
                    TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 18, iconSize: 12, isCircular: true) {
                        appState.exitSemanticSearch()
                    }
                    .help(TroveL10n.t("banner.semantic.exit", fallback: "退出语义搜索"))
                    .accessibilityLabel(TroveL10n.t("banner.semantic.exit", fallback: "退出语义搜索"))
                }
                .padding(.horizontal, 9)
                .frame(height: 36)
                .troveGlassCapsule(interactive: true)
            }
            if appState.activeSimilarityBanner != nil {
                HStack(spacing: 5) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(TroveL10n.t("banner.similar.chip", fallback: "相似视图"))
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 18, iconSize: 12, isCircular: true) {
                        appState.clearSimilarityMode()
                    }
                    .help(TroveL10n.t("banner.similar.exit", fallback: "退出相似视图"))
                    .accessibilityLabel(TroveL10n.t("banner.similar.exit", fallback: "退出相似视图"))
                }
                .padding(.horizontal, 9)
                .frame(height: 36)
                .troveGlassCapsule(interactive: true)
            }
            if appState.painterSourceItemIdx != nil {
                HStack(spacing: 5) {
                    Image(systemName: "paintbrush.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text(TroveL10n.t("toolbar.painter", fallback: "格式刷"))
                        .font(.system(size: 11.5, weight: .medium))
                        .lineLimit(1)
                    TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 18, iconSize: 12, isCircular: true) {
                        appState.togglePainterSource(itemIdx: nil)
                    }
                    .help(TroveL10n.t("toolbar.painter.close", fallback: "关闭格式刷"))
                    .accessibilityLabel(TroveL10n.t("toolbar.painter.close", fallback: "关闭格式刷"))
                }
                .padding(.horizontal, 9)
                .frame(height: 36)
                .troveGlassCapsule(interactive: true)
            }
        }
        .fixedSize()
    }

    // MARK: - Day-0 Welcome Screen

    private var welcomeView: some View {
        ContentWelcomeView(
            appState: appState,
            isWelcomeDropTargeted: $isWelcomeDropTargeted,
            onHandleDrop: handleWelcomeDrop
        )
    }

    private func handleWelcomeDrop(providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || $0.hasItemConformingToTypeIdentifier(UTType.folder.identifier)
        }
        guard let first = matching.first else { return false }
        let typeId = first.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
            ? UTType.fileURL.identifier
            : UTType.folder.identifier

        first.loadItem(forTypeIdentifier: typeId, options: nil) { item, _ in
            var resolved: URL?
            if let url = item as? URL {
                resolved = url
            } else if let data = item as? Data, let str = String(data: data, encoding: .utf8) {
                resolved = URL(string: str)
            } else if let str = item as? String {
                resolved = URL(string: str)
            }
            guard let url = resolved, url.isFileURL else { return }
            let path = url.standardizedFileURL.path
            let detected = AppState.detectLibraryKind(path)
            var isDir: ObjCBool = false
            let isOrdinaryDir = FileManager.default.fileExists(atPath: path, isDirectory: &isDir) && isDir.boolValue
            let folderName = url.lastPathComponent
            Task { @MainActor in
                switch detected {
                case .troveManaged, .inPlaceFolder:
                    appState.openLibrary(path: path)
                case .eagleLegacy:
                    pendingDroppedEagleURL = url.standardizedFileURL
                case nil:
                    if isOrdinaryDir {
                        WorkspaceWindowManager.shared.pendingInPlaceMountPath = path
                        appState.showToast(TroveL10n.f("day0.drop.mount_toast", fallback: "已打开原位挂载向导，可将普通文件夹「%@」以零拷贝方式直连为工作区", folderName))
                        appState.openSetupWizard(.mountInPlace)
                    } else {
                        appState.showToast(TroveL10n.t("day0.drop.invalid_toast", fallback: "请拖入 .trovelib、Eagle .library 资源库包，或普通文件夹进行原位挂载"))
                    }
                }
            }
        }
        return true
    }

    // MARK: - Empty State

    @ViewBuilder
    private var emptyQueryView: some View {
        if appState.aliveCount == 0 && appState.scope != .trash {
            EmptyLibraryOnboardingView(appState: appState) { eagleURL in
                pendingDroppedEagleURL = eagleURL
            }
        } else if appState.isSemanticInputActive {
            SemanticEmptyStateView(
                appState: appState,
                aiModels: appState.aiModels,
                semanticEngine: appState.semanticEngine
            )
        } else {
            NormalSearchEmptyStateView(
                appState: appState,
                vision: appState.vision,
                fontLens: appState.fontLensState,
                videoLens: appState.videoLensState
            )
        }
    }

    // MARK: - Sort & Display Options Popover

    private func sortFieldDisplayTitle(_ field: SortField) -> String {
        switch field {
        case .color: return TroveL10n.t("model.cond.prop.color", fallback: "色彩")
        case .relevance: return TroveL10n.t("toolbar.sort.relevance_short", fallback: "相关度")
        default: return field.label
        }
    }

    private var sortAndDisplayPopover: some View {
        let fields = appState.isSemanticOrSimilarityActive ? SortField.allCases : SortField.standardCases
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(TroveL10n.t("toolbar.sort.section", fallback: "排序方式"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 2)

                ForEach(fields) { field in
                    SortPopoverRow(
                        title: sortFieldDisplayTitle(field),
                        isSelected: appState.videoShuffleSeed == nil && appState.watchSortOverride == nil && appState.sortField == field,
                        directionSymbol: appState.sortDirection.sfSymbol
                    ) {
                        appState.setSort(field: field)
                    }
                }

                ForEach(AppState.WatchSortOverride.allCases) { watchSort in
                    SortPopoverRow(
                        title: watchSort.label,
                        isSelected: appState.videoShuffleSeed == nil && appState.watchSortOverride == watchSort,
                        directionSymbol: appState.sortDirection.sfSymbol
                    ) {
                        appState.setWatchSort(watchSort)
                    }
                }
            }

            if appState.sortField == .random && appState.watchSortOverride == nil {
                TroveGlassDivider()
                TroveGlassPillButton(
                    title: TroveL10n.t("video.lens.shuffle.reroll", fallback: "重新随机洗牌"),
                    systemImage: "shuffle",
                    style: .subtle,
                    fillWidth: true,
                    compact: true
                ) {
                    appState.shuffleRandomSort()
                }
            }

            TroveGlassDivider()

            VStack(alignment: .leading, spacing: 8) {
                Text(TroveL10n.t("toolbar.sort.group_by", fallback: "分组依据"))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.secondary)

                Picker(TroveL10n.t("toolbar.sort.group_picker", fallback: "分组"), selection: Binding(
                    get: { appState.displayOptions.groupBy },
                    set: { next in
                        var u = appState.displayOptions
                        u.groupBy = next
                        appState.updateDisplayOptions(u, relayout: true)
                    }
                )) {
                    ForEach(GroupByMode.allCases) { g in
                        Text(g.label).tag(g)
                    }
                }
                .labelsHidden()
                .troveNoFocusRing()
            }
        }
        .padding(14)
        .frame(width: 244)
        .troveGlassPanel(edge: .floating)
    }
}

// MARK: - Top Bar Leading-Left Prominent Glass Search & Semantic Bar

private struct ToolbarGlassSearchBar: View {
    @ObservedObject var appState: AppState
    @ViewState private var isSearchFocused: Bool = false
    @ViewState private var isSemanticPillHovered: Bool = false

    var body: some View {
        let isPeopleOverview = (appState.scope == .people)
        let isSemantic = !isPeopleOverview && appState.isSemanticInputActive
        let isDisabled = appState.libHandle == nil
        let activeText = isPeopleOverview ? appState.peopleBrowseState.filterText : appState.searchText
        let textBinding: Binding<String> = isPeopleOverview
            ? $appState.peopleBrowseState.filterText
            : $appState.searchText
        let placeholderText: String = {
            if isPeopleOverview {
                return TroveL10n.t("people.search.placeholder", fallback: "筛选人物…")
            }
            if isSemantic {
                return TroveL10n.t("search.placeholder.semantic", fallback: "描述画面内容、风格或场景…")
            }
            return TroveL10n.t("search.placeholder.keyword", fallback: "搜索素材、标签或文字…")
        }()

        HStack(spacing: 6) {
            ZStack {
                if !isPeopleOverview && appState.isSemanticSearching {
                    ProgressView()
                        .controlSize(.mini)
                        .frame(width: 12, height: 12)
                } else {
                    Image(systemName: isSemantic ? "sparkle.magnifyingglass" : "magnifyingglass")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(isSemantic || isSearchFocused ? Color.accentColor : Color.secondary)
                }
            }
            .frame(width: 16, height: 16)

            TroveBorderlessSearchInput(
                text: textBinding,
                placeholder: placeholderText,
                font: .systemFont(ofSize: 12.5, weight: .regular),
                accessibilityLabelText: isPeopleOverview
                    ? TroveL10n.t("people.search.a11y", fallback: "筛选人物输入框")
                    : (isSemantic
                        ? TroveL10n.t("search.field.a11y_semantic", fallback: "语义搜图输入框")
                        : TroveL10n.t("search.field.a11y_keyword", fallback: "搜索素材输入框")),
                onFocusChange: { focused in
                    isSearchFocused = focused
                    if focused && !isPeopleOverview && !isSemantic && appState.libHandle != nil {
                        appState.showDSLAssistPopover = true
                    }
                },
                onSubmit: {
                    if isPeopleOverview { return }
                    if appState.isSemanticInputActive {
                        appState.runSemanticSearch()
                    } else {
                        appState.recordRecentSearch(appState.searchText)
                        appState.showDSLAssistPopover = false
                        appState.runQueryAndLayout()
                        appState.recordNavigationStateSnapshot(captureScrollAnchor: true)
                    }
                },
                onEscape: {
                    if isPeopleOverview {
                        if !appState.peopleBrowseState.filterText.isEmpty {
                            appState.peopleBrowseState.filterText = ""
                        } else {
                            NSApp.keyWindow?.makeFirstResponder(nil)
                        }
                        return
                    }
                    if appState.showDSLAssistPopover {
                        appState.showDSLAssistPopover = false
                        return
                    }
                    if !appState.searchText.isEmpty {
                        appState.searchText = ""
                    } else if appState.isSemanticInputActive {
                        appState.exitSemanticSearch()
                    } else {
                        NSApp.keyWindow?.makeFirstResponder(nil)
                    }
                }
            )
            .frame(minWidth: 0, maxWidth: .infinity)
            .disabled(isDisabled)

            // Fixed 16x16 clear slot prevents horizontal jitter when typing or clearing.
            ZStack {
                if !activeText.isEmpty {
                    let clearText = isPeopleOverview
                        ? TroveL10n.t("people.action.clear_filter", fallback: "清除筛选")
                        : TroveL10n.t("search.clear", fallback: "清空搜索")
                    Button {
                        if isPeopleOverview {
                            appState.peopleBrowseState.filterText = ""
                        } else {
                            appState.searchText = ""
                        }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(.tertiary)
                            .frame(width: 16, height: 16)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .troveNoFocusRing()
                    .accessibilityLabel(clearText)
                    .help(clearText)
                }
            }
            .frame(width: 16, height: 16)

            // Inline DSL syntax guide toggle button (when in keyword/DSL search mode)
            if !isPeopleOverview && !isSemantic {
                Button {
                    appState.showDSLAssistPopover.toggle()
                } label: {
                    Image(systemName: appState.showDSLAssistPopover ? "text.magnifyingglass" : "slider.horizontal.2.square")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(appState.showDSLAssistPopover ? Color.accentColor : Color.secondary)
                        .frame(width: 18, height: 18)
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .troveNoFocusRing()
                .disabled(isDisabled)
                .help(TroveL10n.t("dsl.v095.syntax_btn_help", fallback: "展开或收起搜索语法引导卡"))
                .accessibilityLabel(TroveL10n.t("dsl.v095.syntax_btn_help", fallback: "展开或收起搜索语法引导卡"))
            }

            // Inline one-click Semantic Search toggle pill (hidden on People overview where search filters people)
            if !isPeopleOverview {
                Button {
                    appState.toggleSearchMode()
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(TroveL10n.t("search.semantic_badge", fallback: "语义"))
                            .font(.system(size: 11, weight: isSemantic ? .semibold : .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(isSemantic ? Color.accentColor : Color.secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        isSemantic
                            ? TroveGlassTokens.rowSelectedFill
                            : (isSemanticPillHovered ? TroveGlassTokens.rowHoverFill : Color.clear),
                        in: Capsule()
                    )
                    .contentShape(Capsule())
                }
                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                .troveNoFocusRing()
                .disabled(isDisabled)
                .fixedSize()
                .onHover { isSemanticPillHovered = $0 }
                .troveMotion(TroveMotion.hover, value: isSemanticPillHovered, enabled: appState.displayOptions.enableAnimations)
                .help(
                    isSemantic
                        ? TroveL10n.t("search.semantic_toggle.exit_help", fallback: "退出语义搜图 (⇧⌘S)")
                        : TroveL10n.t("search.semantic_toggle.enter_help", fallback: "切换为语义搜图 — 按画面描述查找素材 (⇧⌘S)")
                )
                .accessibilityLabel(TroveL10n.t("search.semantic_toggle.a11y", fallback: "切换语义搜图"))
                .accessibilityAddTraits(isSemantic ? .isSelected : [])
            }
        }
        .padding(.leading, 11)
        .padding(.trailing, isPeopleOverview ? 9 : 5)
        .frame(width: 276, height: TroveGlassTokens.toolbarPillHeight)
        .troveGlassCapsule(interactive: true)
        .overlay(
            Capsule()
                .strokeBorder(
                    isSemantic
                        ? Color.accentColor.opacity(0.35)
                        : (isSearchFocused ? TroveGlassTokens.focusHairline : Color.clear),
                    lineWidth: 0.75
                )
                .allowsHitTesting(false)
        )
        .opacity(isDisabled ? 0.55 : 1.0)
        .troveMotion(TroveMotion.hover, value: isSearchFocused, enabled: appState.displayOptions.enableAnimations)
        .troveMotion(TroveMotion.subtleState, value: isSemantic, enabled: appState.displayOptions.enableAnimations)
    }
}

private struct SortPopoverRow: View {
    let title: String
    let isSelected: Bool
    let directionSymbol: String
    let action: () -> Void

    @ViewState private var isHovered: Bool = false

    var body: some View {
        Button(action: action) {
            HStack {
                Image(systemName: isSelected ? "checkmark" : "")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(Color.accentColor)
                    .frame(width: 14)
                Text(title)
                    .font(.callout)
                Spacer()
                if isSelected {
                    Image(systemName: directionSymbol)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                isSelected
                    ? TroveGlassTokens.rowSelectedFill
                    : (isHovered ? TroveGlassTokens.rowHoverFill : Color.clear),
                in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
        .troveNoFocusRing()
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }
}

private struct InspectorHostingWrapper<Content: View>: View {
    @ObservedObject var inspector: InspectorState
    let appState: AppState
    @ViewBuilder let content: () -> Content
    @ViewState private var legacyInspectorWidth: CGFloat = TroveGlassTokens.inspectorIdealWidth
    @ViewState private var dragStartWidth: CGFloat? = nil

    var body: some View {
        Group {
            if #available(macOS 14.0, *) {
                content()
                    .inspector(isPresented: $inspector.isPresented) {
                        InspectorView(appState: appState, inspector: inspector)
                    }
            } else {
                legacyInspectorLayout
            }
        }
        .troveOnChange(of: inspector.isPresented) { _, presented in
            if presented {
                appState.ensureInspectorPreviewLoadedIfNeeded()
            }
        }
    }

    private var legacyInspectorLayout: some View {
        HStack(spacing: 0) {
            content()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            if inspector.isPresented {
                ZStack {
                    Divider()
                    Color.clear
                        .frame(width: 7)
                        .contentShape(Rectangle())
                        .onHover { hovering in
                            if hovering {
                                NSCursor.resizeLeftRight.push()
                            } else {
                                NSCursor.pop()
                            }
                        }
                        .gesture(
                            DragGesture(minimumDistance: 1, coordinateSpace: .global)
                                .onChanged { val in
                                    if dragStartWidth == nil {
                                        dragStartWidth = legacyInspectorWidth
                                    }
                                    let base = dragStartWidth ?? legacyInspectorWidth
                                    legacyInspectorWidth = min(
                                        TroveGlassTokens.inspectorMaxWidth,
                                        max(TroveGlassTokens.inspectorMinWidth, base - val.translation.width)
                                    )
                                }
                                .onEnded { _ in
                                    dragStartWidth = nil
                                }
                        )
                }
                .frame(width: 7)
                InspectorView(appState: appState, inspector: inspector)
                    .frame(width: legacyInspectorWidth)
            }
        }
    }
}

private struct SelectionAwareAudioStripHost: View {
    let appState: AppState
    @ObservedObject var selectionState: SelectionState
    let topContentInset: CGFloat
    let floatingTopExtra: CGFloat
    let floatingBottomExtra: CGFloat
    let layoutRevision: UInt64

    var body: some View {
        AudioWaveformStripRepresentable(
            appState: appState,
            topContentInset: topContentInset,
            floatingTopExtra: floatingTopExtra,
            floatingBottomExtra: floatingBottomExtra,
            layoutRevision: layoutRevision,
            selection: selectionState.selectedItemIndices
        )
    }
}

private struct SelectionAwareListTableHost: View {
    let appState: AppState
    @ObservedObject var selectionState: SelectionState
    let topContentInset: CGFloat
    let floatingTopExtra: CGFloat
    let floatingBottomExtra: CGFloat
    let layoutRevision: UInt64

    var body: some View {
        NativeListTableRepresentable(
            appState: appState,
            topContentInset: topContentInset,
            floatingTopExtra: floatingTopExtra,
            floatingBottomExtra: floatingBottomExtra,
            layoutRevision: layoutRevision,
            selection: selectionState.selectedItemIndices
        )
    }
}

private struct ToolbarMoreMenuView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var selectionState: SelectionState
    @ObservedObject private var windowManager = WorkspaceWindowManager.shared
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Menu {
            Menu {
                Button { appState.openLibraryManager() } label: {
                    Label(TroveL10n.t("menu.manage_libraries", fallback: "管理资源库…"), systemImage: "books.vertical")
                }
                Divider()
                Button { appState.openSetupWizard(.create) } label: {
                    Label(TroveL10n.t("toolbar.menu.new_lib", fallback: "新建资源库…"), systemImage: "plus.rectangle.on.folder")
                }
                Button { appState.openSetupWizard(.mountInPlace) } label: {
                    Label(TroveL10n.t("toolbar.menu.mount_folder", fallback: "挂载本地文件夹…"), systemImage: "folder.badge.gearshape")
                }
                Button { appState.openSetupWizard(.mountApplePhotos) } label: {
                    Label(TroveL10n.t("toolbar.menu.mount_apple_photos", fallback: "挂载 Apple 照片…"), systemImage: "photo.on.rectangle.angled")
                }
                if appState.libHandle != nil && appState.libraryKind == .troveManaged && !appState.isApplePhotosLibrary {
                    Button { appState.showApplePhotosImportSheet = true } label: {
                        Label(TroveL10n.t("toolbar.menu.import_apple_photos", fallback: "从 Apple 照片导入相簿…"), systemImage: "square.and.arrow.down.on.square")
                    }
                    .disabled(!appState.isWritable)
                }
                Button {
                    let preselect = (appState.libHandle != nil && appState.libraryKind == .eagleLegacy) ? appState.libraryPath : nil
                    appState.openSetupWizard(.migrate(preselectedSource: preselect))
                } label: {
                    Label(TroveL10n.t("toolbar.menu.migrate_eagle", fallback: "从 Eagle 迁移…"), systemImage: "arrow.triangle.2.circlepath")
                }
                Button { appState.openLibraryPanel() } label: {
                    Label(TroveL10n.t("menu.open_library", fallback: "打开资源库…"), systemImage: "folder.badge.plus")
                }
                if !appState.recentLibraries.isEmpty {
                    Menu(TroveL10n.t("toolbar.menu.recent", fallback: "最近打开")) {
                        let orderedRecents = appState.recentLibraries.filter(\.pinned)
                            + appState.recentLibraries.filter { !$0.pinned }
                        ForEach(orderedRecents.prefix(12)) { rec in
                            let badge = rec.isApplePhotos
                                ? TroveL10n.t("libmgr.badge.apple_photos", fallback: "Apple 照片")
                                : rec.resolvedKind.badgeLabel
                            Button("\(rec.name) · \(badge) (\(rec.itemCount))") {
                                appState.openLibrary(path: rec.path)
                            }
                        }
                        if appState.recentLibraries.count > 12 {
                            Divider()
                            Button(TroveL10n.t("menu.manage_libraries", fallback: "管理资源库…")) {
                                appState.openLibraryManager()
                            }
                        }
                    }
                }
                Divider()
                Button { appState.importFilesPanel() } label: {
                    Label(TroveL10n.t("menu.import_files", fallback: "导入文件或文件夹…"), systemImage: "square.and.arrow.down")
                }
                .disabled(appState.libHandle == nil || !appState.isWritable)
                Button {
                    guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return }
                    if selectionState.selectedItemIndices.isEmpty && !appState.shelfItemIds.isEmpty {
                        appState.openExportSheet(itemIds: appState.shelfItemIds)
                    } else {
                        appState.openExportSheet()
                    }
                } label: {
                    Label(TroveL10n.t("menu.export_assets", fallback: "导出选中素材…"), systemImage: "square.and.arrow.up")
                }
                .disabled(
                    PrivacyVaultController.shared.isPrivacyShieldActive
                        || appState.libHandle == nil
                        || (selectionState.selectedItemIndices.isEmpty && appState.shelfItemIds.isEmpty)
                        || appState.isInPlaceOfflineReadOnly
                )
                Button { appState.triggerPasteFromClipboard() } label: {
                    Label(TroveL10n.t("toolbar.menu.paste", fallback: "粘贴剪贴板素材"), systemImage: "doc.on.clipboard")
                }
                .disabled(appState.libHandle == nil || !appState.isWritable)
            } label: {
                Label(TroveL10n.t("toolbar.menu.lib_files", fallback: "资源库与文件"), systemImage: "folder")
            }

            Button {
                appState.newFolderParentId = nil
                appState.newFolderNameDraft = ""
                appState.showNewFolderSheet = true
            } label: {
                Label(
                    appState.isInPlaceLibrary
                        ? TroveL10n.t("toolbar.menu.new_vcol", fallback: "新建虚拟合集…")
                        : TroveL10n.t("toolbar.menu.new_folder", fallback: "新建文件夹…"),
                    systemImage: "folder.badge.plus"
                )
            }
            .disabled(appState.libHandle == nil || !appState.isWritable)

            Divider()

            Button { appState.openQuickJump(mode: .standard) } label: {
                Label(TroveL10n.t("toolbar.menu.quick_jump", fallback: "快速跳转… (⌘K)"), systemImage: "command")
            }
            .disabled(appState.libHandle == nil)

            Button { appState.showShortcutCheatSheet.toggle() } label: {
                Label(TroveL10n.t("shortcuts.v095.menu_item", fallback: "语境快捷键指南… (⌘/)"), systemImage: "keyboard")
            }

            Button { appState.setScope(.moodboards) } label: {
                Label(TroveL10n.termMoodboard, systemImage: "rectangle.3.group")
            }
            .disabled(appState.libHandle == nil)

            Button { appState.togglePainterSource(itemIdx: nil) } label: {
                Label(
                    appState.painterSourceItemIdx != nil
                        ? TroveL10n.t("toolbar.painter.close", fallback: "关闭格式刷")
                        : TroveL10n.t("toolbar.painter", fallback: "格式刷"),
                    systemImage: appState.painterSourceItemIdx != nil ? "paintbrush.fill" : "paintbrush"
                )
            }
            .disabled(appState.libHandle == nil || (!appState.isWritable && appState.painterSourceItemIdx == nil))

            Menu {
                Button { appState.openBatchSheet(.tagManager) } label: {
                    Label("\(TroveL10n.termTagManager)…", systemImage: "tag.fill")
                }
                .disabled(appState.libHandle == nil)
                Button { appState.showSmartRulesSheet = true } label: {
                    Label("\(TroveL10n.termManualRules)…", systemImage: "wand.and.stars")
                }
                .disabled(appState.libHandle == nil)
                Button { appState.openBatchSheet(.smartFolderEditor(editingId: nil)) } label: {
                    Label(TroveL10n.t("toolbar.menu.new_smart_folder", fallback: "新建智能文件夹…"), systemImage: "sparkles.rectangle.stack")
                }
                .disabled(appState.libHandle == nil || !appState.isWritable)
                Button { appState.openBatchSheet(.batchRename) } label: {
                    Label(TroveL10n.t("menu.batch_rename", fallback: "批量重命名…"), systemImage: "pencil.and.list.clipboard")
                }
                .disabled(appState.libHandle == nil || !appState.isWritable || selectionState.selectedItemIndices.isEmpty)
                Button { appState.openBatchSheet(.duplicates) } label: {
                    Label(TroveL10n.t("toolbar.menu.find_dups", fallback: "查找重复与相似素材…"), systemImage: "doc.on.doc")
                }
                .disabled(appState.libHandle == nil)
            } label: {
                Label(TroveL10n.t("toolbar.menu.organize", fallback: "整理与批量工具"), systemImage: "square.stack.3d.up")
            }

            Menu {
                Button {
                    let seedPath = appState.libraryPath.isEmpty ? nil : appState.libraryPath
                    _ = WorkspaceWindowManager.shared.openNewWindow(libraryPath: seedPath)
                } label: {
                    Label(TroveL10n.t("menu.new_window", fallback: "新建独立窗口"), systemImage: "macwindow.badge.plus")
                }
                Button {
                    WorkspaceWindowManager.shared.openLibraryInNewWindowPanel()
                } label: {
                    Label(TroveL10n.t("menu.open_library_new_window", fallback: "在新窗口打开资源库…"), systemImage: "folder.badge.plus")
                }
                Button {
                    appState.toggleFloatingMoodboard()
                } label: {
                    Label(TroveL10n.t("menu.floating_moodboard", fallback: "悬浮置顶参考板"), systemImage: "pin")
                }
                .disabled(appState.libHandle == nil)
                Divider()
                Button(TroveL10n.t("toolbar.menu.stage_lightbox", fallback: "副屏灯箱")) {
                    WorkspaceWindowManager.shared.prepareDetachedLightbox(for: appState)
                    openWindow(id: "detached-stage", value: DetachedStageRequest(kind: .lightbox))
                }
                .disabled(appState.libHandle == nil || (appState.lightboxItemIdx == nil && selectionState.primarySelectedIndex == nil && WorkspaceWindowManager.shared.detachedLightboxItemIdx == nil))
                Button(TroveL10n.t("toolbar.menu.stage_compare", fallback: "副屏对比审片")) {
                    WorkspaceWindowManager.shared.prepareDetachedCompare(for: appState)
                    openWindow(id: "detached-stage", value: DetachedStageRequest(kind: .compare))
                }
                .disabled(appState.libHandle == nil || (appState.compareItemIndices == nil && selectionState.selectedItemIndices.isEmpty && (WorkspaceWindowManager.shared.detachedCompareIndices?.isEmpty ?? true)))
                Button(TroveL10n.t("toolbar.menu.stage_moodboard", fallback: "副屏情绪板")) {
                    openWindow(id: "detached-stage", value: DetachedStageRequest(kind: .moodboard))
                }
                .disabled(appState.libHandle == nil)
                Divider()
                Button {
                    windowManager.toggleDetachedStageFollowSelection()
                } label: {
                    Label(
                        TroveL10n.t("detached.v095.follow_menu", fallback: "副屏跟随主墙选区"),
                        systemImage: windowManager.detachedStageFollowsSelection ? "checkmark" : "link"
                    )
                }
            } label: {
                Label(TroveL10n.t("toolbar.menu.windows", fallback: "副屏与多窗口"), systemImage: "macwindow.on.rectangle")
            }

            Divider()

            Button { appState.openSettings(tab: .ingest) } label: {
                Label(TroveL10n.t("menu.ingest_and_mcp", fallback: "采集与监控设置…"), systemImage: "antenna.radiowaves.left.and.right")
            }

            Button { appState.openSettings(tab: .mcp) } label: {
                Label(TroveL10n.t("menu.mcp_settings", fallback: "MCP 与 AI 接入设置…"), systemImage: "terminal")
            }

            Menu {
                Button { appState.openBatchSheet(.maintenance) } label: {
                    Label(TroveL10n.t("toolbar.menu.maintenance", fallback: "库快照与缺失文件修复…"), systemImage: "wrench.and.screwdriver")
                }
                .disabled(appState.libHandle == nil)
                if !appState.isInPlaceLibrary {
                    Button(role: .destructive) {
                        TroveBatchConfirm.confirmAndEmptyTrash(appState: appState)
                    } label: {
                        Label(TroveL10n.t("term.empty_trash", fallback: "清空废纸篓…"), systemImage: "trash.slash")
                    }
                    .disabled(appState.libHandle == nil || !appState.isWritable || appState.deletedCount == 0)
                } else {
                    Button { appState.triggerInPlaceRescan() } label: {
                        Label(
                            appState.isReconcilingInPlace
                                ? TroveL10n.t("toolbar.menu.reconciling", fallback: "正在扫描对账…")
                                : TroveL10n.t("toolbar.menu.reconcile_now", fallback: "立即扫描对账"),
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                    }
                    .disabled(appState.libHandle == nil || appState.isReconcilingInPlace)
                }
                Button { appState.reloadLibrary() } label: {
                    Label(TroveL10n.t("toolbar.menu.reload", fallback: "刷新资源库"), systemImage: "arrow.clockwise")
                }
                .disabled(appState.libHandle == nil)
                Divider()
                Button { appState.undoLast() } label: {
                    Label(appState.undoMenuTitle, systemImage: "arrow.uturn.backward")
                }
                .disabled(appState.libHandle == nil || !appState.isWritable || !appState.canUndo)
                if appState.supportsRedo {
                    Button { appState.redoLast() } label: {
                        Label(appState.redoMenuTitle, systemImage: "arrow.uturn.forward")
                    }
                    .disabled(appState.libHandle == nil || !appState.isWritable || !appState.canRedo)
                }
                Divider()
                Button {
                    TroveDiagnostics.shared.presentExportDiagnosticsPanel(appState: appState)
                } label: {
                    Label(TroveL10n.t("menu.export_diagnostics", fallback: "导出脱敏诊断包…"), systemImage: "stethoscope")
                }
            } label: {
                Label(TroveL10n.t("toolbar.menu.maint_undo", fallback: "维护与撤销"), systemImage: "wrench.and.screwdriver")
            }
        } label: {
            Label(TroveL10n.t("toolbar.more", fallback: "更多"), systemImage: "ellipsis.circle")
        }
        .help(TroveL10n.t("toolbar.more.help", fallback: "更多操作"))
        .accessibilityLabel(TroveL10n.t("toolbar.more.a11y", fallback: "更多操作菜单"))
        .troveNoFocusRing()
        .transaction { $0.animation = nil }
    }
}

/// Isolated width reader mounted inside `.overlay` so live sidebar/inspector resize animations
/// never invalidate `ContentView`, `SidebarView`, `InspectorView`, or `MetalWallRepresentable`.
/// Measures `Color.clear` (zero feedback loop, passes hits through) and quantizes downward so
/// overlays never overestimate width or clip.
private struct OverlayWidthScope<Content: View>: View {
    let alignment: Alignment
    let horizontalInset: CGFloat
    var quantizeStep: CGFloat = 16.0
    @ViewBuilder let content: (CGFloat) -> Content
    @ViewState private var quantizedWidth: CGFloat = 800.0

    var body: some View {
        Color.clear
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .onGeometryChange(for: CGFloat.self) { proxy in
                let w = proxy.size.width
                guard w > 10 else { return 800.0 }
                return floor(w / quantizeStep) * quantizeStep
            } action: { nextW in
                if quantizedWidth != nextW {
                    quantizedWidth = nextW
                }
            }
            .overlay(alignment: alignment) {
                content(max(320.0, quantizedWidth - horizontalInset))
            }
    }
}

private struct WelcomeAdaptiveCardsScope<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @ViewState private var isCompact: Bool = false

    var body: some View {
        content(isCompact)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: Bool.self) { proxy in
                proxy.size.width > 10 && proxy.size.width < 620.0
            } action: { nextCompact in
                if isCompact != nextCompact {
                    isCompact = nextCompact
                }
            }
    }
}

private struct NormalSearchEmptyStateView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var vision: VisionIntelligence
    @ObservedObject var fontLens: FontLensState
    @ObservedObject var videoLens: VideoLensState
    @ViewState private var isDropTargeted: Bool = false

    private var isPersonScope: Bool {
        if case .person = appState.scope { return true }
        return false
    }

    private var activeFolderIdForDrop: String? {
        if case .folder(let fid) = appState.scope { return fid }
        return nil
    }

    private var isReadOnlyPhysicalInPlaceFolder: Bool {
        guard appState.libraryKind == .inPlaceFolder, let fid = activeFolderIdForDrop else { return false }
        return appState.flatFolders.first(where: { $0.id == fid })?.isPhysicalFS == true
    }

    private var acceptsCanvasFileDrop: Bool {
        switch appState.scope {
        case .folder, .inbox, .all:
            return true
        default:
            return false
        }
    }

    private func emptyScopeDescriptor(hasActiveSearchOrFilter: Bool) -> (title: String, symbol: String, description: String) {
        if hasActiveSearchOrFilter {
            return (
                TroveL10n.t("empty.search.title", fallback: "没有匹配的素材"),
                "magnifyingglass",
                TroveL10n.t("empty.search.desc", fallback: "尝试调整搜索关键词或清除当前筛选条件。")
            )
        }
        switch appState.scope {
        case .folder:
            if isReadOnlyPhysicalInPlaceFolder {
                return (
                    TroveL10n.t("empty.folder.title", fallback: "此文件夹为空"),
                    "folder",
                    TroveL10n.t("empty.folder.desc_physical", fallback: "该物理磁盘目录目前没有可索引素材；拖入文件可导入原位工作区，或在 Finder 添加文件后扫描对账。")
                )
            }
            return (
                TroveL10n.t("empty.folder.title", fallback: "此文件夹为空"),
                "folder",
                appState.isWritable
                    ? TroveL10n.t("empty.folder.desc_drop", fallback: "将文件或文件夹拖放至此即可直接导入，或把其他视图的素材拖到侧边栏归类。")
                    : appState.readOnlyReasonMessage
            )
        case .trash:
            return (
                appState.isInPlaceLibrary
                    ? TroveL10n.t("empty.trash.inplace_title", fallback: "暂无已隐藏素材")
                    : TroveL10n.t("empty.trash.title", fallback: "废纸篓为空"),
                appState.trashScopeSymbol,
                appState.isInPlaceLibrary
                    ? TroveL10n.t("empty.trash.inplace_desc", fallback: "从索引隐藏的原位素材会集中显示在此处，随时可一键还原。")
                    : TroveL10n.t("empty.trash.desc", fallback: "移入废纸篓的素材会暂存于此，清空前均可还原。")
            )
        case .inbox:
            return (
                TroveL10n.t("empty.inbox.title", fallback: "收件箱已清空"),
                "tray",
                TroveL10n.t("empty.inbox.desc", fallback: "所有素材均已完成归类、审片或评分；拖入新文件可快速入库。")
            )
        case .triagePick:
            return (
                TroveL10n.t("empty.pick.title", fallback: "暂无精选素材"),
                "checkmark.circle",
                TroveL10n.t("empty.pick.desc", fallback: "在图库或灯箱中按 P，或将素材拖到侧边栏「精选」即可标记。")
            )
        case .triageReject:
            return (
                TroveL10n.t("empty.reject.title", fallback: "暂无淘汰素材"),
                "xmark.circle",
                TroveL10n.t("empty.reject.desc", fallback: "在图库或灯箱中按 X，或将素材拖到侧边栏「淘汰」即可标记。")
            )
        case .unfiled:
            return (
                TroveL10n.t("empty.unfiled.title", fallback: "暂无未分类素材"),
                "tray",
                TroveL10n.t("empty.unfiled.desc", fallback: "当前资源库中的所有素材均已归入至少一个文件夹。")
            )
        case .untagged:
            return (
                TroveL10n.t("empty.untagged.title", fallback: "暂无无标签素材"),
                "tag.slash",
                TroveL10n.t("empty.untagged.desc", fallback: "当前资源库中的所有素材均已打上标签。")
            )
        case .stacks:
            return (
                TroveL10n.t("empty.stacks.title", fallback: "暂无叠放组"),
                "square.stack.3d.up",
                TroveL10n.t("empty.stacks.desc", fallback: "在图库选中多张关联素材并按 ⌘G 即可创建叠放组。")
            )
        case .cloudOnly:
            return (
                TroveL10n.t("empty.cloud_only.title", fallback: "暂无仅云端占位素材"),
                "icloud.and.arrow.down",
                TroveL10n.t("empty.cloud_only.desc", fallback: "当前资源库中的素材原文件均已在本地可用。")
            )
        case .missing:
            return (
                TroveL10n.t("empty.missing.title", fallback: "暂无缺失文件"),
                "checkmark.shield",
                TroveL10n.t("empty.missing.desc", fallback: "所有已索引素材的磁盘路径均完整有效。")
            )
        case .tag(let tagName):
            return (
                TroveL10n.f("empty.tag.title_fmt", fallback: "标签 #%@ 下暂无素材", tagName),
                "number",
                TroveL10n.t("empty.tag.desc", fallback: "将素材拖到侧边栏对应标签上即可快速批量打标。")
            )
        case .smartFolder:
            return (
                TroveL10n.t("empty.smart_folder.title", fallback: "暂无符合条件的素材"),
                "sparkles.rectangle.stack",
                TroveL10n.t("empty.smart_folder.desc", fallback: "右键侧边栏智能文件夹可调整筛选规则。")
            )
        default:
            return (
                TroveL10n.t("empty.scope.title", fallback: "当前视图暂无素材"),
                "photo.on.rectangle.angled",
                TroveL10n.t("empty.scope.desc", fallback: "可切换其他分类，或导入新素材到当前资源库。")
            )
        }
    }

    private func handleCanvasFileDrop(providers: [NSItemProvider]) -> Bool {
        guard acceptsCanvasFileDrop else { return false }
        guard !PrivacyVaultController.shared.isPrivacyShieldActive else { return false }
        guard appState.isWritable else {
            appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
            return false
        }
        let matching = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || $0.hasItemConformingToTypeIdentifier(UTType.folder.identifier)
        }
        guard !matching.isEmpty else { return false }

        let targetFolderId: String? = isReadOnlyPhysicalInPlaceFolder ? nil : activeFolderIdForDrop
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
                appState.importExternalURLs(urls, targetFolderId: targetFolderId, preserveFolderStructure: true)
            }
        }
        return true
    }

    var body: some View {
        let trimmedSearch = appState.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let isVideoLensFilterEffective = (appState.lensState.resolvedLens == .videoWall) && videoLens.isAnyFilterActive
        let isFontLensFilterEffective = (appState.lensState.resolvedLens == .fontTryoutWall) && fontLens.hasActiveFontFilters
        let hasActiveSearchOrFilter = !appState.searchText.isEmpty
            || appState.filters.isActive
            || appState.cloudFilterMode != .all
            || isVideoLensFilterEffective
            || isFontLensFilterEffective
        let desc = emptyScopeDescriptor(hasActiveSearchOrFilter: hasActiveSearchOrFilter)
        let showDropHighlight = isDropTargeted && acceptsCanvasFileDrop && appState.isWritable

        TroveEmptyStateView {
            Label(desc.title, systemImage: desc.symbol)
        } description: {
            Text(desc.description)
        } actions: {
            HStack(spacing: 8) {
                if hasActiveSearchOrFilter {
                    Button(TroveL10n.t("empty.search.clear_btn", fallback: "清除搜索与筛选")) {
                        let hadSearch = !appState.searchText.isEmpty
                        appState.filters.clear()
                        fontLens.resetFilters()
                        if videoLens.isAnyFilterActive {
                            let savedCb = videoLens.onFiltersChanged
                            videoLens.onFiltersChanged = nil
                            videoLens.resetFilters()
                            videoLens.onFiltersChanged = savedCb
                        }
                        if appState.cloudFilterMode != .all {
                            appState.setCloudFilterMode(.all)
                        }
                        if hadSearch {
                            appState.searchText = ""
                        } else {
                            appState.runQueryAndLayout()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .troveNoFocusRing()

                    if isPersonScope {
                        Button(TroveL10n.t("people.action.all_people", fallback: "返回全部人物")) {
                            appState.navigateToPeopleOverview()
                        }
                        .buttonStyle(.bordered)
                        .troveNoFocusRing()
                    }
                } else if isPersonScope {
                    Button(TroveL10n.t("people.action.all_people", fallback: "返回全部人物")) {
                        appState.navigateToPeopleOverview()
                    }
                    .buttonStyle(.borderedProminent)
                    .troveNoFocusRing()
                } else {
                    if acceptsCanvasFileDrop && appState.isWritable {
                        Button {
                            appState.importFilesPanel()
                        } label: {
                            Label(TroveL10n.t("empty.folder.import_btn", fallback: "导入文件…"), systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.borderedProminent)
                        .troveNoFocusRing()
                    }
                    if appState.scope != .all {
                        if acceptsCanvasFileDrop && appState.isWritable {
                            Button(TroveL10n.t("empty.search.back_all_assets", fallback: "返回全部素材")) {
                                appState.setScope(.all)
                            }
                            .buttonStyle(.bordered)
                            .troveNoFocusRing()
                        } else {
                            Button(TroveL10n.t("empty.search.back_all_assets", fallback: "返回全部素材")) {
                                appState.setScope(.all)
                            }
                            .buttonStyle(.borderedProminent)
                            .troveNoFocusRing()
                        }
                    }
                }

                if !trimmedSearch.isEmpty {
                    if appState.extendedMeta.ocrCache.isEmpty {
                        if vision.isIndexingOCR {
                            Button {
                                vision.cancelOCR()
                            } label: {
                                HStack(spacing: 6) {
                                    ProgressView()
                                        .controlSize(.mini)
                                    Text(TroveL10n.t("empty.search.pause_ocr", fallback: "暂停图内文字扫描"))
                                }
                            }
                            .buttonStyle(.bordered)
                            .troveNoFocusRing()
                            .help(TroveL10n.t("empty.search.pause_ocr_help", fallback: "暂停扫描并保留已识别文字"))
                        } else {
                            Button {
                                vision.runOCR(appState: appState, allLibrary: true)
                            } label: {
                                Label(TroveL10n.t("empty.search.run_ocr", fallback: "扫描图内文字 (OCR)"), systemImage: "text.viewfinder")
                            }
                            .buttonStyle(.bordered)
                            .troveNoFocusRing()
                        }
                    }

                    Button {
                        appState.triggerSemanticSearch(query: trimmedSearch)
                    } label: {
                        Label(TroveL10n.t("empty.search.try_semantic", fallback: "尝试语义搜图"), systemImage: "sparkle.magnifyingglass")
                    }
                    .buttonStyle(.bordered)
                    .troveNoFocusRing()
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay {
            if showDropHighlight {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.accentColor.opacity(0.75), style: StrokeStyle(lineWidth: 2, dash: [8, 5]))
                    .background(
                        RoundedRectangle(cornerRadius: 16, style: .continuous)
                            .fill(Color.accentColor.opacity(0.06))
                    )
                    .padding(18)
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL, .folder], isTargeted: $isDropTargeted) { providers in
            handleCanvasFileDrop(providers: providers)
        }
    }
}

private struct SemanticEmptyStateView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var aiModels: AIModelManager
    @ObservedObject var semanticEngine: SemanticSearchEngine

    var body: some View {
        let download = aiModels.downloadProgress
        let siglipSizeMB = AIModelManager.spec(for: AIModelManager.semanticSigLIP2Id)?.approxSizeMB ?? 785

        TroveEmptyStateView {
            if !aiModels.isSemanticReady {
                Label(
                    download.isActive
                        ? TroveL10n.t("empty.semantic.installing_title", fallback: "正在安装语义搜图模型")
                        : TroveL10n.t("empty.semantic.no_model_title", fallback: "尚未安装语义搜图模型"),
                    systemImage: download.isActive ? "arrow.down.circle" : "sparkle.magnifyingglass"
                )
            } else if semanticEngine.indexedCount == 0 {
                Label(
                    semanticEngine.isBuilding
                        ? TroveL10n.t("empty.semantic.indexing_title", fallback: "正在建立语义索引")
                        : TroveL10n.t("empty.semantic.no_index_title", fallback: "尚未建立语义索引"),
                    systemImage: "sparkle.magnifyingglass"
                )
            } else {
                Label(TroveL10n.t("empty.semantic.no_results_title", fallback: "未找到相关素材"), systemImage: "sparkle.magnifyingglass")
            }
        } description: {
            if !aiModels.isSemanticReady {
                if download.isActive {
                    VStack(spacing: 8) {
                        Text(download.friendlyPhaseTitle)
                        if download.totalBytes > 0 && !download.isOptimizingStage {
                            ProgressView(value: download.fraction)
                                .progressViewStyle(.linear)
                                .controlSize(.small)
                                .frame(width: 220)
                        } else {
                            ProgressView()
                                .progressViewStyle(.linear)
                                .controlSize(.small)
                                .frame(width: 220)
                        }
                        HStack(spacing: 8) {
                            if download.totalBytes > 0 && !download.isOptimizingStage {
                                Text("\(Int((download.fraction * 100).rounded()))%")
                                    .monospacedDigit()
                            }
                            if let queueText = download.queueStatusText {
                                Text(TroveL10n.f("empty.semantic.queue_fmt", fallback: "队列 %@", queueText))
                                    .monospacedDigit()
                            }
                            if download.speedMBps > 0.05 && !download.isOptimizingStage {
                                Text(String(format: "%.1f MB/s", download.speedMBps))
                                    .monospacedDigit()
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                } else {
                    Text(TroveL10n.t("empty.semantic.no_model_desc", fallback: "安装本地语义模型后，即可通过画面描述快速查找素材。"))
                }
            } else if semanticEngine.indexedCount == 0 {
                if semanticEngine.isBuilding {
                    let total = max(semanticEngine.totalCandidates, semanticEngine.indexedCount)
                    VStack(spacing: 8) {
                        Text(TroveL10n.t("empty.semantic.indexing_desc", fallback: "正在本地分析资源库画面特征，可随时暂停并保留断点。"))
                        ProgressView(value: semanticEngine.buildProgress)
                            .progressViewStyle(.linear)
                            .controlSize(.small)
                            .frame(width: 220)
                        if total > 0 {
                            Text("\(semanticEngine.indexedCount) / \(total)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }
                    }
                } else {
                    Text(TroveL10n.t("empty.semantic.no_index_desc", fallback: "为当前资源库建立本地语义索引后，即可按画面内容与风格搜索。"))
                }
            } else {
                Text(TroveL10n.t("empty.semantic.no_results_desc", fallback: "尝试换一种描述方式、放宽匹配范围，或清除排除词。"))
            }
        } actions: {
            HStack(spacing: 8) {
                if !aiModels.isSemanticReady {
                    if download.isActive {
                        Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                            aiModels.cancelDownload()
                        }
                        .buttonStyle(.bordered)
                        .troveNoFocusRing()
                    } else {
                        Button(TroveL10n.t("empty.semantic.choose_model", fallback: "选择模型…")) {
                            appState.openAIStudio(tab: .models)
                        }
                        .buttonStyle(.borderedProminent)
                        .troveNoFocusRing()

                        Button(TroveL10n.f("empty.semantic.direct_dl", fallback: "直接下载（约 %d MB）", siglipSizeMB)) {
                            aiModels.startInstall(packId: AIModelManager.semanticSigLIP2Id)
                        }
                        .buttonStyle(.bordered)
                        .troveNoFocusRing()
                    }
                } else if semanticEngine.indexedCount == 0 {
                    if semanticEngine.isBuilding {
                        Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                            semanticEngine.cancelBuild()
                        }
                        .buttonStyle(.bordered)
                        .troveNoFocusRing()
                    } else {
                        Button(TroveL10n.t("empty.semantic.start_index", fallback: "开始建立索引")) {
                            semanticEngine.buildIndex(
                                appState: appState,
                                packId: aiModels.activeSemanticPackId
                            )
                        }
                        .buttonStyle(.borderedProminent)
                        .troveNoFocusRing()
                    }
                } else if appState.semanticSensitivity != .broad {
                    Button(TroveL10n.t("empty.semantic.broaden", fallback: "放宽匹配范围")) {
                        appState.semanticSensitivity = .broad
                        appState.runSemanticSearch()
                    }
                    .buttonStyle(.borderedProminent)
                    .troveNoFocusRing()
                }
                Button(TroveL10n.t("banner.semantic.exit", fallback: "退出语义搜索")) {
                    appState.exitSemanticSearch()
                }
                .buttonStyle(.bordered)
                .troveNoFocusRing()
            }
        }
    }
}

private struct ToolbarIntelligenceButton: View {
    @ObservedObject var aiModels: AIModelManager
    @ObservedObject var semanticEngine: SemanticSearchEngine
    @ObservedObject var faceEngine: FaceRecognitionEngine
    @ObservedObject var vision: VisionIntelligence
    @ObservedObject var scheduler: TroveBackgroundScheduler = .shared
    let isSemanticActive: Bool
    let action: () -> Void

    var body: some View {
        let isBusy = aiModels.downloadProgress.isActive
            || semanticEngine.isBuilding
            || faceEngine.isScanning
            || vision.isIndexingOCR
            || vision.isIndexingVision
            || !scheduler.activeTasks.isEmpty
        let isHighlighted = isBusy || isSemanticActive

        Button(action: action) {
            Label {
                Text(TroveL10n.t("inspector.intelligence.title", fallback: "智能"))
            } icon: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "sparkles")
                        .foregroundStyle(isHighlighted ? Color.accentColor : Color.primary)
                        .troveSymbolPulse(isActive: isBusy)
                    if isHighlighted {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 4.5, height: 4.5)
                            .offset(x: 1.5, y: -1)
                    }
                }
                .frame(width: 18, height: 18)
            }
        }
        .troveNoFocusRing()
    }
}

// MARK: - Empty Library Onboarding View (aliveCount == 0)

private struct EmptyLibraryOnboardingView: View {
    @ObservedObject var appState: AppState
    var onDropEagleLibrary: ((URL) -> Void)? = nil
    @ViewState private var isDropTargeted: Bool = false

    var body: some View {
        VStack(spacing: 18) {
            VStack(spacing: 10) {
                Image(systemName: isDropTargeted ? "tray.and.arrow.down.fill" : "photo.badge.plus")
                    .font(.system(size: 46))
                    .foregroundStyle(isDropTargeted ? Color.accentColor : Color.secondary)
                    .symbolRenderingMode(.hierarchical)

                Text(
                    isDropTargeted
                        ? TroveL10n.t("empty.lib.drop_release", fallback: "松开以导入文件或文件夹")
                        : (appState.isInPlaceLibrary
                            ? TroveL10n.t("empty.lib.inplace_title", fallback: "原位目录暂无可索引素材")
                            : TroveL10n.t("empty.lib.managed_title", fallback: "资源库还是空的"))
                )
                    .font(.title2.weight(.semibold))

                Text(
                    appState.isInPlaceLibrary
                        ? TroveL10n.t("empty.lib.inplace_desc", fallback: "向本地原位目录添加图片、视频或设计文件后会自动实时对账，也可手动触发扫描或粘贴剪贴板素材。")
                        : TroveL10n.t("empty.lib.managed_desc", fallback: "将图片、视频或整个文件夹拖入此处，也可直接粘贴剪贴板或配置浏览器扩展自动采集。")
                )
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }

            HStack(spacing: 10) {
                if appState.isInPlaceLibrary {
                    Button {
                        appState.triggerInPlaceRescan()
                    } label: {
                        Label(
                            appState.isReconcilingInPlace
                                ? TroveL10n.t("toolbar.menu.reconciling", fallback: "正在扫描对账…")
                                : TroveL10n.t("toolbar.menu.reconcile_now", fallback: "立即扫描对账"),
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(appState.isReconcilingInPlace)
                    .troveNoFocusRing()
                } else {
                    Button {
                        appState.importFilesPanel()
                    } label: {
                        Label(TroveL10n.t("menu.import_files", fallback: "导入文件或文件夹…"), systemImage: "square.and.arrow.down")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!appState.isWritable)
                    .troveNoFocusRing()
                }

                Button {
                    appState.triggerPasteFromClipboard()
                } label: {
                    Label(TroveL10n.t("empty.lib.paste", fallback: "粘贴剪贴板"), systemImage: "doc.on.clipboard")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .disabled(!appState.isWritable)
                .troveNoFocusRing()

                Button {
                    appState.openSettings(tab: .ingest)
                } label: {
                    Label(TroveL10n.t("empty.lib.setup_capture", fallback: "配置采集…"), systemImage: "antenna.radiowaves.left.and.right")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .troveNoFocusRing()
            }

            Text(TroveL10n.t("empty.lib.footer_hint", fallback: "支持保留文件夹层级 · ⌘V 粘贴截图/Figma/链接 · 拖拽目录直接入库"))
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? Color.accentColor : Color.clear,
                    style: StrokeStyle(lineWidth: 2.5, dash: [8, 5])
                )
                .padding(18)
        )
        .animation(.easeOut(duration: 0.14), value: isDropTargeted)
        .onDrop(of: [.fileURL, .folder], isTargeted: $isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let matching = providers.filter {
            $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                || $0.hasItemConformingToTypeIdentifier(UTType.folder.identifier)
        }
        guard !matching.isEmpty else { return false }

        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []

        for provider in matching {
            let typeId = provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier)
                ? UTType.fileURL.identifier
                : UTType.folder.identifier
            group.enter()
            provider.loadItem(forTypeIdentifier: typeId, options: nil) { item, _ in
                var resolved: URL?
                if let u = item as? URL {
                    resolved = u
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
            guard !urls.isEmpty else { return }
            if urls.count == 1, let kind = AppState.detectLibraryKind(urls[0].path) {
                switch kind {
                case .troveManaged, .inPlaceFolder:
                    appState.openLibrary(path: urls[0].path)
                case .eagleLegacy:
                    if let onDropEagleLibrary {
                        onDropEagleLibrary(urls[0].standardizedFileURL)
                    } else {
                        appState.openLibrary(path: urls[0].path)
                    }
                }
            } else {
                appState.importExternalURLs(urls)
            }
        }
        return true
    }
}

// MARK: - Equatable Toolbar Leaf Clusters & Extracted Sheet Modifier (Prevents Full-Tree Re-Diffs)

private struct ToolbarNavStepButton: View, Equatable {
    let title: String
    let systemImage: String
    let isEnabled: Bool
    let helpText: String
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.title == rhs.title
            && lhs.systemImage == rhs.systemImage
            && lhs.isEnabled == rhs.isEnabled
            && lhs.helpText == rhs.helpText
    }

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .frame(width: 18)
        }
        .disabled(!isEnabled)
        .help(helpText)
        .accessibilityLabel(title)
        .troveNoFocusRing()
        .transaction { $0.animation = nil }
    }
}

private struct ToolbarFilterToggleButton: View, Equatable {
    let showFilterBar: Bool
    let filtersActive: Bool
    let activeCount: Int
    let onToggle: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.showFilterBar == rhs.showFilterBar
            && lhs.filtersActive == rhs.filtersActive
            && lhs.activeCount == rhs.activeCount
    }

    var body: some View {
        let highlighted = showFilterBar || filtersActive
        Button(action: onToggle) {
            Label {
                Text(TroveL10n.t("toolbar.filter", fallback: "筛选"))
            } icon: {
                ZStack(alignment: .topTrailing) {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .symbolVariant(highlighted ? .fill : .none)
                        .foregroundStyle(highlighted ? Color.accentColor : Color.primary)
                    if filtersActive {
                        Circle()
                            .fill(Color.accentColor)
                            .frame(width: 4.5, height: 4.5)
                            .offset(x: 2, y: -1)
                    }
                }
                .frame(width: 18, height: 18)
            }
        }
        .help(TroveL10n.t("toolbar.filter.help", fallback: "显示或隐藏筛选栏 (⇧⌘F)"))
        .accessibilityLabel(TroveL10n.t("toolbar.filter.a11y", fallback: "筛选栏"))
        .accessibilityValue(
            filtersActive
                ? TroveL10n.f("toolbar.filter.a11y_active", fallback: "已启用 %d 项筛选", activeCount)
                : (showFilterBar
                    ? TroveL10n.t("toolbar.state.expanded", fallback: "已展开")
                    : TroveL10n.t("toolbar.state.collapsed", fallback: "已收起"))
        )
        .troveNoFocusRing()
        .transaction { $0.animation = nil }
    }
}

private struct ToolbarShelfToggleButton: View, Equatable {
    let showShelf: Bool
    let shelfCount: Int
    let onToggle: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.showShelf == rhs.showShelf && lhs.shelfCount == rhs.shelfCount
    }

    var body: some View {
        let highlighted = showShelf || shelfCount > 0
        Button(action: onToggle) {
            Label(TroveL10n.termShelf, systemImage: "tray")
                .symbolVariant(highlighted ? .fill : .none)
                .foregroundStyle(highlighted ? Color.accentColor : Color.primary)
                .frame(width: 18)
        }
        .help(
            shelfCount == 0
                ? TroveL10n.t("toolbar.shelf.help", fallback: "显示或隐藏暂存架 (B)")
                : TroveL10n.f("toolbar.shelf.help_count", fallback: "显示或隐藏暂存架 · %d 项 (B)", shelfCount)
        )
        .accessibilityLabel(TroveL10n.termShelf)
        .accessibilityValue(TroveL10n.f("wall.section.item_count", fallback: "%d 项", shelfCount))
        .troveNoFocusRing()
        .transaction { $0.animation = nil }
    }
}

private struct ToolbarVaultToggleButton: View, Equatable {
    let isUnlocked: Bool
    let onToggle: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.isUnlocked == rhs.isUnlocked
    }

    var body: some View {
        let labelText = isUnlocked
            ? TroveL10n.t("privacy.vault.toolbar.lock", fallback: "锁定私密空间")
            : TroveL10n.t("privacy.vault.toolbar.unlock", fallback: "解锁私密空间")
        Button(action: onToggle) {
            Label(labelText, systemImage: isUnlocked ? "lock.open.fill" : "lock.fill")
                .foregroundStyle(isUnlocked ? Color.orange : Color.secondary)
                .frame(width: 18)
        }
        .help(
            isUnlocked
                ? TroveL10n.t("privacy.vault.toolbar.lock_hint", fallback: "锁定私密空间 (⌘⇧L)")
                : TroveL10n.t("privacy.vault.toolbar.unlock_hint", fallback: "使用触控 ID 解锁私密空间")
        )
        .accessibilityLabel(labelText)
        .troveNoFocusRing()
        .transaction { $0.animation = nil }
    }
}

private struct ContentSheetsModifier: ViewModifier {
    @ObservedObject var appState: AppState
    @Binding var pendingDroppedEagleURL: URL?
    @Binding var showSaveSmartFolderSheet: Bool
    @Binding var smartFolderDraftName: String

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $appState.showNewFolderSheet) {
                TextInputSheet(
                    title: appState.isInPlaceLibrary
                        ? (appState.newFolderParentId == nil
                            ? TroveL10n.t("sheet.new_vcol.title", fallback: "新建虚拟合集")
                            : TroveL10n.t("sheet.new_subvcol.title", fallback: "新建子合集"))
                        : (appState.newFolderParentId == nil
                            ? TroveL10n.t("sheet.new_folder.title", fallback: "新建文件夹")
                            : TroveL10n.t("sheet.new_subfolder.title", fallback: "新建子文件夹")),
                    placeholder: appState.isInPlaceLibrary
                        ? TroveL10n.t("sheet.new_vcol.placeholder", fallback: "输入虚拟合集名称…")
                        : TroveL10n.t("sheet.new_folder.placeholder", fallback: "输入文件夹名称…"),
                    confirmTitle: TroveL10n.t("common.create", fallback: "创建"),
                    width: 320,
                    text: $appState.newFolderNameDraft,
                    onCancel: { appState.showNewFolderSheet = false },
                    onConfirm: { appState.commitCreateFolder() }
                )
            }
            .sheet(
                isPresented: Binding(
                    get: { appState.renameTargetItemIdx != nil },
                    set: {
                        if !$0 {
                            appState.renameTargetItemIdx = nil
                            appState.renameItemAlsoRenameDiskFile = false
                        }
                    }
                )
            ) {
                if appState.isInPlaceLibrary {
                    InPlaceRenameItemSheet(
                        text: $appState.renameItemDraft,
                        alsoRenameDiskFile: $appState.renameItemAlsoRenameDiskFile,
                        onCancel: {
                            appState.renameTargetItemIdx = nil
                            appState.renameItemAlsoRenameDiskFile = false
                        },
                        onConfirm: {
                            appState.commitRenameItem(
                                newName: appState.renameItemDraft,
                                renameDiskFile: appState.renameItemAlsoRenameDiskFile
                            )
                        }
                    )
                } else {
                    TextInputSheet(
                        title: TroveL10n.t("sheet.rename_item.title", fallback: "重命名条目"),
                        placeholder: TroveL10n.t("sheet.rename_item.placeholder", fallback: "输入新名称…"),
                        confirmTitle: TroveL10n.t("common.save", fallback: "保存"),
                        width: 340,
                        text: $appState.renameItemDraft,
                        onCancel: { appState.renameTargetItemIdx = nil },
                        onConfirm: { appState.commitRenameItem(newName: appState.renameItemDraft) }
                    )
                }
            }
            .sheet(
                isPresented: Binding(
                    get: { !appState.pendingInPlaceDeleteItems.isEmpty },
                    set: { if !$0 { appState.cancelPendingInPlaceDelete() } }
                )
            ) {
                InPlaceDeleteConfirmSheet(appState: appState)
            }
            .sheet(item: $appState.pendingInPlaceIngestDestination) { req in
                InPlaceIngestDestinationSheet(appState: appState, request: req)
            }
            .sheet(
                isPresented: Binding(
                    get: { appState.renameFolderId != nil },
                    set: { if !$0 { appState.renameFolderId = nil } }
                )
            ) {
                TextInputSheet(
                    title: TroveL10n.t("sheet.rename_folder.title", fallback: "重命名文件夹"),
                    placeholder: TroveL10n.t("sheet.new_folder.placeholder", fallback: "输入文件夹名称…"),
                    confirmTitle: TroveL10n.t("common.save", fallback: "保存"),
                    width: 320,
                    text: $appState.renameFolderDraft,
                    onCancel: { appState.renameFolderId = nil },
                    onConfirm: { appState.commitRenameFolder() }
                )
            }
            .sheet(isPresented: $appState.showTagOntologySheet) { TagOntologySheet(appState: appState) }
            .sheet(isPresented: $appState.showSmartRulesSheet) { SmartRulesSheet(appState: appState) }
            .sheet(isPresented: $appState.showAIStudioSheet) { AIStudioSheet(appState: appState) }
            .sheet(item: $appState.showSetupWizard) { mode in
                LibrarySetupWizardSheet(appState: appState, initialMode: mode)
            }
            .sheet(isPresented: $appState.showApplePhotosImportSheet) {
                ApplePhotosImportSheet(appState: appState)
            }
            .sheet(item: $appState.activeBatchSheet) { route in
                switch route {
                case .duplicates: DuplicatesSheet(appState: appState)
                case .export(let itemIds): ExportSheet(appState: appState, explicitItemIds: itemIds)
                case .tagManager: TagManagerSheet(appState: appState)
                case .batchRename: BatchRenameSheet(appState: appState)
                case .smartFolderEditor(let editingId): SmartFolderEditorSheet(appState: appState, editingId: editingId)
                case .maintenance: LibraryMaintenanceSheet(appState: appState)
                case .syncConflict: SyncConflictResolveSheet(appState: appState)
                case .cloudMove: ICloudMoveLibrarySheet(appState: appState)
                }
            }
            .alert(
                TroveL10n.t("wall.drop_eagle.title", fallback: "检测到 Eagle 资源库"),
                isPresented: Binding(
                    get: { pendingDroppedEagleURL != nil },
                    set: { if !$0 { pendingDroppedEagleURL = nil } }
                ),
                presenting: pendingDroppedEagleURL
            ) { droppedURL in
                Button(TroveL10n.t("day0.drop_eagle.migrate_rec", fallback: "一键迁移为原生库（推荐）")) {
                    pendingDroppedEagleURL = nil
                    appState.openSetupWizard(.migrate(preselectedSource: droppedURL.path))
                }
                Button(TroveL10n.t("wall.drop_eagle.compat_open", fallback: "兼容模式直接打开")) {
                    pendingDroppedEagleURL = nil
                    appState.openLibrary(path: droppedURL.path)
                }
                Button(TroveL10n.t("common.cancel", fallback: "取消"), role: .cancel) {
                    pendingDroppedEagleURL = nil
                }
            } message: { droppedURL in
                Text(TroveL10n.f("wall.drop_eagle.body", fallback: "「%@」是 Eagle .library 资源库。推荐在同卷 APFS 下零占盘一键迁移为 .trovelib 原生库，也可直接以兼容模式打开。", droppedURL.lastPathComponent))
            }
            .sheet(isPresented: $showSaveSmartFolderSheet) {
                TextInputSheet(
                    title: TroveL10n.t("sheet.save_smart.title", fallback: "将当前筛选保存为智能文件夹"),
                    placeholder: TroveL10n.t("sheet.save_smart.placeholder", fallback: "输入智能文件夹名称…"),
                    confirmTitle: TroveL10n.t("common.save", fallback: "保存"),
                    width: 340,
                    text: $smartFolderDraftName,
                    onCancel: { showSaveSmartFolderSheet = false },
                    onConfirm: {
                        appState.saveCurrentFilterAsSmartFolderExpanded(name: smartFolderDraftName)
                        showSaveSmartFolderSheet = false
                    }
                )
            }
            .sheet(item: $appState.showCreateVirtualSheetKind) { kind in
                CreateVirtualAssetSheet(appState: appState, kind: kind)
            }
            .sheet(item: $appState.contactPeekTarget) { target in
                VideoContactPeekSheet(
                    itemId: target.itemId,
                    title: target.title,
                    filePath: target.filePath,
                    fallbackDuration: target.duration,
                    fallbackWidth: target.width,
                    fallbackHeight: target.height,
                    onSelectTimestamp: { seconds in
                        let idx = UInt32(max(0, target.itemIdx))
                        let iid = target.itemId
                        appState.contactPeekTarget = nil
                        appState.openLightbox(itemIdx: idx)
                        let info: [String: Any] = ["itemId": iid, "seconds": seconds]
                        NotificationCenter.default.post(name: .troveLightboxSeekVideo, object: nil, userInfo: info)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) {
                            NotificationCenter.default.post(name: .troveLightboxSeekVideo, object: nil, userInfo: info)
                        }
                    },
                    onDownloadCloudFile: appState.isICloudLibrary ? {
                        let iid = target.itemId
                        Task { @MainActor in
                            _ = await appState.hydrateItems(ids: [iid])
                        }
                    } : nil
                )
            }
    }
}

// MARK: - Non-Blocking Top Floating Import Progress Glass Pill

private struct ImportProgressGlassPill: View {
    @ObservedObject var importController: ImportPipelineController
    var maxWidth: CGFloat = 560

    var body: some View {
        if let p = importController.progress, p.isActive {
            HStack(spacing: 10) {
                if p.totalFiles > 0 && p.phase == .importing {
                    ProgressView(value: min(1.0, max(0.0, p.fraction)))
                        .progressViewStyle(.linear)
                        .controlSize(.small)
                        .frame(width: 72)
                } else {
                    ProgressView()
                        .controlSize(.small)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(primaryTitle(for: p))
                        .font(.system(size: 12, weight: .medium))
                        .monospacedDigit()
                        .lineLimit(1)
                    if !p.currentFileName.isEmpty {
                        Text(p.currentFileName)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .frame(maxWidth: 180, alignment: .leading)
                    }
                }
                .layoutPriority(-1)

                TroveGlassPillButton(
                    title: p.isCancelling
                        ? TroveL10n.t("banner.import.cancelling", fallback: "正在取消…")
                        : TroveL10n.t("common.cancel", fallback: "取消"),
                    style: .subtle,
                    isDisabled: p.isCancelling,
                    compact: true
                ) {
                    importController.cancelCurrentImport()
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: max(220.0, maxWidth))
            .troveGlassCapsule(interactive: true)
            .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }

    private func primaryTitle(for p: ImportJobProgress) -> String {
        if p.isCancelling {
            return TroveL10n.t("banner.import.cancelling_title", fallback: "正在取消导入…")
        }
        switch p.phase {
        case .scanning:
            return p.totalFiles > 0
                ? TroveL10n.f("banner.import.scanning_found", fallback: "正在扫描导入目录（已发现 %d 项）…", p.totalFiles)
                : TroveL10n.t("banner.import.scanning", fallback: "正在扫描导入目录…")
        case .importing:
            if p.totalFiles > 0 {
                return TroveL10n.f("banner.import.progress", fallback: "正在导入 %d / %d", p.processedFiles, p.totalFiles)
            }
            return TroveL10n.f("banner.import.count", fallback: "正在导入 %d 项…", p.importedCount)
        case .finalizing:
            return TroveL10n.t("banner.import.finalizing", fallback: "正在更新索引…")
        default:
            return TroveL10n.t("banner.import.processing", fallback: "正在处理导入…")
        }
    }
}

// MARK: - Interactive Toast Queue (Clickable Undo / View CTAs, Hover Pause, Multi-Toast Folding)

private struct InteractiveToastQueueView: View {
    @ObservedObject var appState: AppState
    let enableAnimations: Bool
    var maxWidth: CGFloat = 520

    var body: some View {
        let queue = appState.toastQueue
        if let latest = queue.last {
            HStack(spacing: 8) {
                Image(systemName: iconName(for: latest.severity))
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(iconColor(for: latest.severity))

                Text(latest.message)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(-1)

                if queue.count > 1 {
                    Text("+\(queue.count - 1)")
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(TroveGlassTokens.inputWellFill, in: Capsule())
                        .accessibilityLabel(TroveL10n.f("toast.queue_more_a11y", fallback: "队列中还有 %d 条通知", queue.count - 1))
                }

                if latest.showsUndo, let onUndo = latest.onUndo {
                    TroveGlassPillButton(
                        title: TroveL10n.t("action.undo_shortcut", fallback: "撤销 (⌘Z)"),
                        style: .accent,
                        compact: true
                    ) {
                        appState.dismissToast(id: latest.id)
                        onUndo()
                    }
                    .accessibilityLabel(TroveL10n.t("toast.undo_a11y", fallback: "撤销刚刚的操作"))
                }

                if let viewTitle = latest.viewActionTitle, let onView = latest.onView {
                    TroveGlassPillButton(title: viewTitle, style: .subtle, compact: true) {
                        appState.dismissToast(id: latest.id)
                        onView()
                    }
                }

                TroveGlassIconButton(
                    systemImage: "xmark",
                    size: 18,
                    iconSize: 9.5,
                    iconWeight: .semibold,
                    isCircular: true
                ) {
                    appState.dismissToast(id: latest.id)
                }
                .accessibilityLabel(TroveL10n.t("toast.dismiss_a11y", fallback: "关闭提示"))
            }
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .frame(maxWidth: max(220.0, maxWidth))
            .troveGlassCapsule(interactive: true, tint: tintColor(for: latest.severity))
            .shadow(color: TroveGlassTokens.panelShadow, radius: 12, y: 3)
            .onHover { hovering in
                appState.setToastHoverPaused(hovering)
            }
            .transition(enableAnimations ? .opacity.combined(with: .move(edge: .bottom)) : .identity)
            .animation(enableAnimations ? TroveMotion.panelReveal : nil, value: latest.id)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(TroveL10n.f("toast.banner_a11y", fallback: "通知：%@", latest.message))
        }
    }

    private func iconName(for sev: ToastSeverity) -> String {
        switch sev {
        case .info: return "info.circle.fill"
        case .success: return "checkmark.circle.fill"
        case .warning: return "exclamationmark.triangle.fill"
        case .error: return "xmark.octagon.fill"
        }
    }

    private func iconColor(for sev: ToastSeverity) -> Color {
        switch sev {
        case .info: return .accentColor
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }

    private func tintColor(for sev: ToastSeverity) -> Color? {
        switch sev {
        case .warning: return Color.orange.opacity(0.10)
        case .error: return Color.red.opacity(0.14)
        default: return nil
        }
    }
}

// MARK: - Window-Level Responder Chain Clipboard Fallback (Zero Text-Input Hijacking)

@MainActor
final class WindowClipboardFallbackResponder: NSResponder, NSUserInterfaceValidations {
    weak var hostWindow: NSWindow?
    weak var appState: AppState?

    init(window: NSWindow, appState: AppState) {
        self.hostWindow = window
        self.appState = appState
        super.init()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func isBlockedByTextOrModal() -> Bool {
        if PrivacyVaultController.shared.isPrivacyShieldActive { return true }
        guard let win = hostWindow, let st = appState else { return true }
        if win.attachedSheet != nil { return true }
        if st.showQuickJump || st.showNewFolderSheet || st.renameTargetItemIdx != nil
            || st.renameFolderId != nil || st.showTagOntologySheet || st.showSmartRulesSheet
            || st.showAIStudioSheet || st.showSetupWizard != nil
            || st.compareItemIndices != nil || st.surveyItemIndices != nil
            || !st.pendingInPlaceDeleteItems.isEmpty || st.pendingInPlaceIngestDestination != nil
        {
            return true
        }
        if let kw = NSApp.keyWindow {
            if kw !== win && kw.parent !== win {
                return true
            }
            if ClipboardService.isTextInputFirstResponder(in: kw) {
                return true
            }
        }
        if ClipboardService.isTextInputFirstResponder(in: win) {
            return true
        }
        return false
    }

    @objc func copy(_ sender: Any?) {
        guard !isBlockedByTextOrModal(), let st = appState else { return }
        if let lbIdx = st.lightboxItemIdx {
            _ = ClipboardService.copySelection(from: st, itemIndices: [lbIdx])
        } else if ClipboardService.canCopy(from: st) {
            _ = ClipboardService.copySelection(from: st)
        }
    }

    @objc func paste(_ sender: Any?) {
        guard !isBlockedByTextOrModal(), let st = appState else { return }
        guard st.libHandle != nil, st.isWritable else { return }
        let allowDup = NSApp.currentEvent?.modifierFlags.contains([.option, .shift]) == true
        ClipboardService.triggerPaste(into: st, allowSelfDuplicate: allowDup)
    }

    @objc func performFindPanelAction(_ sender: Any?) {
        guard !PrivacyVaultController.shared.isPrivacyShieldActive,
              let st = appState,
              st.libHandle != nil,
              st.lightboxItemIdx == nil else { return }
        NotificationCenter.default.post(name: .troveFocusSearchField, object: hostWindow)
    }

    func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        guard let action = item.action else { return false }
        if action == #selector(performFindPanelAction(_:)) {
            guard !PrivacyVaultController.shared.isPrivacyShieldActive, let st = appState else { return false }
            return st.libHandle != nil && st.lightboxItemIdx == nil && (hostWindow?.attachedSheet == nil)
        }
        if isBlockedByTextOrModal() { return false }
        guard let st = appState else { return false }
        if action == #selector(copy(_:)) {
            if st.lightboxItemIdx != nil {
                return st.libHandle != nil
            }
            return ClipboardService.canCopy(from: st)
        }
        if action == #selector(paste(_:)) {
            return st.libHandle != nil && st.isWritable && ClipboardService.canPaste()
        }
        return false
    }
}

private struct WindowClipboardFallbackBridge: NSViewRepresentable {
    let appState: AppState

    @MainActor
    final class Coordinator {
        weak var attachedWindow: NSWindow?
        var responder: WindowClipboardFallbackResponder?

        func attach(to win: NSWindow, appState: AppState) {
            if attachedWindow === win, let resp = responder {
                resp.appState = appState
                return
            }
            detach()
            let resp = WindowClipboardFallbackResponder(window: win, appState: appState)
            let prev = win.nextResponder
            if prev !== resp {
                resp.nextResponder = prev
                win.nextResponder = resp
            }
            attachedWindow = win
            responder = resp
        }

        func detach() {
            guard let win = attachedWindow, let resp = responder else {
                attachedWindow = nil
                responder = nil
                return
            }
            if win.nextResponder === resp {
                win.nextResponder = resp.nextResponder
            } else {
                var cur = win.nextResponder
                while let node = cur {
                    if node.nextResponder === resp {
                        node.nextResponder = resp.nextResponder
                        break
                    }
                    cur = node.nextResponder
                }
            }
            resp.nextResponder = nil
            attachedWindow = nil
            responder = nil
        }

        deinit {
            // Unlink safely if still attached on MainActor
        }
    }

    private final class AttachView: NSView {
        var onWindowChanged: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChanged?(window)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let v = AttachView()
        v.onWindowChanged = { win in
            if let win {
                context.coordinator.attach(to: win, appState: appState)
            } else {
                context.coordinator.detach()
            }
        }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let win = nsView.window {
            context.coordinator.attach(to: win, appState: appState)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

// MARK: - In-Place Safe Rename Item Sheet (Alias-First, Optional Disk Rename)

private struct InPlaceRenameItemSheet: View {
    @Binding var text: String
    @Binding var alsoRenameDiskFile: Bool
    let onCancel: () -> Void
    let onConfirm: () -> Void

    private var canSubmit: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Text(TroveL10n.t("sheet.rename_item.title", fallback: "重命名条目"))
                    .font(.headline)
                Spacer()
                LibraryKindBadge(kind: .inPlaceFolder, compact: true)
            }

            TroveGlassTextField(
                placeholder: TroveL10n.t("sheet.rename_item.placeholder", fallback: "输入新名称…"),
                text: $text,
                font: .callout,
                showsClearButton: true,
                autoFocusOnAppear: true,
                onSubmit: {
                    if canSubmit {
                        onConfirm()
                    }
                }
            )

            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: "shield.lefthalf.filled")
                        .font(.caption)
                        .foregroundStyle(.teal)
                        .padding(.top, 1)
                    Text(TroveL10n.t("inplace.rename.alias_note", fallback: "默认仅改 Trove 标题，不动磁盘文件名（防止破坏外部工程相对路径引用）。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Toggle(isOn: $alsoRenameDiskFile) {
                    Text(TroveL10n.t("inplace.rename.also_disk", fallback: "同时重命名磁盘文件（默认关）"))
                        .font(.callout)
                }
                .toggleStyle(.checkbox)
                .troveNoFocusRing()

                if alsoRenameDiskFile {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .padding(.top, 1)
                        Text(TroveL10n.t("inplace.rename.disk_warning", fallback: "将同步原子修改磁盘上的原始文件名，请确认没有 Figma / AE / Blender / 代码路径依赖旧文件名。"))
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .troveGlassCard(
                cornerRadius: TroveGlassTokens.controlRadius,
                borderTint: alsoRenameDiskFile ? Color.orange.opacity(0.36) : nil
            )

            HStack {
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                    .troveNoFocusRing()
                Button(
                    alsoRenameDiskFile
                        ? TroveL10n.t("inplace.rename.confirm_disk", fallback: "保存并重命名磁盘文件")
                        : TroveL10n.t("inplace.rename.confirm_alias", fallback: "仅保存标题"),
                    action: onConfirm
                )
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canSubmit)
                    .troveNoFocusRing()
            }
        }
        .padding(20)
        .frame(width: 400)
    }
}

// MARK: - v0.9.0 Workspace Lens Toolbar Switcher, Layer-2 Context Strip & Virtual Asset Creation Sheet

private struct ToolbarWorkspaceLensButton: View {
    @ObservedObject var appState: AppState
    @ObservedObject var lensState: WorkspaceLensState

    var body: some View {
        let isCustom = lensState.activeLens != .autoAdaptive || lensState.resolvedLens.showsContextStrip
        let iconName = lensState.activeLens == .autoAdaptive
            ? "sparkles.rectangle.stack"
            : lensState.resolvedLens.sfSymbol
        Menu {
            ForEach(WorkspaceLens.selectableCases) { lens in
                Button {
                    appState.setWorkspaceLens(lens)
                } label: {
                    if lensState.activeLens == lens {
                        Label(lens.displayName, systemImage: "checkmark")
                    } else {
                        Label(lens.displayName, systemImage: lens.sfSymbol)
                    }
                }
            }
        } label: {
            Label(
                lensState.resolvedLens.showsContextStrip
                    ? lensState.resolvedLens.displayName
                    : TroveL10n.t("lens.switcher.label", fallback: "工作台视角"),
                systemImage: iconName
            )
            .foregroundStyle(isCustom ? Color.accentColor : Color.primary)
        }
        .help(TroveL10n.t("lens.switcher.tooltip", fallback: "切换工作台视角（混排墙 / 视频审片 / 字体试字 / 声波条带 / LUT 墙）"))
        .accessibilityLabel(TroveL10n.t("lens.switcher.label", fallback: "工作台视角"))
        .troveNoFocusRing()
        .transaction { $0.animation = nil }
    }
}

private struct AudioStripLensTopBarView: View {
    @ObservedObject var appState: AppState
    @ObservedObject private var audioEngine = AmbientAudioEngine.shared
    let maxWidth: CGFloat

    private var activeBPMSummary: String? {
        let matches = appState.searchText
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { tok in
                let low = tok.lowercased()
                guard low.hasPrefix("bpm") else { return false }
                let rest = low.dropFirst(3)
                return rest.hasPrefix(":") || rest.hasPrefix("=") || rest.hasPrefix(">") || rest.hasPrefix("<")
            }
        guard !matches.isEmpty else { return nil }
        if matches.count == 1 { return matches[0] }
        return "BPM(\(matches.count))"
    }

    private func replaceBPMTokens(with replacements: [String]) {
        var kept = appState.searchText
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
            .filter { tok in
                let low = tok.lowercased()
                guard low.hasPrefix("bpm") else { return true }
                let rest = low.dropFirst(3)
                return !(rest.hasPrefix(":") || rest.hasPrefix("=") || rest.hasPrefix(">") || rest.hasPrefix("<"))
            }
        kept.append(contentsOf: replacements)
        appState.searchText = kept.joined(separator: " ")
        appState.runQueryAndLayout()
    }

    private var hasStemsFilter: Bool {
        appState.filters.requiredTraits.contains("audio_stems")
    }

    var body: some View {
        let bpmSummary = activeBPMSummary
        let hoverAuditionOn = appState.displayOptions.enableAudioHoverPreview

        HStack(spacing: 7) {
            Image(systemName: "waveform.path.ecg")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.pink)
                .fixedSize()

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 7) {
                    if maxWidth >= 560 {
                        Text(TroveL10n.t("lens.audio_strip", fallback: "声波条带"))
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()

                        Divider().frame(height: 16)
                    }

                    // Quick BPM filter menu
                    Menu {
                        Button(TroveL10n.t("filter.audio.bpm_all", fallback: "不限 BPM")) {
                            replaceBPMTokens(with: [])
                        }
                        Button("< 90 BPM") { replaceBPMTokens(with: ["bpm<90"]) }
                        Button("90 – 115 BPM") { replaceBPMTokens(with: ["bpm>=90", "bpm<=115"]) }
                        Button("115 – 130 BPM") { replaceBPMTokens(with: ["bpm>=115", "bpm<=130"]) }
                        Button("130 – 160 BPM") { replaceBPMTokens(with: ["bpm>=130", "bpm<=160"]) }
                        Button("≥ 160 BPM") { replaceBPMTokens(with: ["bpm>=160"]) }
                    } label: {
                        audioChip(
                            icon: "metronome",
                            title: bpmSummary ?? "BPM",
                            isActive: bpmSummary != nil
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .help(TroveL10n.t("audio.lens.bpm_help", fallback: "按 BPM 速度区间快速筛选音频"))

                    // Quick Has Stems filter toggle
                    Button {
                        if hasStemsFilter {
                            appState.filters.requiredTraits.removeAll { $0 == "audio_stems" }
                        } else {
                            appState.filters.requiredTraits.append("audio_stems")
                        }
                        appState.runQueryAndLayout()
                    } label: {
                        audioChip(
                            icon: "slider.vertical.3",
                            title: TroveL10n.t("filter.audio.stems", fallback: "Stems"),
                            isActive: hasStemsFilter
                        )
                    }
                    .buttonStyle(.plain)
                    .troveNoFocusRing()
                    .fixedSize()
                    .help(TroveL10n.t("audio.lens.stems_help", fallback: "仅显示包含多轨 Stems 分轨的音频"))

                    Divider().frame(height: 16)

                    // Loop audition toggle
                    Button {
                        audioEngine.toggleLoop()
                    } label: {
                        audioChip(
                            icon: "repeat",
                            title: TroveL10n.t("audio.lens.loop", fallback: "循环"),
                            isActive: audioEngine.loopEnabled
                        )
                    }
                    .buttonStyle(.plain)
                    .troveNoFocusRing()
                    .fixedSize()
                    .help(TroveL10n.t("audio.lens.loop_help", fallback: "开启或关闭音频试听循环播放"))

                    // Hover-audition toggle
                    Button {
                        var next = appState.displayOptions
                        next.enableAudioHoverPreview.toggle()
                        appState.updateDisplayOptions(next, relayout: false)
                    } label: {
                        audioChip(
                            icon: hoverAuditionOn ? "speaker.wave.2.fill" : "speaker.slash",
                            title: TroveL10n.t("audio.lens.hover_audition", fallback: "悬停试听"),
                            isActive: hoverAuditionOn
                        )
                    }
                    .buttonStyle(.plain)
                    .troveNoFocusRing()
                    .fixedSize()
                    .help(TroveL10n.t("audio.lens.hover_audition_help", fallback: "开启或关闭鼠标悬停音频快速试听"))
                }
                .padding(.vertical, 1)
            }
            .frame(minWidth: 0, maxWidth: .infinity)

            TroveGlassPillButton(
                title: maxWidth < 520
                    ? TroveL10n.t("lens.back_to_mixed", fallback: "混排")
                    : TroveL10n.t("lens.return_mixed", fallback: "返回混排墙"),
                style: .subtle,
                compact: true
            ) {
                appState.setWorkspaceLens(.mixedWall)
            }
            .fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: TroveGlassTokens.toolbarPillHeight)
        .frame(maxWidth: maxWidth)
        .troveGlassCapsule(interactive: true)
    }

    private func audioChip(icon: String, title: String, isActive: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10.5, weight: .semibold))
            Text(title)
                .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                .lineLimit(1)
        }
        .foregroundStyle(isActive ? Color.accentColor : Color.primary.opacity(0.86))
        .padding(.horizontal, 8)
        .padding(.vertical, 3.5)
        .background(
            isActive ? TroveGlassTokens.rowSelectedFill : TroveGlassTokens.controlSurfaceFill,
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    isActive ? TroveGlassTokens.rowSelectedBorder : TroveGlassTokens.specularBorder,
                    lineWidth: 0.6
                )
        )
    }
}

private struct WorkspaceLensContextStrip: View {
    @ObservedObject var appState: AppState
    @ObservedObject var lensState: WorkspaceLensState
    let maxWidth: CGFloat

    var body: some View {
        // Active specialized lens control bars ALWAYS take precedence over non-blocking lens suggestions
        // (keeps <= 2 top glass layers and fixes ROUTE-05 where suggestedLens masked active Font/LUT/Video bars).
        if lensState.resolvedLens == .fontTryoutWall {
            FontLensTopBarView(
                appState: appState,
                fontLens: appState.fontLensState,
                lensState: lensState,
                maxWidth: maxWidth
            )
        } else if lensState.resolvedLens == .lutFilterWall {
            LUTLensTopBarView(
                appState: appState,
                lutLens: appState.lutLensState,
                lensState: lensState,
                maxWidth: maxWidth
            )
        } else if lensState.resolvedLens == .videoWall {
            VideoLensTopBarView(
                appState: appState,
                videoLens: appState.videoLensState,
                lensState: lensState,
                maxWidth: maxWidth
            )
        } else if lensState.resolvedLens == .audioStrip {
            AudioStripLensTopBarView(
                appState: appState,
                maxWidth: maxWidth
            )
        } else if let suggested = lensState.suggestedLens {
            HStack(spacing: 8) {
                Image(systemName: suggested.sfSymbol)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Color.accentColor)
                Text(TroveL10n.f("lens.suggest.prompt", fallback: "当前目录以同类素材为主，推荐切换至「%@」视角", suggested.displayName))
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .layoutPriority(-1)
                TroveGlassPillButton(
                    title: TroveL10n.t("lens.suggest.switch", fallback: "立即切换"),
                    style: .accent,
                    compact: true
                ) {
                    appState.setWorkspaceLens(suggested)
                }
                TroveGlassIconButton(systemImage: "xmark.circle.fill", size: 20, iconSize: 13, isCircular: true) {
                    lensState.suggestedLens = nil
                }
                .help(TroveL10n.t("lens.suggest.dismiss", fallback: "忽略建议"))
            }
            .padding(.horizontal, 12)
            .frame(height: TroveGlassTokens.toolbarPillHeight)
            .frame(maxWidth: maxWidth)
            .troveGlassCapsule(interactive: true)
        }
    }
}

private struct CreateVirtualAssetSheet: View {
    @ObservedObject var appState: AppState
    let kind: VirtualPayloadKind

    @ViewState private var nameDraft: String = ""
    @ViewState private var bodyDraft: String = ""
    @ViewState private var tagsDraft: String = ""
    @ViewState private var urlDraft: String = ""
    @ViewState private var swatchHexDraft: String = "#0A84FF, #5E5CE6, #BF5AF2, #FF375F"
    @ViewState private var bezierDraft: String = "0.22, 1.0, 0.36, 1.0"
    @ViewState private var codeLangDraft: String = "swift"

    private var canCreate: Bool {
        switch kind {
        case .palette, .gradient:
            return !parseHexColors().isEmpty
        case .easingCurve:
            return parseBezierPoints().count == 4
        case .webBookmark:
            return !urlDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        default:
            return !bodyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !nameDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    private func parseBezierPoints() -> [Double] {
        bezierDraft
            .split(whereSeparator: { $0 == "," || $0 == " " })
            .compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
    }

    private func parseHexColors() -> [String] {
        let hexChars = CharacterSet(charactersIn: "0123456789abcdefABCDEF")
        return swatchHexDraft
            .components(separatedBy: CharacterSet(charactersIn: ",， \n"))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { token in
                guard token.hasPrefix("#") && (token.count == 4 || token.count == 7) else { return false }
                return token.dropFirst().unicodeScalars.allSatisfy { hexChars.contains($0) }
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                Image(systemName: kind.sfSymbol)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(kind.defaultDomain.accentColor)
                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.f("virtual.sheet.title", fallback: "新建%@", kind.displayName))
                        .font(.headline)
                    Text(TroveL10n.t("virtual.sheet.subtitle", fallback: "存为库内轻量内联资产，支持 ⌘Z 撤销与开放文件无损导出"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TroveL10n.t("virtual.field.name", fallback: "标题"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TroveGlassTextField(
                    placeholder: kind.displayName,
                    text: $nameDraft,
                    showsClearButton: true,
                    autoFocusOnAppear: true
                )
            }

            switch kind {
            case .palette, .gradient:
                VStack(alignment: .leading, spacing: 8) {
                    Text(TroveL10n.t("virtual.field.colors", fallback: "色值（逗号分隔 HEX，如 #0A84FF, #FF375F）"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TroveGlassTextField(
                        placeholder: "#0A84FF, #5E5CE6, #FF375F",
                        text: $swatchHexDraft,
                        font: .system(.callout, design: .monospaced),
                        showsClearButton: true
                    )
                    let previewCols = parseHexColors()
                    if !previewCols.isEmpty {
                        if kind == .gradient {
                            let resolvedColors = previewCols.compactMap { TroveFormat.colorFromName($0) }
                            let gradColors = resolvedColors.count >= 2
                                ? resolvedColors
                                : (resolvedColors + resolvedColors)
                            VStack(alignment: .leading, spacing: 5) {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(
                                        LinearGradient(
                                            colors: gradColors.isEmpty ? [Color.accentColor, Color.purple] : gradColors,
                                            startPoint: .leading,
                                            endPoint: .trailing
                                        )
                                    )
                                    .frame(height: 44)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.7)
                                    )
                                HStack(spacing: 6) {
                                    ForEach(Array(previewCols.prefix(6).enumerated()), id: \.offset) { _, hex in
                                        HStack(spacing: 3) {
                                            Circle()
                                                .fill(TroveFormat.colorFromName(hex) ?? Color.gray)
                                                .frame(width: 7, height: 7)
                                            Text(hex.uppercased())
                                                .font(.caption2.monospaced())
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer(minLength: 0)
                                }
                            }
                        } else {
                            HStack(spacing: 6) {
                                ForEach(Array(previewCols.prefix(8).enumerated()), id: \.offset) { _, hex in
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(TroveFormat.colorFromName(hex) ?? Color.gray)
                                        .frame(height: 32)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.5)
                                        )
                                }
                            }
                        }
                    }
                }

            case .easingCurve:
                VStack(alignment: .leading, spacing: 8) {
                    Text(TroveL10n.t("virtual.field.bezier", fallback: "Cubic-Bezier 控制点 (x1, y1, x2, y2)"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TroveGlassTextField(
                        placeholder: "0.22, 1.0, 0.36, 1.0",
                        text: $bezierDraft,
                        font: .system(.callout, design: .monospaced),
                        showsClearButton: true
                    )
                    let pts = parseBezierPoints()
                    if pts.count == 4 {
                        CubicBezierPreviewCanvas(x1: pts[0], y1: pts[1], x2: pts[2], y2: pts[3])
                            .frame(height: 120)
                            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                            .overlay(
                                RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                    .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
                                    .allowsHitTesting(false)
                            )
                    }
                }

            case .webBookmark:
                VStack(alignment: .leading, spacing: 8) {
                    Text(TroveL10n.t("virtual.field.url", fallback: "网址 URL"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TroveGlassTextField(
                        placeholder: "https://example.com",
                        text: $urlDraft,
                        leadingIcon: "link",
                        showsClearButton: true
                    )
                    Text(TroveL10n.t("virtual.field.note", fallback: "摘要备注（可选）"))
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                    TextEditor(text: $bodyDraft)
                        .font(.callout)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .frame(height: 76)
                        .background(TroveGlassTokens.inputWellFill, in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
                                .allowsHitTesting(false)
                        )
                }

            case .codeSnippet:
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Text(TroveL10n.t("virtual.field.language", fallback: "语言"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        TroveGlassTextField(
                            placeholder: "swift / ts / glsl / python",
                            text: $codeLangDraft,
                            font: .caption.monospaced(),
                            showsClearButton: true
                        )
                        .frame(width: 180)
                    }
                    TextEditor(text: $bodyDraft)
                        .font(.system(.callout, design: .monospaced))
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .frame(height: 150)
                        .background(TroveGlassTokens.inputWellFill, in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
                                .allowsHitTesting(false)
                        )
                }

            default:
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        kind == .promptTemplate
                            ? TroveL10n.t("virtual.field.prompt_hint", fallback: "内容（支持 {{变量名}} 模板占位符）")
                            : TroveL10n.t("virtual.field.content", fallback: "正文内容")
                    )
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    TextEditor(text: $bodyDraft)
                        .font(.callout)
                        .scrollContentBackground(.hidden)
                        .padding(6)
                        .frame(height: 150)
                        .background(TroveGlassTokens.inputWellFill, in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
                                .allowsHitTesting(false)
                        )
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text(TroveL10n.t("virtual.field.tags", fallback: "标签（可选，逗号分隔）"))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                TroveGlassTextField(
                    placeholder: "design, inspiration",
                    text: $tagsDraft,
                    leadingIcon: "tag",
                    showsClearButton: true
                )
            }

            if appState.isViewingReadOnlyPhysicalFolder {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.teal)
                        .padding(.top, 1)
                    Text(TroveL10n.t("virtual.inplace_readonly_note", fallback: "当前位于只读原位磁盘目录，新轻量资产将归入资产域而不写入物理文件夹。"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            HStack {
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                    appState.showCreateVirtualSheetKind = nil
                }
                .keyboardShortcut(.cancelAction)
                Button(TroveL10n.t("common.create", fallback: "创建")) {
                    submitCreation()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canCreate || !appState.isWritable)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func submitCreation() {
        let tags = TroveFormat.parseTags(tagsDraft)
        var bodyText = bodyDraft
        var bodyJson: [String: Any]? = nil
        var url: String? = nil

        switch kind {
        case .palette, .gradient:
            let colors = parseHexColors()
            bodyText = colors.joined(separator: ", ")
            bodyJson = ["colors": colors]
        case .easingCurve:
            let pts = parseBezierPoints()
            bodyText = String(format: "cubic-bezier(%.2f, %.2f, %.2f, %.2f)", pts[0], pts[1], pts[2], pts[3])
            bodyJson = ["points": pts]
        case .codeSnippet:
            let lang = codeLangDraft.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !lang.isEmpty {
                bodyJson = ["lang": lang]
            }
        case .webBookmark:
            let cleanUrl = urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            url = cleanUrl
            if bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                bodyText = cleanUrl
            }
            bodyJson = ["url": cleanUrl, "summary": bodyDraft]
        default:
            break
        }

        // Never assign a read-only In-Place physical FS directory ID to a newly created virtual asset.
        if appState.isViewingReadOnlyPhysicalFolder {
            appState.setScope(.domain(kind.defaultDomain))
        }

        appState.createVirtualAsset(
            kind: kind,
            name: nameDraft,
            bodyText: bodyText,
            bodyJson: bodyJson,
            tags: tags,
            url: url
        )
        appState.showCreateVirtualSheetKind = nil
    }
}

private struct CubicBezierPreviewCanvas: View {
    let x1: Double
    let y1: Double
    let x2: Double
    let y2: Double

    var body: some View {
        Canvas { ctx, size in
            let padX: CGFloat = 22
            let padY: CGFloat = 18
            let w = max(1, size.width - padX * 2)
            let h = max(1, size.height - padY * 2)

            let minY = min(0.0, y1, y2)
            let maxY = max(1.0, y1, y2)
            let spanY = max(1.0, maxY - minY)

            func mapPoint(_ x: Double, _ y: Double) -> CGPoint {
                let cx = padX + CGFloat(max(-0.2, min(1.2, x))) * w
                let normY = (y - minY) / spanY
                let cy = padY + CGFloat(1.0 - normY) * h
                return CGPoint(x: cx, y: cy)
            }

            let p0 = mapPoint(0, 0)
            let p1 = mapPoint(x1, y1)
            let p2 = mapPoint(x2, y2)
            let p3 = mapPoint(1, 1)

            // Subtle unit box reference
            let unitRect = CGRect(
                x: p0.x,
                y: p3.y,
                width: max(1, p3.x - p0.x),
                height: max(1, p0.y - p3.y)
            )
            ctx.stroke(
                Path(unitRect),
                with: .color(.secondary.opacity(0.18)),
                style: StrokeStyle(lineWidth: 0.75)
            )

            // Diagonal linear reference line
            var diag = Path()
            diag.move(to: p0)
            diag.addLine(to: p3)
            ctx.stroke(
                diag,
                with: .color(.secondary.opacity(0.28)),
                style: StrokeStyle(lineWidth: 1, dash: [3, 3])
            )

            // Tangent handle lines
            var h1 = Path()
            h1.move(to: p0)
            h1.addLine(to: p1)
            ctx.stroke(h1, with: .color(.orange.opacity(0.55)), lineWidth: 1)

            var h2 = Path()
            h2.move(to: p3)
            h2.addLine(to: p2)
            ctx.stroke(h2, with: .color(.purple.opacity(0.55)), lineWidth: 1)

            // Cubic-bezier curve
            var curve = Path()
            curve.move(to: p0)
            curve.addCurve(to: p3, control1: p1, control2: p2)
            ctx.stroke(
                curve,
                with: .color(.accentColor),
                style: StrokeStyle(lineWidth: 2.2, lineCap: .round)
            )

            // Endpoints & control handles
            for pt in [p0, p3] {
                ctx.fill(
                    Path(ellipseIn: CGRect(x: pt.x - 3, y: pt.y - 3, width: 6, height: 6)),
                    with: .color(.accentColor)
                )
            }
            ctx.fill(
                Path(ellipseIn: CGRect(x: p1.x - 3.5, y: p1.y - 3.5, width: 7, height: 7)),
                with: .color(.orange)
            )
            ctx.fill(
                Path(ellipseIn: CGRect(x: p2.x - 3.5, y: p2.y - 3.5, width: 7, height: 7)),
                with: .color(.purple)
            )
        }
    }
}

// MARK: - Extracted Day-0 Welcome Subview (Shrinks ContentView.__swift5_typeref)

private struct ContentWelcomeView: View {
    @ObservedObject var appState: AppState
    @Binding var isWelcomeDropTargeted: Bool
    let onHandleDrop: ([NSItemProvider]) -> Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 22) {
                Spacer(minLength: 18)

                if appState.isSafeModeActive {
                    HStack(spacing: 10) {
                        Image(systemName: "shield.lefthalf.filled")
                            .foregroundStyle(.orange)
                        Text(TroveL10n.t("app.safe_mode.banner", fallback: "安全模式已启用 — 已跳过自动打开异常库并暂停后台索引"))
                            .font(.callout.weight(.medium))
                        Button(TroveL10n.t("app.safe_mode.exit", fallback: "正常打开资源库")) {
                            appState.isSafeModeActive = false
                            appState.ingestManager.shouldAutoStartHTTP = true
                            appState.ingestManager.startIfNeeded()
                            if let lib = appState.resolveInitialLibraryPath(cliPath: nil) {
                                appState.openLibrary(path: lib)
                            }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .troveGlassCapsule(interactive: true, tint: Color.orange.opacity(0.14))
                }

                VStack(spacing: 8) {
                    Image(systemName: "photo.stack.fill")
                        .font(.system(size: 46))
                        .foregroundStyle(Color.accentColor)
                        .symbolRenderingMode(.hierarchical)

                    Text("Trove")
                        .font(.largeTitle.weight(.bold))

                    Text(TroveL10n.t("day0.hero.subtitle", fallback: "macOS 原生素材工作台 · .trovelib 原生库、原位文件夹与 Eagle 无损迁移"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }

                WelcomeAdaptiveCardsScope { stackWelcomeCards in
                    let cardLayout = stackWelcomeCards
                        ? AnyLayout(VStackLayout(spacing: 12))
                        : AnyLayout(HStackLayout(alignment: .top, spacing: 14))
                    cardLayout {
                        welcomeOptionCard(
                            icon: "plus.rectangle.on.folder.fill",
                            iconTint: .accentColor,
                            badgeText: TroveL10n.t("day0.card.create.badge", fallback: "推荐"),
                            badgeStyle: .accent,
                            title: TroveL10n.t("day0.card.create.title", fallback: "新建 .trovelib 原生库"),
                            description: TroveL10n.t("day0.card.create.desc", fallback: "独立 SQLite WAL 原生包，毫秒级冷启、无上限批写与真撤销/重做。"),
                            ctaTitle: TroveL10n.t("toolbar.menu.new_lib", fallback: "新建资源库…"),
                            isPrimary: true
                        ) {
                            appState.openSetupWizard(.create)
                        }

                        welcomeOptionCard(
                            icon: "folder.badge.gearshape",
                            iconTint: .teal,
                            badgeText: TroveL10n.t("day0.card.mount.badge", fallback: "原位 · 零拷贝"),
                            badgeStyle: .active,
                            title: TroveL10n.t("day0.card.mount.title", fallback: "挂载本地文件夹"),
                            description: TroveL10n.t("day0.card.mount.desc", fallback: "原位零拷贝直连本地摄影或设计工程目录，绝不写入任何私有文件。"),
                            ctaTitle: TroveL10n.t("day0.card.mount.cta", fallback: "挂载文件夹…"),
                            isPrimary: false
                        ) {
                            appState.openSetupWizard(.mountInPlace)
                        }

                        welcomeOptionCard(
                            icon: "arrow.triangle.2.circlepath",
                            iconTint: .orange,
                            badgeText: TroveL10n.t("day0.card.migrate.badge", fallback: "APFS 零占盘"),
                            badgeStyle: .active,
                            title: TroveL10n.t("day0.card.migrate.title", fallback: "从 Eagle 一键迁移"),
                            description: TroveL10n.t("day0.card.migrate.desc", fallback: "同卷 APFS 写时复制瞬时迁移，完整继承审片、情绪板与 AI 索引。"),
                            ctaTitle: TroveL10n.t("day0.card.migrate.cta", fallback: "一键迁移…"),
                            isPrimary: false
                        ) {
                            appState.openSetupWizard(.migrate(preselectedSource: nil))
                        }
                    }
                    .frame(maxWidth: stackWelcomeCards ? 420 : 740)
                }

                HStack(spacing: 12) {
                    Button {
                        appState.openLibraryPanel()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "folder.badge.plus")
                                .font(.system(size: 12, weight: .medium))
                            Text(TroveL10n.t("day0.open_existing", fallback: "打开已有资源库…"))
                                .font(.system(size: 12.5, weight: .medium))
                            Text("⌘O")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(TroveGlassTokens.inputWellFill, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
                                .allowsHitTesting(false)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle())
                    .troveNoFocusRing()

                    Button {
                        appState.openSetupWizard(.mountApplePhotos)
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "photo.on.rectangle.angled")
                                .font(.system(size: 12, weight: .medium))
                            Text(TroveL10n.t("day0.mount_apple_photos", fallback: "接入 Apple 照片…"))
                                .font(.system(size: 12.5, weight: .medium))
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(TroveGlassTokens.controlSurfaceFill, in: RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                                .strokeBorder(TroveGlassTokens.specularBorder, lineWidth: 0.6)
                                .allowsHitTesting(false)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous))
                    }
                    .buttonStyle(TroveRestrainedPressButtonStyle())
                    .troveNoFocusRing()

                    Text(TroveL10n.t("day0.drop_hint", fallback: "或直接将 .trovelib / .library / 本地文件夹拖入此窗口"))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                }

                let recentCanonPaths = Set(appState.recentLibraries.map {
                    URL(fileURLWithPath: $0.path).standardizedFileURL.resolvingSymlinksInPath().path
                })
                let uniqueCloudLibraries = appState.discoveredICloudLibraries.filter { cloudURL in
                    let canon = cloudURL.standardizedFileURL.resolvingSymlinksInPath().path
                    return !recentCanonPaths.contains(canon)
                }

                if !uniqueCloudLibraries.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        AISectionHeader(
                            TroveL10n.t("day0.icloud.header", fallback: "iCloud Drive 中的资源库"),
                            subtitle: TroveL10n.t("day0.icloud.subtitle", fallback: "自动发现 · 跨 Mac 云同步")
                        ) {
                            AIStatusBadge("iCloud Drive", style: .accent)
                        }

                        VStack(spacing: 6) {
                            ForEach(uniqueCloudLibraries.prefix(4), id: \.path) { cloudURL in
                                let displayName = cloudURL.deletingPathExtension().lastPathComponent
                                let detectedKind = AppState.detectLibraryKind(cloudURL.path) ?? .troveManaged
                                Button {
                                    appState.openLibrary(path: cloudURL.path)
                                } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "icloud.fill")
                                            .font(.system(size: 14))
                                            .foregroundStyle(Color.accentColor)
                                            .frame(width: 18)

                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 6) {
                                                Text(displayName)
                                                    .font(.subheadline.weight(.medium))
                                                    .foregroundStyle(.primary)
                                                    .lineLimit(1)
                                                LibraryKindBadge(kind: detectedKind, compact: true)
                                            }
                                            Text(cloudURL.path)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                                .truncationMode(.middle)
                                        }

                                        Spacer(minLength: 8)

                                        Text(TroveL10n.t("day0.action.open", fallback: "打开"))
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .troveGlassCard(cornerRadius: TroveGlassTokens.cardRadius)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                                .troveNoFocusRing()
                            }
                        }
                    }
                    .frame(maxWidth: 560)
                }

                if !appState.recentLibraries.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        AISectionHeader(TroveL10n.t("day0.recent.header", fallback: "最近打开的资源库")) {
                            if appState.recentLibraries.count > 5 {
                                Button {
                                    appState.openLibraryManager()
                                } label: {
                                    Text(TroveL10n.f("libmgr.day0.view_all", fallback: "管理全部 (%d)…", appState.recentLibraries.count))
                                        .font(.caption.weight(.medium).monospacedDigit())
                                        .foregroundStyle(Color.accentColor)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        VStack(spacing: 6) {
                            ForEach(appState.recentLibraries.prefix(5)) { rec in
                                let kind = rec.resolvedKind
                                let isCloudRec = appState.cloudProvider.isUbiquitousPath(URL(fileURLWithPath: rec.path))
                                HStack(spacing: 8) {
                                    Button {
                                        appState.openLibrary(path: rec.path)
                                    } label: {
                                        HStack(spacing: 10) {
                                            Image(systemName: rec.isApplePhotos ? "photo.on.rectangle.angled" : kind.sfSymbol)
                                                .font(.system(size: 14))
                                                .foregroundStyle(rec.isApplePhotos ? Color.pink : (kind == .eagleLegacy ? Color.orange : (kind == .inPlaceFolder ? Color.teal : Color.accentColor)))
                                                .frame(width: 18)

                                            VStack(alignment: .leading, spacing: 2) {
                                                HStack(spacing: 6) {
                                                    Text(rec.name)
                                                        .font(.subheadline.weight(.medium))
                                                        .foregroundStyle(.primary)
                                                        .lineLimit(1)
                                                    LibraryKindBadge(kind: kind, isApplePhotos: rec.isApplePhotos, compact: true)
                                                    if isCloudRec {
                                                        Image(systemName: "icloud.fill")
                                                            .font(.system(size: 10))
                                                            .foregroundStyle(Color.accentColor)
                                                            .help(TroveL10n.t("day0.recent.in_icloud", fallback: "位于 iCloud Drive"))
                                                    }
                                                }
                                                Text(rec.isApplePhotos ? TroveL10n.t("libmgr.path.apple_photos", fallback: "系统照片图库") : rec.path)
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                                    .lineLimit(1)
                                                    .truncationMode(.middle)
                                            }

                                            Spacer(minLength: 8)

                                            Text(TroveL10n.f("day0.item_count_fmt", fallback: "%@ 项", TroveFormat.count(rec.itemCount)))
                                                .font(.caption.monospacedDigit())
                                                .foregroundStyle(.secondary)
                                        }
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                                    .troveNoFocusRing()

                                    if kind == .eagleLegacy {
                                        TroveGlassPillButton(title: TroveL10n.t("day0.recent.migrate", fallback: "迁移"), style: .subtle, compact: true) {
                                            appState.openSetupWizard(.migrate(preselectedSource: rec.path))
                                        }
                                        .help(TroveL10n.t("day0.recent.migrate_help", fallback: "一键无损迁移为 .trovelib 原生库"))
                                    }
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .troveGlassCard(cornerRadius: TroveGlassTokens.cardRadius)
                            }
                        }
                    }
                    .frame(maxWidth: 560)
                }

                Spacer(minLength: 18)
            }
            .padding(.horizontal, 28)
            .padding(.vertical, 20)
            .frame(maxWidth: .infinity, minHeight: 540)
        }
        .troveSoftTopScrollEdge()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    isWelcomeDropTargeted ? Color.accentColor : Color.clear,
                    style: StrokeStyle(lineWidth: 2.5, dash: [8, 5])
                )
                .padding(14)
        )
        .troveMotion(TroveMotion.hover, value: isWelcomeDropTargeted, enabled: appState.displayOptions.enableAnimations)
        .onDrop(of: [.fileURL, .folder], isTargeted: $isWelcomeDropTargeted) { providers in
            onHandleDrop(providers)
        }
        .onAppear {
            appState.refreshDiscoveredICloudLibraries()
        }
    }

    private func welcomeOptionCard(
        icon: String,
        iconTint: Color,
        badgeText: String,
        badgeStyle: AIStatusBadge.Style,
        title: String,
        description: String,
        ctaTitle: String,
        isPrimary: Bool,
        action: @escaping () -> Void
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                Image(systemName: icon)
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(iconTint)
                    .symbolRenderingMode(.hierarchical)
                Spacer(minLength: 4)
                AIStatusBadge(badgeText, style: badgeStyle)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.callout.weight(.semibold))
                    .lineLimit(1)
                Text(description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 44, alignment: .topLeading)
            }

            Spacer(minLength: 2)

            TroveGlassPillButton(
                title: ctaTitle,
                style: isPrimary ? .accent : .subtle,
                fillWidth: true,
                compact: false,
                action: action
            )
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 164, alignment: .topLeading)
        .troveGlassCard(
            cornerRadius: TroveGlassTokens.popoverRadius - 2,
            borderTint: isPrimary ? Color.accentColor.opacity(0.36) : nil
        )
    }
}

// MARK: - v0.9.5 Window-Scoped Workbench Key Bridge (M Quick-File, T Quick-Tag, ⌘/ Shortcut Overlay)

private struct ContentWorkbenchKeyBridge: NSViewRepresentable {
    let appState: AppState

    @MainActor
    final class Coordinator {
        weak var attachedWindow: NSWindow?
        weak var appState: AppState?
        private nonisolated(unsafe) var monitorToken: Any?

        func attach(to win: NSWindow, appState: AppState) {
            self.appState = appState
            if attachedWindow === win && monitorToken != nil {
                return
            }
            detach()
            attachedWindow = win
            monitorToken = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self else { return event }
                return self.handleKeyDown(event)
            }
        }

        func detach() {
            if let token = monitorToken {
                NSEvent.removeMonitor(token)
                monitorToken = nil
            }
            attachedWindow = nil
        }

        private func isTextInputFocused(in win: NSWindow) -> Bool {
            guard let fr = win.firstResponder else { return false }
            if fr is NSTextView || fr is NSTextField || fr is NSSearchField {
                return true
            }
            return false
        }

        private func handleKeyDown(_ event: NSEvent) -> NSEvent? {
            guard let win = attachedWindow,
                  let st = appState,
                  event.window === win,
                  win.isKeyWindow,
                  win.attachedSheet == nil,
                  !st.privacyVault.isPrivacyShieldActive
            else {
                return event
            }

            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let chars = (event.charactersIgnoringModifiers ?? "").lowercased()

            // ⌘/ — Context-Aware Shortcut Cheat Sheet (works from any stage / canvas)
            if mods == .command && (chars == "/" || event.keyCode == 44) {
                if st.showQuickJump {
                    st.quickJumpLaunchMode = .standard
                    st.showQuickJump = false
                }
                st.showShortcutCheatSheet.toggle()
                return nil
            }

            // Single-key M (Quick File) and T (Quick Tag) — non-input main canvas/list/audio only
            guard mods.isEmpty,
                  !isTextInputFocused(in: win),
                  st.libHandle != nil,
                  !st.scope.isNonWallScope,
                  st.scope != .people,
                  st.lightboxItemIdx == nil,
                  st.compareItemIndices == nil,
                  st.surveyItemIndices == nil,
                  !st.showQuickJump,
                  !st.showShortcutCheatSheet
            else {
                return event
            }

            if chars == "m" || event.keyCode == 46 {
                st.openQuickJump(mode: .quickFileFolder)
                return nil
            }
            if chars == "t" || event.keyCode == 17 {
                st.openQuickJump(mode: .quickTag)
                return nil
            }

            return event
        }

        deinit {
            if let token = monitorToken {
                NSEvent.removeMonitor(token)
            }
        }
    }

    private final class AttachView: NSView {
        var onWindowChanged: ((NSWindow?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindowChanged?(window)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context: Context) -> NSView {
        let v = AttachView()
        v.onWindowChanged = { win in
            if let win {
                context.coordinator.attach(to: win, appState: appState)
            } else {
                context.coordinator.detach()
            }
        }
        return v
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let win = nsView.window {
            context.coordinator.attach(to: win, appState: appState)
        }
    }

    static func dismantleNSView(_ nsView: NSView, coordinator: Coordinator) {
        coordinator.detach()
    }
}
