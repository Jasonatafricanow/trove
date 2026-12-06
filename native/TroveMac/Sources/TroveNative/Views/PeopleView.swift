import AppKit
import Combine
import SwiftUI

private struct PendingNamedMerge: Identifiable {
    let id = UUID()
    let candidates: [FacePersonRecord]
    let namedCandidates: [FacePersonRecord]
    let clearSelectionOnComplete: Bool
}

private struct PeopleCoarseState: Equatable {
    var people: [FacePersonRecord]
    var totalFaces: Int
    var ignoredFacesCount: Int
    var scannedItemsCount: Int
    var mergeSuggestions: [FaceMergeSuggestion]
    var isScanning: Bool
    var activeModelId: String
    var activeFacePackId: String
    var readyPackIds: Set<String>
    var isDownloadActive: Bool

    var isFaceReady: Bool {
        readyPackIds.contains(activeFacePackId)
    }

    static let empty = PeopleCoarseState(
        people: [],
        totalFaces: 0,
        ignoredFacesCount: 0,
        scannedItemsCount: 0,
        mergeSuggestions: [],
        isScanning: false,
        activeModelId: "",
        activeFacePackId: "",
        readyPackIds: [],
        isDownloadActive: false
    )

    @MainActor
    static func snapshot(faceEngine: FaceRecognitionEngine, aiModels: AIModelManager) -> PeopleCoarseState {
        PeopleCoarseState(
            people: faceEngine.people,
            totalFaces: faceEngine.totalFaces,
            ignoredFacesCount: faceEngine.ignoredFacesCount,
            scannedItemsCount: faceEngine.scannedItemsCount,
            mergeSuggestions: faceEngine.mergeSuggestions,
            isScanning: faceEngine.isScanning,
            activeModelId: faceEngine.activeModelId,
            activeFacePackId: aiModels.activeFacePackId,
            readyPackIds: aiModels.readyPackIds,
            isDownloadActive: aiModels.downloadProgress.isActive
        )
    }
}

/// Stable Combine subscription holder for `PeopleView` so SwiftUI rebuilds never tear down
/// and re-subscribe all 10 coarse face/model publishers on every keystroke or tab change.
@MainActor
private final class PeopleCoarseObserver: ObservableObject {
    @Published private(set) var state: PeopleCoarseState

    private var boundEngineId: ObjectIdentifier?
    private var boundModelsId: ObjectIdentifier?
    private var cancellables: Set<AnyCancellable> = []

    init(faceEngine: FaceRecognitionEngine, aiModels: AIModelManager) {
        self.state = PeopleCoarseState.snapshot(faceEngine: faceEngine, aiModels: aiModels)
        bind(faceEngine: faceEngine, aiModels: aiModels)
    }

    func bind(faceEngine: FaceRecognitionEngine, aiModels: AIModelManager) {
        let engineId = ObjectIdentifier(faceEngine)
        let modelsId = ObjectIdentifier(aiModels)
        if boundEngineId == engineId && boundModelsId == modelsId && !cancellables.isEmpty {
            return
        }
        boundEngineId = engineId
        boundModelsId = modelsId
        cancellables.removeAll()

        let snap = PeopleCoarseState.snapshot(faceEngine: faceEngine, aiModels: aiModels)
        if snap != state {
            state = snap
        }

        faceEngine.$people.dropFirst().removeDuplicates()
            .sink { [weak self] val in self?.mutate { $0.people = val } }
            .store(in: &cancellables)
        faceEngine.$totalFaces.dropFirst().removeDuplicates()
            .sink { [weak self] val in self?.mutate { $0.totalFaces = val } }
            .store(in: &cancellables)
        faceEngine.$ignoredFacesCount.dropFirst().removeDuplicates()
            .sink { [weak self] val in self?.mutate { $0.ignoredFacesCount = val } }
            .store(in: &cancellables)
        faceEngine.$scannedItemsCount.dropFirst().removeDuplicates()
            .sink { [weak self] val in self?.mutate { $0.scannedItemsCount = val } }
            .store(in: &cancellables)
        faceEngine.$mergeSuggestions.dropFirst().removeDuplicates()
            .sink { [weak self] val in self?.mutate { $0.mergeSuggestions = val } }
            .store(in: &cancellables)
        faceEngine.$isScanning.dropFirst().removeDuplicates()
            .sink { [weak self] val in self?.mutate { $0.isScanning = val } }
            .store(in: &cancellables)
        faceEngine.$activeModelId.dropFirst().removeDuplicates()
            .sink { [weak self] val in self?.mutate { $0.activeModelId = val } }
            .store(in: &cancellables)
        aiModels.$activeFacePackId.dropFirst().removeDuplicates()
            .sink { [weak self] val in self?.mutate { $0.activeFacePackId = val } }
            .store(in: &cancellables)
        aiModels.$readyPackIds.dropFirst().removeDuplicates()
            .sink { [weak self] val in self?.mutate { $0.readyPackIds = val } }
            .store(in: &cancellables)
        aiModels.$downloadProgress.dropFirst().map(\.isActive).removeDuplicates()
            .sink { [weak self] val in self?.mutate { $0.isDownloadActive = val } }
            .store(in: &cancellables)
    }

    private func mutate(_ update: (inout PeopleCoarseState) -> Void) {
        var next = state
        update(&next)
        if next != state {
            state = next
        }
    }
}

struct PeopleView: View {
    @ObservedObject var appState: AppState
    let faceEngine: FaceRecognitionEngine
    let aiModels: AIModelManager

    @ObservedObject private var privacyVault = PrivacyVaultController.shared
    @StateObject private var coarseObserver: PeopleCoarseObserver
    @ViewState private var cachedPeopleState: PeopleComputedState = .empty

    private var coarse: PeopleCoarseState { coarseObserver.state }

    private var isVaultLockedForCurrentLibrary: Bool {
        !privacyVault.hiddenFolderIds(folderTree: appState.folderTree, libraryKey: appState.currentVaultLibraryKey).isEmpty
    }

    private func vaultSafeCoverPath(for personId: String) -> String? {
        if isVaultLockedForCurrentLibrary {
            return faceEngine.safeCoverImagePath(for: personId) { appState.isItemHiddenInLockedVault(itemId: $0) }
        }
        return faceEngine.coverImagePath(for: personId)
    }

    private var filterText: String {
        get { appState.peopleBrowseState.filterText }
        nonmutating set { appState.peopleBrowseState.filterText = newValue }
    }
    private var activeTab: PeopleFilterTab {
        get { appState.peopleBrowseState.activeTab }
        nonmutating set { appState.peopleBrowseState.activeTab = newValue }
    }
    private var sortMode: PeopleSortMode {
        get { appState.peopleBrowseState.sortMode }
        nonmutating set { appState.peopleBrowseState.sortMode = newValue }
    }
    private var expandSingletons: Bool {
        get { appState.peopleBrowseState.expandSingletons }
        nonmutating set { appState.peopleBrowseState.expandSingletons = newValue }
    }

    @ViewState private var isBatchMode: Bool = false
    @ViewState private var selectedPids: Set<String> = []

    @ViewState private var showThresholdPopover: Bool = false
    @ViewState private var thresholdDraft: Float = 0.48

    @ViewState private var renamingPerson: FacePersonRecord? = nil
    @ViewState private var mergingSource: FacePersonRecord? = nil
    @ViewState private var detailPerson: FacePersonRecord? = nil
    @ViewState private var showIgnoredFacesTrash: Bool = false
    @ViewState private var pendingNamedMerge: PendingNamedMerge? = nil
    @ViewState private var hasAmbientAudioDock: Bool = AmbientAudioEngine.shared.currentAssetId != nil

    private enum CoreSegment: String, CaseIterable, Identifiable {
        case all
        case favorite
        case named
        case unnamed

        var id: String { rawValue }

        var label: String {
            switch self {
            case .all: return TroveL10n.t("people.tab.all", fallback: "全部")
            case .favorite: return TroveL10n.t("people.tab.favorite", fallback: "收藏")
            case .named: return TroveL10n.t("people.tab.named", fallback: "已命名")
            case .unnamed: return TroveL10n.t("people.tab.unnamed", fallback: "未命名")
            }
        }

        var filterTab: PeopleFilterTab {
            switch self {
            case .all: return .all
            case .favorite: return .favorite
            case .named: return .named
            case .unnamed: return .unnamed
            }
        }

        init?(tab: PeopleFilterTab) {
            switch tab {
            case .all: self = .all
            case .favorite: self = .favorite
            case .named: self = .named
            case .unnamed: self = .unnamed
            case .single, .hidden: return nil
            }
        }
    }

    private struct PeopleComputedState {
        var tabCounts: [PeopleFilterTab: Int]
        var filtered: [FacePersonRecord]
        var favs: [FacePersonRecord]
        var named: [FacePersonRecord]
        var unnamedMulti: [FacePersonRecord]
        var unnamedSingle: [FacePersonRecord]
        var peopleById: [String: FacePersonRecord]

        static let empty = PeopleComputedState(
            tabCounts: [.all: 0, .favorite: 0, .named: 0, .unnamed: 0, .single: 0, .hidden: 0],
            filtered: [],
            favs: [],
            named: [],
            unnamedMulti: [],
            unnamedSingle: [],
            peopleById: [:]
        )
    }

    init(appState: AppState) {
        self.appState = appState
        self.faceEngine = appState.faceEngine
        self.aiModels = appState.aiModels
        let observer = PeopleCoarseObserver(faceEngine: appState.faceEngine, aiModels: appState.aiModels)
        self._coarseObserver = StateObject(wrappedValue: observer)
        let browse = appState.peopleBrowseState
        self._cachedPeopleState = ViewState(
            wrappedValue: Self.computePeopleState(
                for: observer.state.people,
                filterText: browse.filterText,
                activeTab: browse.activeTab,
                sortMode: browse.sortMode
            )
        )
    }

    private var hasSearchQuery: Bool {
        !filterText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var isSecondaryFilterActive: Bool {
        activeTab == .single || activeTab == .hidden
    }

    private var coreSegmentBinding: Binding<CoreSegment> {
        Binding(
            get: { CoreSegment(tab: activeTab) ?? .all },
            set: { activeTab = $0.filterTab }
        )
    }

    /// Computes all tab counts, lookup dict, filtered+sorted list, and (for `.all`) all 4 section buckets in a single pass.
    private static func computePeopleState(
        for people: [FacePersonRecord],
        filterText: String,
        activeTab: PeopleFilterTab,
        sortMode: PeopleSortMode
    ) -> PeopleComputedState {
        let q = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var counts: [PeopleFilterTab: Int] = [
            .all: 0, .favorite: 0, .named: 0, .unnamed: 0, .single: 0, .hidden: 0,
        ]
        var matched: [FacePersonRecord] = []
        matched.reserveCapacity(people.count)
        var byId: [String: FacePersonRecord] = [:]
        byId.reserveCapacity(people.count)

        for p in people {
            byId[p.id] = p
            let isHidden = p.hidden ?? false
            let isFav = p.favorite ?? false
            if isHidden {
                counts[.hidden, default: 0] += 1
            } else {
                if p.n > 0 { counts[.all, default: 0] += 1 }
                if isFav { counts[.favorite, default: 0] += 1 }
                if p.isNamed {
                    counts[.named, default: 0] += 1
                } else {
                    counts[.unnamed, default: 0] += 1
                }
                if p.n == 1 { counts[.single, default: 0] += 1 }
            }

            let inActiveTab: Bool
            switch activeTab {
            case .all: inActiveTab = !isHidden && p.n > 0
            case .favorite: inActiveTab = !isHidden && isFav
            case .named: inActiveTab = !isHidden && p.isNamed
            case .unnamed: inActiveTab = !isHidden && !p.isNamed
            case .single: inActiveTab = !isHidden && p.n == 1
            case .hidden: inActiveTab = isHidden
            }
            guard inActiveTab else { continue }

            if !q.isEmpty {
                let hit = p.displayLabel.lowercased().contains(q)
                    || p.name.lowercased().contains(q)
                    || p.id.lowercased().contains(q)
                guard hit else { continue }
            }
            matched.append(p)
        }

        let sorted = Self.sortedPeople(matched, mode: sortMode)
        var favs: [FacePersonRecord] = []
        var named: [FacePersonRecord] = []
        var unnamedMulti: [FacePersonRecord] = []
        var unnamedSingle: [FacePersonRecord] = []
        if activeTab == .all {
            for p in sorted {
                if p.favorite ?? false {
                    favs.append(p)
                } else if p.isNamed {
                    named.append(p)
                } else if p.n >= 2 {
                    unnamedMulti.append(p)
                } else if p.n == 1 {
                    unnamedSingle.append(p)
                }
            }
        }

        return PeopleComputedState(
            tabCounts: counts,
            filtered: sorted,
            favs: favs,
            named: named,
            unnamedMulti: unnamedMulti,
            unnamedSingle: unnamedSingle,
            peopleById: byId
        )
    }

    private func refreshCachedPeopleState(using people: [FacePersonRecord]? = nil, pruneSelectionToVisible: Bool = false) {
        let base = people ?? coarse.people
        let src: [FacePersonRecord] = isVaultLockedForCurrentLibrary
            ? faceEngine.visiblePeople { appState.isItemHiddenInLockedVault(itemId: $0) }
            : base
        cachedPeopleState = Self.computePeopleState(
            for: src,
            filterText: filterText,
            activeTab: activeTab,
            sortMode: sortMode
        )
        if !selectedPids.isEmpty {
            if pruneSelectionToVisible {
                selectedPids.formIntersection(Set(cachedPeopleState.filtered.map(\.id)))
            } else {
                selectedPids.formIntersection(Set(cachedPeopleState.peopleById.keys))
            }
        }
    }

    private static func sortedPeople(_ list: [FacePersonRecord], mode: PeopleSortMode) -> [FacePersonRecord] {
        switch mode {
        case .count:
            return list.sorted {
                if $0.n != $1.n { return $0.n > $1.n }
                return $0.seq < $1.seq
            }
        case .name:
            return list.sorted {
                if $0.isNamed != $1.isNamed { return $0.isNamed }
                let cmp = $0.displayLabel.localizedStandardCompare($1.displayLabel)
                if cmp != .orderedSame { return cmp == .orderedAscending }
                return $0.n > $1.n
            }
        case .seq:
            return list.sorted { $0.seq < $1.seq }
        }
    }

    var body: some View {
        let computed = cachedPeopleState
        let showModelMismatch = !coarse.isScanning
            && (!coarse.people.isEmpty || coarse.totalFaces > 0)
            && !coarse.activeModelId.isEmpty
            && coarse.activeModelId != coarse.activeFacePackId

        ZStack(alignment: .bottom) {
            VStack(alignment: .leading, spacing: 14) {
                controlBar(
                    computed: computed,
                    isModelMismatch: showModelMismatch
                )
                .padding(.horizontal, 24)
                .padding(.top, 4)

                if showModelMismatch {
                    modelMismatchBanner
                        .padding(.horizontal, 24)
                }

                if coarse.people.isEmpty && coarse.isScanning {
                    PeopleScanningEmptyStateView(faceEngine: faceEngine)
                } else if coarse.people.isEmpty {
                    emptyPeopleState
                } else if computed.filtered.isEmpty {
                    filteredEmptyState(hiddenCount: computed.tabCounts[.hidden, default: 0])
                } else {
                    peopleGridScrollView(computed: computed)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if isBatchMode && !selectedPids.isEmpty {
                batchFloatingBar(peopleById: computed.peopleById)
                    .padding(.bottom, hasAmbientAudioDock ? 78 : 22)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.16), value: isBatchMode)
        .animation(.easeOut(duration: 0.16), value: selectedPids.isEmpty)
        .animation(.easeOut(duration: 0.16), value: hasAmbientAudioDock)
        .onReceive(AmbientAudioEngine.shared.$currentAssetId) { assetId in
            let hasDock = assetId != nil
            if hasAmbientAudioDock != hasDock {
                hasAmbientAudioDock = hasDock
            }
        }
        .onAppear {
            coarseObserver.bind(faceEngine: faceEngine, aiModels: aiModels)
            refreshCachedPeopleState(using: coarseObserver.state.people)
            thresholdDraft = faceEngine.clusterThreshold
            hasAmbientAudioDock = AmbientAudioEngine.shared.currentAssetId != nil
        }
        .troveOnChange(of: ObjectIdentifier(faceEngine)) { _, _ in
            coarseObserver.bind(faceEngine: faceEngine, aiModels: aiModels)
            refreshCachedPeopleState(using: coarseObserver.state.people, pruneSelectionToVisible: true)
        }
        .troveOnChange(of: ObjectIdentifier(aiModels)) { _, _ in
            coarseObserver.bind(faceEngine: faceEngine, aiModels: aiModels)
        }
        .troveOnChange(of: coarseObserver.state.people) { _, nextPeople in
            refreshCachedPeopleState(using: nextPeople, pruneSelectionToVisible: true)
        }
        .troveOnChange(of: appState.peopleBrowseState.filterText) { _, _ in
            refreshCachedPeopleState(pruneSelectionToVisible: true)
        }
        .troveOnChange(of: appState.peopleBrowseState.activeTab) { _, _ in
            refreshCachedPeopleState(pruneSelectionToVisible: true)
        }
        .troveOnChange(of: appState.peopleBrowseState.sortMode) { _, _ in
            refreshCachedPeopleState()
        }
        .troveOnChange(of: privacyVault.stateRevision) { _, _ in
            refreshCachedPeopleState(pruneSelectionToVisible: true)
        }
        .sheet(item: $renamingPerson) { person in
            PersonRenameSheet(appState: appState, faceEngine: faceEngine, person: person)
        }
        .sheet(item: $mergingSource) { src in
            PersonMergeSheet(appState: appState, faceEngine: faceEngine, source: src)
        }
        .sheet(item: $detailPerson) { person in
            PersonFacesDetailSheet(
                appState: appState,
                faceEngine: faceEngine,
                person: person,
                onRequestRename: { p in
                    detailPerson = nil
                    DispatchQueue.main.async {
                        renamingPerson = p
                    }
                },
                onOpenItemInLightbox: { itemId in
                    detailPerson = nil
                    appState.openItemInLightboxFromPeople(itemId: itemId, highlightPersonId: person.id)
                }
            )
        }
        .sheet(isPresented: $showIgnoredFacesTrash) {
            IgnoredFacesTrashSheet(appState: appState, faceEngine: faceEngine)
        }
        .sheet(item: $pendingNamedMerge) { pending in
            namedMergePickerSheet(pending)
        }
    }

    // MARK: - Unified Control Bar (No Duplicate Window Title or Search Bar)

    private func controlBar(computed: PeopleComputedState, isModelMismatch: Bool) -> some View {
        let singleCount = computed.tabCounts[.single, default: 0]
        let hiddenCount = computed.tabCounts[.hidden, default: 0]
        let hasPeopleOrSecondary = !coarse.people.isEmpty || isSecondaryFilterActive

        return HStack(alignment: .center, spacing: 10) {
            if hasPeopleOrSecondary {
                if isSecondaryFilterActive {
                    secondaryFilterBanner(count: computed.filtered.count)
                } else {
                    Picker(TroveL10n.t("people.filter.category_a11y", fallback: "人物分类"), selection: coreSegmentBinding) {
                        ForEach(CoreSegment.allCases) { seg in
                            Text(seg.label).tag(seg)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(maxWidth: 296)

                    if activeTab != .all || hasSearchQuery {
                        Text(TroveL10n.f("people.count_fmt", fallback: "%d 位人物", computed.filtered.count))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            Spacer(minLength: 10)

            if coarse.isScanning {
                PeopleScanningStatusPill(faceEngine: faceEngine)
            } else if !coarse.isFaceReady && coarse.isDownloadActive {
                PeopleDownloadingStatusPill(aiModels: aiModels)
            } else {
                scanOrInstallButton(isModelMismatch: isModelMismatch)
            }

            if !coarse.people.isEmpty {
                Menu {
                    ForEach(PeopleSortMode.allCases) { mode in
                        Button {
                            sortMode = mode
                        } label: {
                            if sortMode == mode {
                                Label(mode.label, systemImage: "checkmark")
                            } else {
                                Text(mode.label)
                            }
                        }
                    }
                } label: {
                    Image(systemName: "arrow.up.arrow.down")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(Circle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help(TroveL10n.f("people.sort.help_fmt", fallback: "排序方式：%@", sortMode.label))
                .accessibilityLabel(TroveL10n.t("people.menu.sort", fallback: "排序方式"))

                if isBatchMode {
                    Button(TroveL10n.t("common.done", fallback: "完成")) {
                        isBatchMode = false
                        selectedPids.removeAll()
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.regular)
                } else {
                    Button(TroveL10n.t("people.action.select", fallback: "选择")) {
                        isBatchMode = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
            }

            moreOptionsMenu(singleCount: singleCount, hiddenCount: hiddenCount)
        }
    }

    private var modelMismatchBanner: some View {
        let useProminent = !isBatchMode && !coarse.people.isEmpty
        let packDisplayName = AIModelManager.spec(for: coarse.activeFacePackId)?.displayName ?? aiModels.activeFaceSpec.displayName

        return HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 13))
                .foregroundStyle(.orange)

            Text(TroveL10n.f("people.banner.model_mismatch_fmt", fallback: "已切换至「%@」，重新识别后生效", packDisplayName))
                .font(.callout)
                .foregroundStyle(.primary)
                .lineLimit(2)

            Spacer(minLength: 8)

            if useProminent {
                Button(TroveL10n.t("people.action.rescan", fallback: "重新识别")) {
                    faceEngine.scanLibrary(appState: appState, forceRescan: true)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(appState.libHandle == nil || coarse.isScanning)
            } else {
                Button(TroveL10n.t("people.action.rescan", fallback: "重新识别")) {
                    faceEngine.scanLibrary(appState: appState, forceRescan: true)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(appState.libHandle == nil || coarse.isScanning)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            Color.orange.opacity(0.10),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 0.6)
        )
    }

    @ViewBuilder
    private func scanOrInstallButton(isModelMismatch: Bool) -> some View {
        let hasScannedData = !coarse.people.isEmpty || coarse.scannedItemsCount > 0
        let labelTitle: String = {
            if !coarse.isFaceReady { return TroveL10n.t("people.action.install_model", fallback: "安装模型…") }
            return hasScannedData
                ? TroveL10n.t("people.action.update_scan", fallback: "更新识别")
                : TroveL10n.t("people.action.start_scan", fallback: "开始识别")
        }()
        let action: () -> Void = {
            if coarse.isFaceReady {
                faceEngine.scanLibrary(appState: appState)
            } else {
                appState.openAIStudio(tab: .models)
            }
        }
        // Calm macOS hierarchy: keep "Update Scan" as calm .bordered when already scanned;
        // reserve .borderedProminent for Day-0 "Start Scan" (handled in empty state) or model-mismatch banner.
        let useProminent = !isBatchMode && !hasScannedData && coarse.isFaceReady && !isModelMismatch

        if useProminent {
            Button(labelTitle, action: action)
                .buttonStyle(.borderedProminent)
                .disabled(coarse.isFaceReady && appState.libHandle == nil)
        } else {
            Button(labelTitle, action: action)
                .buttonStyle(.bordered)
                .disabled(coarse.isFaceReady && appState.libHandle == nil)
        }
    }

    private func moreOptionsMenu(singleCount: Int, hiddenCount: Int) -> some View {
        Menu {
            Button {
                thresholdDraft = faceEngine.clusterThreshold
                DispatchQueue.main.async {
                    showThresholdPopover = true
                }
            } label: {
                Label(TroveL10n.t("people.menu.options", fallback: "识别与聚类选项…"), systemImage: "slider.horizontal.3")
            }

            Divider()

            Button {
                activeTab = (activeTab == .single) ? .all : .single
            } label: {
                if activeTab == .single {
                    Label(TroveL10n.f("people.menu.single_only_fmt", fallback: "仅看单张脸 (%d)", singleCount), systemImage: "checkmark")
                } else {
                    Text(TroveL10n.f("people.menu.single_only_fmt", fallback: "仅看单张脸 (%d)", singleCount))
                }
            }

            Button {
                activeTab = (activeTab == .hidden) ? .all : .hidden
            } label: {
                if activeTab == .hidden {
                    Label(TroveL10n.f("people.menu.view_hidden_fmt", fallback: "查看已隐藏人物 (%d)", hiddenCount), systemImage: "checkmark")
                } else {
                    Text(TroveL10n.f("people.menu.view_hidden_fmt", fallback: "查看已隐藏人物 (%d)", hiddenCount))
                }
            }

            Button {
                showIgnoredFacesTrash = true
            } label: {
                Label(
                    TroveL10n.f("people.menu.ignored_trash_fmt", fallback: "已忽略人脸回收站 (%d)…", coarse.ignoredFacesCount),
                    systemImage: "person.crop.circle.badge.xmark"
                )
            }

            Divider()

            Button {
                appState.openAIStudio(tab: .models)
            } label: {
                Label(TroveL10n.t("people.menu.manage_models", fallback: "管理模型…"), systemImage: "sparkles")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 16))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Circle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(TroveL10n.t("people.menu.more_help", fallback: "更多选项"))
        .accessibilityLabel(TroveL10n.t("people.menu.more_help", fallback: "更多选项"))
        .popover(isPresented: $showThresholdPopover, arrowEdge: .bottom) {
            PeopleRecognitionOptionsPopoverView(
                appState: appState,
                faceEngine: faceEngine,
                aiModels: aiModels,
                thresholdDraft: $thresholdDraft,
                showThresholdPopover: $showThresholdPopover
            )
        }
    }

    private func secondaryFilterBanner(count: Int) -> some View {
        let icon = activeTab == .hidden ? "eye.slash" : "person"
        let title = activeTab == .hidden
            ? TroveL10n.f("people.banner.hidden_count_fmt", fallback: "已隐藏人物 · %d 位", count)
            : TroveL10n.f("people.banner.single_count_fmt", fallback: "仅看单张脸 · %d 位", count)

        return HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(title)
                .font(.subheadline.weight(.medium).monospacedDigit())
                .foregroundStyle(.primary)

            Button(TroveL10n.t("people.action.back_to_all", fallback: "返回全部")) {
                activeTab = .all
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .troveRecessedWell(cornerRadius: 16)
    }

    // MARK: - Smart Merge Suggestions

    private func mergeSuggestionsStrip(peopleById: [String: FacePersonRecord]) -> some View {
        let visibleSuggestions = coarse.mergeSuggestions.filter { peopleById[$0.pidA] != nil && peopleById[$0.pidB] != nil }
        return Group {
            if !visibleSuggestions.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text(TroveL10n.t("people.suggestions.title", fallback: "可能为同一人"))
                            .font(.headline)
                            .foregroundStyle(.primary)
                        Text("\(visibleSuggestions.count)")
                            .font(.subheadline.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 24)

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 12) {
                            ForEach(visibleSuggestions) { sug in
                                if let pa = peopleById[sug.pidA], let pb = peopleById[sug.pidB] {
                                    HStack(spacing: 12) {
                                        HStack(spacing: -8) {
                                            Button {
                                                appState.setScope(.person(pa.displayLabel))
                                            } label: {
                                                PersonAvatarView(
                                                    path: vaultSafeCoverPath(for: pa.id),
                                                    size: 36,
                                                    reloadToken: pa.cover
                                                )
                                            }
                                            .buttonStyle(.plain)
                                            .help(TroveL10n.f("people.suggestions.inspect_help_fmt", fallback: "查看「%@」的素材", pa.displayLabel))
                                            .accessibilityLabel(TroveL10n.f("people.suggestions.inspect_help_fmt", fallback: "查看「%@」的素材", pa.displayLabel))

                                            Button {
                                                appState.setScope(.person(pb.displayLabel))
                                            } label: {
                                                PersonAvatarView(
                                                    path: vaultSafeCoverPath(for: pb.id),
                                                    size: 36,
                                                    reloadToken: pb.cover
                                                )
                                        .overlay(
                                            Circle()
                                                .strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5)
                                        )
                                    }
                                    .buttonStyle(.plain)
                                    .help(TroveL10n.f("people.suggestions.inspect_help_fmt", fallback: "查看「%@」的素材", pb.displayLabel))
                                    .accessibilityLabel(TroveL10n.f("people.suggestions.inspect_help_fmt", fallback: "查看「%@」的素材", pb.displayLabel))
                                }

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 4) {
                                        Button(pa.displayLabel) {
                                            appState.setScope(.person(pa.displayLabel))
                                        }
                                        .buttonStyle(.plain)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .help(TroveL10n.f("people.suggestions.inspect_help_fmt", fallback: "查看「%@」的素材", pa.displayLabel))

                                        Text(TroveL10n.t("people.suggestions.and", fallback: "与"))
                                            .font(.subheadline)
                                            .foregroundStyle(.secondary)

                                        Button(pb.displayLabel) {
                                            appState.setScope(.person(pb.displayLabel))
                                        }
                                        .buttonStyle(.plain)
                                        .font(.subheadline.weight(.medium))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                        .help(TroveL10n.f("people.suggestions.inspect_help_fmt", fallback: "查看「%@」的素材", pb.displayLabel))
                                    }

                                    Text(
                                        TroveL10n.f(
                                            "people.suggestions.meta_fmt",
                                            fallback: "相似度 %d%% · 共 %d 张人脸",
                                            Int((sug.similarity * 100).rounded()),
                                            pa.n + pb.n
                                        )
                                    )
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                }

                                HStack(spacing: 6) {
                                    Button(TroveL10n.t("people.suggestions.merge", fallback: "合并")) {
                                        initiateSafeMerge(candidates: [pa, pb], clearSelectionOnComplete: false)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)

                                    Button(TroveL10n.t("people.suggestions.dismiss", fallback: "忽略")) {
                                        faceEngine.dismissMergeSuggestion(pidA: sug.pidA, pidB: sug.pidB, appState: appState)
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 10)
                            .troveRecessedWell(cornerRadius: 12)
                        }
                    }
                }
                .padding(.horizontal, 24)
                .padding(.vertical, 2)
            }
        }
            }
        }
    }

    // MARK: - Empty States

    @ViewBuilder
    private var emptyPeopleState: some View {
        if !coarse.isFaceReady {
            PeopleModelDownloadEmptyStateView(appState: appState, aiModels: aiModels)
        } else {
            TroveEmptyStateView {
                Label(TroveL10n.t("people.empty.title", fallback: "尚无人物"), systemImage: "person.2")
            } description: {
                Text(TroveL10n.t("people.empty.desc", fallback: "扫描资源库中的照片，自动在本地识别并聚合相同人物。"))
            } actions: {
                Button {
                    faceEngine.scanLibrary(appState: appState)
                } label: {
                    Label(TroveL10n.t("people.action.start_scan", fallback: "开始识别"), systemImage: "person.2")
                }
                .buttonStyle(.borderedProminent)
                .disabled(appState.libHandle == nil)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func filteredEmptyState(hiddenCount: Int) -> some View {
        TroveEmptyStateView {
            Label(
                hasSearchQuery
                    ? TroveL10n.t("people.empty.search_title", fallback: "未找到匹配的人物")
                    : TroveL10n.t("people.empty.filtered_title", fallback: "暂无符合条件的人物"),
                systemImage: "person.crop.circle.badge.questionmark"
            )
        } description: {
            Text(
                hasSearchQuery
                    ? TroveL10n.t("people.empty.search_desc", fallback: "请尝试其他姓名关键词，或清除筛选条件。")
                    : (activeTab == .all && hiddenCount > 0
                        ? TroveL10n.t("people.empty.all_hidden_desc", fallback: "所有人物当前均已隐藏，可查看已隐藏人物以恢复显示。")
                        : TroveL10n.t("people.empty.filtered_desc", fallback: "可以切换到其他视图，或扫描资源库以更新人物列表。"))
            )
        } actions: {
            if hasSearchQuery {
                Button(TroveL10n.t("people.action.clear_filter", fallback: "清除筛选")) {
                    filterText = ""
                }
                .buttonStyle(.bordered)
            } else if activeTab != .all {
                Button(TroveL10n.t("people.action.back_to_all", fallback: "返回全部")) {
                    activeTab = .all
                }
                .buttonStyle(.bordered)
            } else if hiddenCount > 0 {
                Button(TroveL10n.t("people.action.view_hidden", fallback: "查看已隐藏人物")) {
                    activeTab = .hidden
                }
                .buttonStyle(.bordered)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Portrait Grid & Sections

    private func peopleGridScrollView(computed: PeopleComputedState) -> some View {
        let cols = [GridItem(.adaptive(minimum: 132, maximum: 158), spacing: 20)]
        let showMergeStrip = !coarse.mergeSuggestions.isEmpty && !isBatchMode && activeTab != .hidden

        return ScrollView {
            VStack(alignment: .leading, spacing: 28) {
                if showMergeStrip {
                    mergeSuggestionsStrip(peopleById: computed.peopleById)
                }

                VStack(alignment: .leading, spacing: 28) {
                    if activeTab == .all {
                        if !computed.favs.isEmpty {
                            VStack(alignment: .leading, spacing: 14) {
                                sectionHeader(TroveL10n.t("people.tab.favorite", fallback: "收藏"), count: computed.favs.count)
                                LazyVGrid(columns: cols, spacing: 20) {
                                    ForEach(computed.favs) { portraitCell(for: $0) }
                                }
                            }
                        }

                        if !computed.named.isEmpty {
                            VStack(alignment: .leading, spacing: 14) {
                                sectionHeader(TroveL10n.t("people.tab.named", fallback: "已命名"), count: computed.named.count)
                                LazyVGrid(columns: cols, spacing: 20) {
                                    ForEach(computed.named) { portraitCell(for: $0) }
                                }
                            }
                        }

                        if !computed.unnamedMulti.isEmpty {
                            VStack(alignment: .leading, spacing: 14) {
                                sectionHeader(TroveL10n.t("people.tab.unnamed", fallback: "未命名"), count: computed.unnamedMulti.count)
                                LazyVGrid(columns: cols, spacing: 20) {
                                    ForEach(computed.unnamedMulti) { portraitCell(for: $0) }
                                }
                            }
                        }

                        if !computed.unnamedSingle.isEmpty {
                            let onlySingletonsExist = computed.favs.isEmpty && computed.named.isEmpty && computed.unnamedMulti.isEmpty
                            let expandedBinding = Binding<Bool>(
                                get: { hasSearchQuery || onlySingletonsExist || expandSingletons },
                                set: { expandSingletons = $0 }
                            )
                            DisclosureGroup(isExpanded: expandedBinding) {
                                LazyVGrid(columns: cols, spacing: 20) {
                                    ForEach(computed.unnamedSingle) { portraitCell(for: $0) }
                                }
                                .padding(.top, 14)
                            } label: {
                                HStack(alignment: .firstTextBaseline, spacing: 6) {
                                    Text(TroveL10n.t("people.section.single_face", fallback: "单张人脸"))
                                        .font(.headline)
                                        .foregroundStyle(.secondary)
                                    Text("\(computed.unnamedSingle.count)")
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }
                    } else {
                        LazyVGrid(columns: cols, spacing: 20) {
                            ForEach(computed.filtered) { portraitCell(for: $0) }
                        }
                    }
                }
                .padding(.horizontal, 24)
            }
            .padding(.top, 6)
            .padding(.bottom, (isBatchMode && !selectedPids.isEmpty ? 96 : 64) + (hasAmbientAudioDock ? 64 : 0))
        }
        .troveSoftTopScrollEdge()
    }

    private func sectionHeader(_ title: String, count: Int) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)
            Text("\(count)")
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }

    private func portraitCell(for person: FacePersonRecord) -> some View {
        let isSelected = selectedPids.contains(person.id)
        let coverPath = vaultSafeCoverPath(for: person.id)

        return PersonPortraitCell(
            person: person,
            coverPath: coverPath,
            isBatchMode: isBatchMode,
            isSelected: isSelected,
            onTap: {
                if isBatchMode {
                    if selectedPids.contains(person.id) {
                        selectedPids.remove(person.id)
                    } else {
                        selectedPids.insert(person.id)
                    }
                } else {
                    appState.setScope(.person(person.displayLabel))
                }
            }
        )
        .equatable()
        .contextMenu {
            Button(TroveL10n.t("people.ctx.filter_assets", fallback: "在图墙中筛选此人物素材")) {
                appState.setScope(.person(person.displayLabel))
            }
            Button(TroveL10n.f("people.action.manage_faces_count", fallback: "管理全部人脸 (%d 张)…", person.n)) {
                detailPerson = person
            }
            Divider()
            Button(TroveL10n.t("people.action.rename_ellipsis", fallback: "重命名…")) {
                renamingPerson = person
            }
            if coarse.people.count > 1 {
                Button(TroveL10n.t("people.action.merge_ellipsis", fallback: "合并到其他人物…")) {
                    mergingSource = person
                }
            }
            Button(person.favorite ?? false
                ? TroveL10n.t("people.action.unfavorite", fallback: "取消收藏")
                : TroveL10n.t("people.action.favorite", fallback: "设为收藏人物"))
            {
                faceEngine.toggleFavorite(pid: person.id, appState: appState)
            }
            Button(TroveL10n.f("people.action.write_tag_fmt", fallback: "将姓名写入素材标签 (#%@)", person.displayLabel)) {
                guard appState.isWritable else {
                    appState.showToast(appState.readOnlyReasonMessage, severity: .warning)
                    return
                }
                faceEngine.writePersonTagToLibrary(pid: person.id, appState: appState)
            }
            .disabled(!appState.isWritable)
            Divider()
            Button(person.hidden ?? false
                ? TroveL10n.t("people.action.unhide", fallback: "恢复显示")
                : TroveL10n.t("people.action.hide", fallback: "隐藏此人物"))
            {
                faceEngine.toggleHidden(pid: person.id, appState: appState)
            }
        }
    }

    // MARK: - Batch Action Bar

    private func batchFloatingBar(peopleById: [String: FacePersonRecord]) -> some View {
        let selectedPeople = selectedPids.compactMap { peopleById[$0] }
        let allSelectedHidden = !selectedPeople.isEmpty && selectedPeople.allSatisfy { $0.hidden ?? false }

        return HStack(spacing: 12) {
            Text(TroveL10n.f("people.batch.selected_fmt", fallback: "已选 %d 位人物", selectedPids.count))
                .font(.subheadline.weight(.medium).monospacedDigit())

            Divider().frame(height: 16)

            Button {
                let candidates = faceEngine.people.filter { selectedPids.contains($0.id) }
                initiateSafeMerge(candidates: candidates, clearSelectionOnComplete: true)
            } label: {
                Label(TroveL10n.t("people.batch.merge_selected", fallback: "合并所选"), systemImage: "arrow.triangle.merge")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(selectedPids.count < 2)

            Button {
                faceEngine.setHiddenBatch(pids: Array(selectedPids), hidden: !allSelectedHidden, appState: appState)
                selectedPids.removeAll()
            } label: {
                Label(
                    allSelectedHidden
                        ? TroveL10n.t("people.action.unhide", fallback: "恢复显示")
                        : TroveL10n.t("people.batch.hide_selected", fallback: "隐藏所选"),
                    systemImage: allSelectedHidden ? "eye" : "eye.slash"
                )
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel(
                allSelectedHidden
                    ? TroveL10n.t("people.batch.unhide_a11y", fallback: "恢复显示所选人物")
                    : TroveL10n.t("people.batch.hide_a11y", fallback: "隐藏所选人物")
            )

            Button(TroveL10n.t("people.batch.clear_selection", fallback: "取消选择")) {
                selectedPids.removeAll()
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .troveGlassCapsule(interactive: true)
        .shadow(color: .black.opacity(0.18), radius: 14, y: 4)
    }

    // MARK: - Modals

    /// Safely chooses merge target so a named person is NEVER overwritten by an unnamed one;
    /// when >=2 distinct named people are merged, prompts the user to choose which name to keep.
    private func initiateSafeMerge(candidates: [FacePersonRecord], clearSelectionOnComplete: Bool) {
        guard candidates.count >= 2 else { return }
        let named = candidates.filter(\.isNamed)
        let distinctNames = Set(named.map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        if distinctNames.count >= 2 {
            // Keep all named records sorted by count desc so user chooses exact target person.
            let sortedNamed = named.sorted { $0.n != $1.n ? $0.n > $1.n : $0.seq < $1.seq }
            pendingNamedMerge = PendingNamedMerge(
                candidates: candidates,
                namedCandidates: sortedNamed,
                clearSelectionOnComplete: clearSelectionOnComplete
            )
            return
        }
        let target: FacePersonRecord?
        if !named.isEmpty {
            target = named.max(by: { $0.n != $1.n ? $0.n < $1.n : $0.seq > $1.seq })
        } else {
            target = candidates.max(by: { $0.n != $1.n ? $0.n < $1.n : $0.seq > $1.seq })
        }
        guard let target else { return }
        let sources = candidates.map(\.id).filter { $0 != target.id }
        faceEngine.mergePeople(sourcePids: sources, targetPid: target.id, appState: appState)
        if clearSelectionOnComplete {
            selectedPids.removeAll()
        }
    }

    private func namedMergePickerSheet(_ pending: PendingNamedMerge) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text(TroveL10n.t("people.merge.choose_name_title", fallback: "选择合并后保留的姓名"))
                    .font(.headline)
                Text(TroveL10n.t("people.merge.choose_name_desc", fallback: "所选人物中包含多位已命名人物，请选择合并后的目标姓名（其余人脸将一并归入此人）。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ScrollView {
                VStack(spacing: 6) {
                    ForEach(pending.namedCandidates) { person in
                        Button {
                            let sources = pending.candidates.map(\.id).filter { $0 != person.id }
                            faceEngine.mergePeople(sourcePids: sources, targetPid: person.id, appState: appState)
                            if pending.clearSelectionOnComplete {
                                selectedPids.removeAll()
                            }
                            pendingNamedMerge = nil
                        } label: {
                            HStack(spacing: 10) {
                                PersonAvatarView(
                                    path: vaultSafeCoverPath(for: person.id),
                                    size: 34,
                                    reloadToken: person.cover
                                )
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(person.displayLabel)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(.primary)
                                        .lineLimit(1)
                                    Text(TroveL10n.f("people.scope.faces_count", fallback: "%d 张人脸", person.n))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Text(TroveL10n.t("people.merge.keep_name", fallback: "保留此姓名"))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(Color.accentColor)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(TroveGlassTokens.recessedWellFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                            .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .frame(maxHeight: 240)

            HStack {
                Spacer()
                Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                    pendingNamedMerge = nil
                }
                .keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 360)
    }
}

// MARK: - Isolated Progress & Options Leaf Views for PeopleView

private struct PeopleScanningStatusPill: View {
    @ObservedObject var faceEngine: FaceRecognitionEngine

    var body: some View {
        HStack(spacing: 8) {
            ProgressView(value: faceEngine.scanProgress)
                .progressViewStyle(.linear)
                .controlSize(.small)
                .frame(width: 72)

            Text(
                faceEngine.totalCandidates > 0
                    ? "\(faceEngine.scannedCount)/\(faceEngine.totalCandidates)"
                    : TroveL10n.t("people.scan.preparing", fallback: "准备中")
            )
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)

            Button(TroveL10n.t("common.pause", fallback: "暂停")) {
                faceEngine.cancelScan()
            }
            .buttonStyle(.borderless)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .help(TroveL10n.t("people.scan.pause_help", fallback: "暂停当前扫描并保存检查点，下次自动续扫"))
            .accessibilityLabel(TroveL10n.t("people.scan.pause_a11y", fallback: "暂停人物扫描"))
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .troveGlassCapsule(interactive: true)
    }
}

private struct PeopleDownloadingStatusPill: View {
    @ObservedObject var aiModels: AIModelManager

    var body: some View {
        let p = aiModels.downloadProgress

        HStack(spacing: 8) {
            if p.totalBytes > 0 && !p.isOptimizingStage {
                ProgressView(value: p.fraction)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .frame(width: 60)
            } else {
                ProgressView()
                    .controlSize(.mini)
                    .frame(width: 12, height: 12)
            }

            Text(p.friendlyPhaseTitle)
                .font(.caption.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .frame(maxWidth: 148, alignment: .leading)

            if p.totalBytes > 0 && !p.isOptimizingStage {
                Text("\(Int((p.fraction * 100).rounded()))%")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            if let queueText = p.queueStatusText {
                Text(queueText)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                aiModels.cancelDownload()
            }
            .buttonStyle(.borderless)
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
            .help(TroveL10n.t("people.download.cancel_help", fallback: "取消当前模型下载"))
        }
        .padding(.horizontal, 12)
        .frame(height: 28)
        .troveGlassCapsule(interactive: true)
    }
}

private struct PeopleScanningEmptyStateView: View {
    @ObservedObject var faceEngine: FaceRecognitionEngine

    var body: some View {
        TroveEmptyStateView {
            Label(TroveL10n.t("people.scan.empty_title", fallback: "正在扫描人物"), systemImage: "person.2")
        } description: {
            VStack(spacing: 8) {
                Text(TroveL10n.t("people.scan.empty_desc", fallback: "正在本地识别并聚类资源库中的人脸，请稍候…"))
                ProgressView(value: faceEngine.scanProgress)
                    .progressViewStyle(.linear)
                    .controlSize(.small)
                    .frame(width: 220)
                if faceEngine.totalCandidates > 0 {
                    Text("\(faceEngine.scannedCount) / \(faceEngine.totalCandidates)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
        } actions: {
            Button(TroveL10n.t("people.scan.pause", fallback: "暂停扫描")) {
                faceEngine.cancelScan()
            }
            .buttonStyle(.bordered)
            .help(TroveL10n.t("people.scan.pause_help", fallback: "暂停当前扫描并保存检查点，下次自动续扫"))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct PeopleModelDownloadEmptyStateView: View {
    let appState: AppState
    @ObservedObject var aiModels: AIModelManager

    var body: some View {
        let p = aiModels.downloadProgress
        let auraSizeMB = AIModelManager.spec(for: AIModelManager.faceAuraFaceId)?.approxSizeMB ?? 130

        TroveEmptyStateView {
            Label(
                p.isActive
                    ? TroveL10n.t("people.model.installing_title", fallback: "正在安装人物识别模型")
                    : TroveL10n.t("people.model.not_ready_title", fallback: "人物识别尚未就绪"),
                systemImage: p.isActive ? "arrow.down.circle" : "person.2"
            )
        } description: {
            if p.isActive {
                VStack(spacing: 8) {
                    Text(p.friendlyPhaseTitle)
                    if p.totalBytes > 0 && !p.isOptimizingStage {
                        ProgressView(value: p.fraction)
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
                        if p.totalBytes > 0 && !p.isOptimizingStage {
                            Text("\(Int((p.fraction * 100).rounded()))%")
                                .monospacedDigit()
                        }
                        if let queueText = p.queueStatusText {
                            Text(TroveL10n.f("people.model.queue_fmt", fallback: "队列 %@", queueText))
                                .monospacedDigit()
                        }
                        if p.speedMBps > 0.05 && !p.isOptimizingStage {
                            Text(String(format: "%.1f MB/s", p.speedMBps))
                                .monospacedDigit()
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            } else {
                Text(TroveL10n.t("people.model.not_ready_desc", fallback: "安装本地人脸识别模型后，即可离线聚类与管理人物。"))
            }
        } actions: {
            if p.isActive {
                HStack(spacing: 10) {
                    Button(TroveL10n.t("common.cancel", fallback: "取消")) {
                        aiModels.cancelDownload()
                    }
                    .buttonStyle(.bordered)

                    Button(TroveL10n.t("people.model.open_ai_studio", fallback: "前往智能中心…")) {
                        appState.openAIStudio(tab: .models)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                }
            } else {
                HStack(spacing: 10) {
                    Button(TroveL10n.t("people.model.choose_model", fallback: "选择模型…")) {
                        appState.openAIStudio(tab: .models)
                    }
                    .buttonStyle(.borderedProminent)

                    Button(TroveL10n.f("people.model.quick_download_fmt", fallback: "快速下载推荐模型（约 %d MB）", auraSizeMB)) {
                        aiModels.startInstall(packId: AIModelManager.faceAuraFaceId)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct PeopleRecognitionOptionsPopoverView: View {
    let appState: AppState
    @ObservedObject var faceEngine: FaceRecognitionEngine
    @ObservedObject var aiModels: AIModelManager
    @Binding var thresholdDraft: Float
    @Binding var showThresholdPopover: Bool

    var body: some View {
        let installedFacePacks = AIModelManager.allPacks.filter {
            $0.capability == .face && aiModels.readyPackIds.contains($0.id)
        }
        let hasFaceData = !faceEngine.people.isEmpty || faceEngine.scannedItemsCount > 0 || faceEngine.totalFaces > 0

        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(TroveL10n.t("people.options.sensitivity", fallback: "聚类灵敏度"))
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Text(String(format: "%.2f", thresholdDraft))
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }

                VStack(spacing: 4) {
                    Slider(value: $thresholdDraft, in: 0.36...0.64, step: 0.01)
                        .controlSize(.small)
                    HStack {
                        Text(TroveL10n.t("people.options.looser", fallback: "更宽松"))
                        Spacer()
                        Text(TroveL10n.t("people.options.stricter", fallback: "更严格"))
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }

                Text(TroveL10n.t("people.options.sensitivity_desc", fallback: "更宽松会将不同角度与光线归为同一人；更严格会细致区分相似面孔，且保留已命名人物。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                HStack {
                    Button(TroveL10n.t("people.options.reset_default", fallback: "恢复默认")) {
                        thresholdDraft = 0.48
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                    Spacer()

                    Button(TroveL10n.t("people.options.recluster_now", fallback: "立即重聚类")) {
                        showThresholdPopover = false
                        faceEngine.recluster(threshold: thresholdDraft, appState: appState)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(faceEngine.people.isEmpty || faceEngine.isScanning)
                    .help(TroveL10n.t("people.options.recluster_help", fallback: "纯内存重新聚类，无需重新扫描图片"))
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(TroveL10n.t("people.options.min_quality", fallback: "最小人脸清晰度"))
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Text("\(Int((faceEngine.minQuality * 100).rounded()))%")
                        .font(.caption.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                }

                VStack(spacing: 4) {
                    Slider(value: $faceEngine.minQuality, in: 0.15...0.55, step: 0.01)
                        .controlSize(.small)
                    HStack {
                        Text(TroveL10n.t("people.options.keep_more", fallback: "保留更多"))
                        Spacer()
                        Text(TroveL10n.t("people.options.sharp_only", fallback: "仅清晰人像"))
                    }
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }

                Text(TroveL10n.t("people.options.min_quality_desc", fallback: "调整后在下次扫描或重新识别时生效。"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(TroveL10n.t("people.options.model", fallback: "识别模型"))
                        .font(.callout.weight(.semibold))
                    Spacer()
                    Button(TroveL10n.t("people.menu.manage_models", fallback: "管理模型…")) {
                        showThresholdPopover = false
                        appState.openAIStudio(tab: .models)
                    }
                    .buttonStyle(.borderless)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                }

                if installedFacePacks.count > 1 {
                    Picker(
                        TroveL10n.t("people.options.model", fallback: "识别模型"),
                        selection: Binding(
                            get: { aiModels.activeFacePackId },
                            set: { nextId in
                                guard nextId != aiModels.activeFacePackId else { return }
                                aiModels.activeFacePackId = nextId
                                faceEngine.invalidateRuntime()
                                if hasFaceData {
                                    let name = AIModelManager.spec(for: nextId)?.displayName ?? nextId
                                    appState.showToast(
                                        TroveL10n.f("aistudio.pack.switched_face", fallback: "已切换至「%@」，重新识别人物后生效", name)
                                    )
                                }
                            }
                        )
                    ) {
                        ForEach(installedFacePacks) { pack in
                            Text(pack.displayName).tag(pack.id)
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .controlSize(.small)
                } else {
                    HStack(spacing: 6) {
                        if aiModels.isFaceReady {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                            Text(aiModels.activeFaceSpec.displayName)
                                .font(.callout)
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                        } else {
                            Text(TroveL10n.t("people.options.no_model", fallback: "尚未安装人物识别模型"))
                                .font(.callout)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                Button {
                    showThresholdPopover = false
                    faceEngine.scanLibrary(appState: appState, forceRescan: true)
                } label: {
                    Label(TroveL10n.t("aistudio.face.rescan_all", fallback: "重新全量识别"), systemImage: "arrow.clockwise")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!aiModels.isFaceReady || appState.libHandle == nil || faceEngine.isScanning)
            }
        }
        .padding(16)
        .frame(width: 304)
    }
}

// MARK: - Ignored Faces Trash Recovery Sheet

struct IgnoredFacesTrashSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.appearsActive) private var appearsActive
    @ObservedObject var appState: AppState
    @ObservedObject var faceEngine: FaceRecognitionEngine

    @ViewState private var selectedRows: Set<Int> = []
    @ViewState private var showRestoreTargetPopover: Bool = false

    private var ignoredList: [FaceOverlayInfo] {
        faceEngine.ignoredFaces { appState.isItemHiddenInLockedVault(itemId: $0) }
    }

    private var selectionKeylineColor: Color {
        if !appearsActive {
            return Color.primary.opacity(0.38)
        }
        return colorSchemeContrast == .increased ? Color.primary : Color.primary.opacity(0.86)
    }

    private var selectionKeylineWidth: CGFloat {
        colorSchemeContrast == .increased ? 2.0 : 1.5
    }

    var body: some View {
        let list = ignoredList
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "person.crop.circle.badge.xmark")
                    .font(.title3)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.t("people.trash.title", fallback: "已忽略人脸回收站"))
                        .font(.headline)
                    Text(TroveL10n.f("people.trash.subtitle_fmt", fallback: "共 %d 张被忽略的人脸 · 可随时恢复并自动归类或移入指定人物", list.count))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(TroveL10n.t("common.done", fallback: "完成")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)

            Divider()

            VStack(alignment: .leading, spacing: 12) {
                if !selectedRows.isEmpty {
                    HStack(spacing: 8) {
                        Text(TroveL10n.f("people.faces.selected_count_fmt", fallback: "已选 %d 张", selectedRows.count))
                            .font(.subheadline.weight(.medium).monospacedDigit())
                        Spacer()
                        Button(TroveL10n.t("people.trash.restore_auto", fallback: "恢复并自动归类")) {
                            faceEngine.restoreIgnoredFaces(faceRows: Array(selectedRows), targetPid: nil, appState: appState)
                            selectedRows.removeAll()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        if !faceEngine.people.isEmpty {
                            Button(TroveL10n.t("people.trash.restore_to", fallback: "恢复并移至…")) {
                                showRestoreTargetPopover = true
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .popover(isPresented: $showRestoreTargetPopover, arrowEdge: .bottom) {
                                SearchablePersonPickerView(
                                    faceEngine: faceEngine,
                                    title: TroveL10n.f("people.trash.restore_picker_title_fmt", fallback: "恢复 %d 张人脸到…", selectedRows.count),
                                    actionLabel: TroveL10n.t("people.trash.restore_picker_action", fallback: "恢复移入"),
                                    isItemHidden: { appState.isItemHiddenInLockedVault(itemId: $0) },
                                    onSelect: { target in
                                        faceEngine.restoreIgnoredFaces(
                                            faceRows: Array(selectedRows),
                                            targetPid: target.id,
                                            appState: appState
                                        )
                                        selectedRows.removeAll()
                                        showRestoreTargetPopover = false
                                    }
                                )
                            }
                        }

                        Button(TroveL10n.t("people.batch.clear_selection", fallback: "取消选择")) {
                            selectedRows.removeAll()
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .troveRecessedWell(cornerRadius: 10)
                }

                if list.isEmpty {
                    TroveEmptyStateView {
                        Label(TroveL10n.t("people.trash.empty_title", fallback: "已忽略人脸回收站为空"), systemImage: "checkmark.circle")
                    } description: {
                        Text(TroveL10n.t("people.trash.empty_desc", fallback: "你在人物管理中标记为「忽略误检」的人脸会暂存在此，随时可以恢复。"))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVGrid(
                            columns: [GridItem(.adaptive(minimum: 96, maximum: 112), spacing: 12)],
                            spacing: 12
                        ) {
                            ForEach(list) { face in
                                let selected = selectedRows.contains(face.row)
                                let qualityPct = Int((face.quality * 100).rounded())
                                Button {
                                    if selected { selectedRows.remove(face.row) } else { selectedRows.insert(face.row) }
                                } label: {
                                    ZStack(alignment: .bottomTrailing) {
                                        PersonAvatarView(path: face.cropPath, size: 96, cornerRadius: 12)
                                        Group {
                                            if selected {
                                                Image(systemName: "checkmark.circle.fill")
                                                    .font(.system(size: 17, weight: .semibold))
                                                    .symbolRenderingMode(.palette)
                                                    .foregroundStyle(.primary, Color.accentColor)
                                            } else {
                                                Image(systemName: "circle")
                                                    .font(.system(size: 17, weight: .semibold))
                                                    .foregroundStyle(.primary.opacity(0.92))
                                                    .background(
                                                        Circle()
                                                            .fill(TroveGlassTokens.darkStageHoverFill)
                                                            .padding(2)
                                                    )
                                            }
                                        }
                                        .environment(\.colorScheme, .dark)
                                        .shadow(color: TroveGlassTokens.panelShadow, radius: 2, y: 1)
                                        .padding(6)
                                    }
                                    .frame(width: 96, height: 96)
                                    .overlay {
                                        if selected {
                                            let lw = selectionKeylineWidth
                                            let gap: CGFloat = 2.0
                                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                .strokeBorder(selectionKeylineColor, lineWidth: lw)
                                                .padding(-(gap + lw))
                                                .allowsHitTesting(false)
                                        }
                                    }
                                    .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                }
                                .buttonStyle(.plain)
                                .help(TroveL10n.f("people.trash.tile_help_fmt", fallback: "清晰度 %d%% · 点按选择，双击查看原图", qualityPct))
                                .accessibilityLabel(TroveL10n.f("people.trash.tile_a11y_fmt", fallback: "已忽略人脸，清晰度 %d%%", qualityPct))
                                .simultaneousGesture(
                                    TapGesture(count: 2).onEnded {
                                        dismiss()
                                        appState.openItemInLightboxFromPeople(itemId: face.itemId)
                                    }
                                )
                                .contextMenu {
                                    Button(TroveL10n.t("people.trash.restore_auto", fallback: "恢复并自动归类")) {
                                        faceEngine.restoreIgnoredFaces(faceRows: [face.row], targetPid: nil, appState: appState)
                                    }
                                    Button(TroveL10n.t("people.faces.view_in_lightbox", fallback: "在灯箱中查看原图")) {
                                        dismiss()
                                        appState.openItemInLightboxFromPeople(itemId: face.itemId)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 4)
                        .padding(.vertical, 6)
                    }
                    .troveSoftTopScrollEdge()
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
        }
        .troveOnChange(of: list.map(\.row)) { _, validRows in
            selectedRows.formIntersection(Set(validRows))
        }
        .frame(minWidth: 560, idealWidth: 640, minHeight: 420, idealHeight: 480)
    }
}

// MARK: - Borderless Apple Photos-Style Circular Portrait Cell

private struct PersonPortraitCell: View, Equatable {
    let person: FacePersonRecord
    let coverPath: String?
    let isBatchMode: Bool
    let isSelected: Bool
    let onTap: () -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.appearsActive) private var appearsActive

    @ViewState private var isHovered: Bool = false

    private let portraitSize: CGFloat = 116

    static func == (lhs: PersonPortraitCell, rhs: PersonPortraitCell) -> Bool {
        lhs.person == rhs.person
            && lhs.coverPath == rhs.coverPath
            && lhs.isBatchMode == rhs.isBatchMode
            && lhs.isSelected == rhs.isSelected
    }

    private var selectionKeylineColor: Color {
        if !appearsActive {
            return Color.primary.opacity(0.38)
        }
        return colorSchemeContrast == .increased ? Color.primary : Color.primary.opacity(0.86)
    }

    private var selectionKeylineWidth: CGFloat {
        colorSchemeContrast == .increased ? 2.0 : 1.5
    }

    var body: some View {
        Button(action: onTap) {
            VStack(spacing: 8) {
                ZStack(alignment: .bottomTrailing) {
                    PersonAvatarView(
                        path: coverPath,
                        size: portraitSize,
                        reloadToken: person.cover
                    )
                    .overlay {
                        if isSelected {
                            let lw = selectionKeylineWidth
                            let gap: CGFloat = 2.0
                            Circle()
                                .strokeBorder(selectionKeylineColor, lineWidth: lw)
                                .padding(-(gap + lw))
                                .allowsHitTesting(false)
                        } else if isHovered {
                            Circle()
                                .strokeBorder(
                                    Color.primary.opacity(0.30),
                                    lineWidth: 1.25
                                )
                                .allowsHitTesting(false)
                        }
                    }
                    .shadow(
                        color: TroveGlassTokens.panelShadow,
                        radius: isHovered ? 10 : 6,
                        y: isHovered ? 4 : 2
                    )

                    if isBatchMode {
                        Group {
                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.system(size: 20, weight: .semibold))
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.primary, Color.accentColor)
                            } else {
                                Image(systemName: "circle")
                                    .font(.system(size: 20, weight: .semibold))
                                    .foregroundStyle(.primary.opacity(0.92))
                                    .background(
                                        Circle()
                                            .fill(TroveGlassTokens.darkStageHoverFill)
                                            .padding(2)
                                    )
                            }
                        }
                        .environment(\.colorScheme, .dark)
                        .shadow(color: TroveGlassTokens.panelShadow, radius: 3, y: 1)
                        .offset(x: -4, y: -4)
                    } else if person.favorite ?? false {
                        Image(systemName: "heart.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.primary)
                            .environment(\.colorScheme, .dark)
                            .frame(width: 22, height: 22)
                            .background(
                                Circle()
                                    .fill(Color.pink.opacity(0.92))
                                    .shadow(color: TroveGlassTokens.panelShadow, radius: 3, y: 1)
                            )
                            .overlay(
                                Circle()
                                    .strokeBorder(Color(nsColor: .windowBackgroundColor), lineWidth: 1.5)
                            )
                            .offset(x: -2, y: -2)
                    }
                }
                .scaleEffect(isHovered ? 1.02 : 1.0)
                .animation(.easeOut(duration: 0.15), value: isHovered)

                VStack(spacing: 2) {
                    HStack(spacing: 4) {
                        Text(person.displayLabel)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(person.isNamed ? .primary : .secondary)
                            .lineLimit(1)

                        if person.hidden ?? false {
                            Image(systemName: "eye.slash")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    Text(TroveL10n.f("people.scope.faces_count", fallback: "%d 张人脸", person.n))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: portraitSize + 16)
            }
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}
