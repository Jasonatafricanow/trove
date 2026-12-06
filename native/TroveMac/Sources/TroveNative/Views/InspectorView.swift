import AppKit
import SwiftUI

private enum BatchAnnotationMode: String, CaseIterable, Identifiable, Hashable {
    case append
    case overwrite

    var id: String { rawValue }

    var label: String {
        switch self {
        case .append: return TroveL10n.t("inspector.s2.batch_note.mode_append", fallback: "追加")
        case .overwrite: return TroveL10n.t("inspector.s2.batch_note.mode_overwrite", fallback: "覆盖")
        }
    }
}

struct InspectorView: View {
    @ObservedObject var appState: AppState
    @ObservedObject var inspector: InspectorState
    @ObservedObject private var selectionState: SelectionState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(appState: AppState, inspector: InspectorState) {
        self.appState = appState
        self.inspector = inspector
        self._selectionState = ObservedObject(wrappedValue: appState.selectionState)
    }

    @ViewState private var copiedHex: String?
    @ViewState private var copiedHexClearTask: Task<Void, Never>?
    @ViewState private var isPreviewHovered: Bool = false
    @ViewState private var isMoreMenuHovered: Bool = false
    @ViewState private var isAddFolderHovered: Bool = false
    @ViewState private var isBatchFolderHovered: Bool = false
    @ViewState private var knnRecs: [KNNRecommendation] = []
    @ViewState private var knnTargetIdx: UInt32?
    @ViewState private var isLoadingKNN: Bool = false
    @ViewState private var knnEmptyAfterRun: Bool = false
    @ViewState private var knnTask: Task<Void, Never>?
    @ViewState private var singleOCRTask: Task<Void, Never>?
    @ViewState private var batchMetricsTask: Task<Void, Never>?
    @ViewState private var batchTriage: TriageFlag = .none
    @ViewState private var batchAnnotationDraft: String = ""
    @ViewState private var batchAnnotationMode: BatchAnnotationMode = .append
    @ViewState private var expandedAIPromptMeta: ItemAIMetaInfo? = nil
    @ViewState private var cachedBatchMetrics: BatchSelectionMetrics = BatchSelectionMetrics(
        count: 0,
        totalBytes: 0,
        uniformStar: 0,
        uniformTriage: TriageFlag.none,
        unionTags: []
    )
    @ViewState private var cachedBatchCommonTags: [String] = []
    @ViewState private var cachedBatchCommonFolders: [String] = []
    @ViewState private var cachedBatchCloudOnlyIds: [String] = []
    @ViewState private var cachedBatchDownloadedIds: [String] = []
    @ViewState private var lastSubmittedURLKey: String? = nil
    @ViewState private var isCommittingURL: Bool = false
    @ViewState private var showVisualRadarPopover: Bool = false
    @ViewState private var selectedExtendedMeta: WallCardExtendedMeta? = nil
    @ViewState private var selectedExtendedMetaItemId: String = ""

    private var animationsEnabled: Bool {
        appState.displayOptions.enableAnimations
    }

    var body: some View {
        applyInspectorColumnWidth(
            to: ScrollView {
                inspectorBodyContent
            }
            .environment(\.troveShouldPersistPreferences, appState.shouldPersistUserPreferences)
            .troveGlassPanel(edge: .trailing)
        )
        .sheet(item: Binding(
            get: { expandedAIPromptMeta.map { ExpandedPromptWrapper(meta: $0) } },
            set: { if $0 == nil { expandedAIPromptMeta = nil } }
        )) { wrapper in
            AIGCFullPromptSheet(aiMeta: wrapper.meta, appState: appState) {
                expandedAIPromptMeta = nil
            }
        }
        .onAppear {
            if selectionState.selectedItemIndices.count > 1 {
                refreshBatchMetricsCache(debounce: false)
            } else {
                appState.ensureInspectorPreviewLoadedIfNeeded()
            }
        }
        .task(id: "\(inspector.selectedItemIdx.map(String.init) ?? "")|\(appState.libraryPath)|\(appState.libHandle?.rev ?? 0)") {
            guard selectionState.selectedItemIndices.count <= 1,
                  let idx = inspector.selectedItemIdx ?? selectionState.primarySelectedIndex,
                  let lib = appState.libHandle
            else {
                selectedExtendedMeta = nil
                selectedExtendedMetaItemId = ""
                return
            }
            let fetched: (id: String, meta: WallCardExtendedMeta?) = await Task.detached(priority: .utility) {
                let iid = lib.itemId(itemIdx: idx) ?? ""
                let slab = lib.itemsCardExtendedMetaSlab(
                    itemIndices: [idx],
                    fieldsMask: CardMetaSlabMask.sparseRAMMask
                )
                return (iid, slab.first ?? nil)
            }.value
            guard !Task.isCancelled else { return }
            selectedExtendedMetaItemId = fetched.id
            selectedExtendedMeta = fetched.meta
        }
        .troveOnChange(of: selectionState.selectedItemIndices) { _, nextSel in
            batchTriage = .none
            batchAnnotationDraft = ""
            lastSubmittedURLKey = nil
            showVisualRadarPopover = false
            clearCopiedHex()
            resetIntelligenceTasks()
            if nextSel.count > 1 {
                refreshBatchMetricsCache(debounce: true)
            } else {
                clearBatchMetricsCache()
            }
        }
        .troveOnChange(of: selectionState.primarySelectedIndex) { _, _ in
            lastSubmittedURLKey = nil
            clearCopiedHex()
            resetIntelligenceTasks()
        }
        .troveOnChange(of: appState.layoutRevision) { _, _ in
            if selectionState.selectedItemIndices.count > 1 {
                refreshBatchMetricsCache(debounce: true)
            }
        }
        .troveOnChange(of: appState.extendedMeta.revision) { _, _ in
            if selectionState.selectedItemIndices.count > 1 {
                refreshBatchMetricsCache(debounce: true)
            }
        }
        .troveOnChange(of: inspector.urlDraft) { _, nextDraft in
            let trimmed = nextDraft.trimmingCharacters(in: .whitespacesAndNewlines)
            if let key = lastSubmittedURLKey, !key.hasSuffix("|\(trimmed)") {
                lastSubmittedURLKey = nil
            }
        }
        .onDisappear {
            batchMetricsTask?.cancel()
            batchMetricsTask = nil
            clearCopiedHex()
            resetIntelligenceTasks()
        }
    }

    @ViewBuilder
    private func applyInspectorColumnWidth<V: View>(to view: V) -> some View {
        if #available(macOS 14.0, *) {
            view.inspectorColumnWidth(
                min: TroveGlassTokens.inspectorMinWidth,
                ideal: TroveGlassTokens.inspectorIdealWidth,
                max: TroveGlassTokens.inspectorMaxWidth
            )
        } else {
            view
        }
    }

    private func closeLightboxIfOpenForNavigation() {
        if appState.lightboxItemIdx != nil {
            appState.closeLightbox()
        }
    }

    private func commitURLDraftIfNeeded(savedURL: String, itemId: String) {
        guard appState.isWritable else { return }
        let trimmed = inspector.urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != savedURL else { return }
        let dedupKey = "\(itemId)|\(trimmed)"
        guard lastSubmittedURLKey != dedupKey, !isCommittingURL else { return }
        lastSubmittedURLKey = dedupKey
        isCommittingURL = true
        let val = inspector.urlDraft
        Task { @MainActor in
            defer { isCommittingURL = false }
            _ = await appState.updateSelectedURL(val)
        }
    }

    private func clearBatchMetricsCache() {
        batchMetricsTask?.cancel()
        batchMetricsTask = nil
        cachedBatchMetrics = BatchSelectionMetrics(
            count: 0,
            totalBytes: 0,
            uniformStar: 0,
            uniformTriage: TriageFlag.none,
            unionTags: []
        )
        cachedBatchCommonTags = []
        cachedBatchCommonFolders = []
        cachedBatchCloudOnlyIds = []
        cachedBatchDownloadedIds = []
    }

    private struct BatchMetricsAggregate: Sendable {
        let metrics: BatchSelectionMetrics
        let commonTags: [String]
        let commonFolders: [String]
        let cloudOnlyIds: [String]
        let downloadedIds: [String]
    }

    private func refreshBatchMetricsCache(debounce: Bool = true) {
        batchMetricsTask?.cancel()
        batchMetricsTask = nil

        let sel = selectionState.selectedItemIndices
        guard sel.count > 1, let lib = appState.libHandle else {
            clearBatchMetricsCache()
            return
        }

        let selVersion = selectionState.selectionVersion
        let primaryIdx = selectionState.primarySelectedIndex
        let triageFlagsMap = appState.extendedMeta.doc.triageFlags
        let isICloud = appState.isICloudLibrary
        let residencyMap = isICloud ? appState.cloudItemResidencyById : [:]

        batchMetricsTask = Task { @MainActor in
            if debounce {
                try? await Task.sleep(nanoseconds: 80_000_000)
                guard !Task.isCancelled else { return }
            }

            let agg = await Task.detached(priority: .userInitiated) { () -> BatchMetricsAggregate in
                let sampleCap = 400
                var bytes: Int64 = 0
                var firstStar: Int? = nil
                var starMixed = false
                var firstTriage: TriageFlag? = nil
                var triageMixed = false
                var tagCounts: [String: (display: String, count: Int)] = [:]

                var commonTagsInitialized = false
                var commonTagOrder: [String] = []
                var commonTagLowSet = Set<String>()

                var commonFoldersInitialized = false
                var commonFolderOrder: [String] = []
                var commonFolderSet = Set<String>()

                var cloudOnly: [String] = []
                var downloaded: [String] = []

                // Visit primary item first (if present) so common-tag ordering stays intuitive without sorting N items.
                var orderedSample: [UInt32] = []
                orderedSample.reserveCapacity(min(sel.count, sampleCap))
                if let p = primaryIdx, sel.contains(p) {
                    orderedSample.append(p)
                }
                for idx in sel {
                    if orderedSample.count >= sampleCap { break }
                    if idx != primaryIdx {
                        orderedSample.append(idx)
                    }
                }

                for idx in orderedSample {
                    if Task.isCancelled { break }
                    guard let b = lib.itemBrief(itemIdx: idx) else { continue }
                    bytes += b.size ?? 0

                    let s = b.star ?? 0
                    if let fs = firstStar {
                        if fs != s { starMixed = true }
                    } else {
                        firstStar = s
                    }

                    let rawTriage = triageFlagsMap[b.id] ?? 0
                    let tri = TriageFlag(rawValue: rawTriage) ?? .none
                    if let ft = firstTriage {
                        if ft != tri { triageMixed = true }
                    } else {
                        firstTriage = tri
                    }

                    if !commonTagsInitialized {
                        commonTagsInitialized = true
                        for t in b.tags {
                            let low = t.lowercased()
                            if !low.isEmpty && commonTagLowSet.insert(low).inserted {
                                commonTagOrder.append(t)
                            }
                        }
                    } else if !commonTagLowSet.isEmpty {
                        var itemLow = Set<String>()
                        itemLow.reserveCapacity(b.tags.count)
                        for t in b.tags {
                            itemLow.insert(t.lowercased())
                        }
                        commonTagLowSet.formIntersection(itemLow)
                    }

                    for t in b.tags {
                        let low = t.lowercased()
                        if let cur = tagCounts[low] {
                            tagCounts[low] = (cur.display, cur.count + 1)
                        } else {
                            tagCounts[low] = (t, 1)
                        }
                    }

                    if !commonFoldersInitialized {
                        commonFoldersInitialized = true
                        for fid in b.folders where !fid.isEmpty {
                            if commonFolderSet.insert(fid).inserted {
                                commonFolderOrder.append(fid)
                            }
                        }
                    } else if !commonFolderSet.isEmpty {
                        commonFolderSet.formIntersection(b.folders)
                    }

                    if isICloud && !b.id.isEmpty {
                        let res = residencyMap[b.id] ?? .localOnly
                        if res.isCloudOnly {
                            cloudOnly.append(b.id)
                        } else if res == .downloadedSynced {
                            downloaded.append(b.id)
                        }
                    }
                }

                // For iCloud selections larger than sampleCap, still collect residency IDs for the remaining items.
                if isICloud && sel.count > sampleCap && !residencyMap.isEmpty && !Task.isCancelled {
                    let sampledSet = Set(orderedSample)
                    for idx in sel where !sampledSet.contains(idx) {
                        if Task.isCancelled { break }
                        guard let iid = lib.itemId(itemIdx: idx), !iid.isEmpty else { continue }
                        let res = residencyMap[iid] ?? .localOnly
                        if res.isCloudOnly {
                            cloudOnly.append(iid)
                        } else if res == .downloadedSynced {
                            downloaded.append(iid)
                        }
                    }
                }

                let sortedUnion = tagCounts.values
                    .sorted {
                        $0.count != $1.count
                            ? $0.count > $1.count
                            : $0.display.localizedCaseInsensitiveCompare($1.display) == .orderedAscending
                    }
                    .map { (tag: $0.display, count: $0.count) }

                let commonTags = commonTagOrder.filter { commonTagLowSet.contains($0.lowercased()) }
                let commonFolders = commonFolderOrder.filter { commonFolderSet.contains($0) }

                let metrics = BatchSelectionMetrics(
                    count: sel.count,
                    totalBytes: bytes,
                    uniformStar: starMixed ? nil : (firstStar ?? 0),
                    uniformTriage: triageMixed ? nil : (firstTriage ?? TriageFlag.none),
                    unionTags: sortedUnion
                )
                return BatchMetricsAggregate(
                    metrics: metrics,
                    commonTags: commonTags,
                    commonFolders: commonFolders,
                    cloudOnlyIds: cloudOnly,
                    downloadedIds: downloaded
                )
            }.value

            guard !Task.isCancelled,
                  selectionState.selectionVersion == selVersion,
                  selectionState.selectedItemIndices.count > 1
            else { return }

            cachedBatchMetrics = agg.metrics
            cachedBatchCommonTags = agg.commonTags
            cachedBatchCommonFolders = agg.commonFolders
            cachedBatchCloudOnlyIds = agg.cloudOnlyIds
            cachedBatchDownloadedIds = agg.downloadedIds
        }
    }

    private func clearCopiedHex() {
        copiedHexClearTask?.cancel()
        copiedHexClearTask = nil
        copiedHex = nil
    }

    private func markCopiedHex(_ value: String) {
        copiedHexClearTask?.cancel()
        troveWithAnimation(enabled: animationsEnabled, reduceMotion: reduceMotion, TroveMotion.subtleState) {
            copiedHex = value
        }
        copiedHexClearTask = Task {
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                troveWithAnimation(enabled: animationsEnabled, reduceMotion: reduceMotion, TroveMotion.subtleState) {
                    if copiedHex == value {
                        copiedHex = nil
                    }
                }
            }
        }
    }

    private func resetIntelligenceTasks() {
        knnTask?.cancel()
        knnTask = nil
        knnRecs = []
        knnTargetIdx = nil
        isLoadingKNN = false
        knnEmptyAfterRun = false
        singleOCRTask?.cancel()
        singleOCRTask = nil
    }

    @ViewBuilder
    var inspectorBodyContent: some View {
        VStack(alignment: .leading, spacing: 15) {
            if appState.libHandle == nil {
                emptyLibraryOverview
            } else if selectionState.selectedItemIndices.count > 1 {
                batchInspectorView
            } else if let detail = inspector.selectedDetail,
                      let idx = inspector.selectedItemIdx ?? selectionState.primarySelectedIndex
            {
                singleItemInspector(detail: detail, itemIdx: idx)
            } else {
                InspectorScopeOverview(appState: appState)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 14)
        .padding(.vertical, 14)
    }

    private func runKNN(for itemIdx: UInt32) {
        knnTask?.cancel()
        knnTargetIdx = itemIdx
        knnRecs = []
        knnEmptyAfterRun = false
        isLoadingKNN = true
        knnTask = Task {
            let recs = await appState.vision.knnRecommendations(for: itemIdx, appState: appState)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard appState.primarySelectedIndex == itemIdx else { return }
                knnTargetIdx = itemIdx
                knnRecs = recs
                knnEmptyAfterRun = recs.isEmpty
                isLoadingKNN = false
            }
        }
    }

    private func runSingleOCR(for itemIdx: UInt32) {
        singleOCRTask?.cancel()
        singleOCRTask = Task { @MainActor in
            let text = await appState.vision.recognizeSingleItemOCR(
                itemIdx: Int(itemIdx),
                appState: appState
            )
            guard !Task.isCancelled, appState.primarySelectedIndex == itemIdx else { return }
            if text == nil || text?.isEmpty == true {
                appState.showToast(TroveL10n.t("inspector.s2.ocr.no_text", fallback: "未检测到图片文字"))
            }
        }
    }

    // MARK: - Empty State

    private var emptyLibraryOverview: some View {
        VStack(spacing: 10) {
            Image(systemName: "sidebar.trailing")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(.secondary)
                .symbolRenderingMode(.hierarchical)
            Text(TroveL10n.t("inspector.s2.empty_lib.title", fallback: "无打开的资源库"))
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
            Text(TroveL10n.t("inspector.s2.empty_lib.desc", fallback: "打开资源库后可在此查看统计与编辑素材属性。"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 36)
        .frame(maxWidth: .infinity)
    }

    // MARK: - 1 Selected: Native macOS 26 Frameless DAM Inspector

    @ViewBuilder
    private func singleItemInspector(detail: [String: Any], itemIdx: UInt32) -> some View {
        let iid = (detail["id"] as? String) ?? ""
        let rawExt = (detail["ext"] as? String) ?? ""
        let normExt = AssetTaxonomy.normalizeExt(rawExt)
        let name = (detail["name"] as? String) ?? ""
        let domain = TroveLibraryHandle.parseDomain(from: detail, fallbackExt: rawExt)
        let traits = TroveLibraryHandle.parseTraits(from: detail)
        let compoundKind = TroveLibraryHandle.parseCompoundKind(from: detail)
        let members = TroveLibraryHandle.parseMembers(from: detail)
        let domainMeta = TroveLibraryHandle.parseDomainMeta(from: detail)
        let origPath = inspector.selectedOriginalPath
        let detailPrivacy = appState.itemPrivacyFlags(from: detail)
        let hasOCR = (appState.extendedMeta.ocrCache[iid]?.isEmpty == false)

        previewAndIdentitySection(detail: detail, itemIdx: itemIdx, privacy: detailPrivacy)

        InspectorPhase1OutboundBar(
            appState: appState,
            itemIdx: itemIdx,
            itemId: iid,
            itemName: name,
            normExt: normExt,
            domain: domain,
            compoundKind: compoundKind,
            members: members,
            domainMeta: domainMeta,
            originalPath: origPath
        )

        if !members.isEmpty || compoundKind != .none {
            TroveGlassDivider()
            compoundMembersSection(parentId: iid, kind: compoundKind, members: members)
        }

        if domain == .typography || AssetTaxonomy.fontExts.contains(normExt)
            || domainMeta?.fontFamily != nil || domainMeta?.fontLicense != nil
            || (domainMeta?.fontCjkMask ?? 0) != 0
        {
            TroveGlassDivider()
            InspectorFontMetadataSection(
                itemId: iid,
                originalPath: origPath,
                domainMeta: domainMeta,
                traits: traits,
                memberCount: members.count,
                animationsEnabled: animationsEnabled
            )
        }

        if AssetTaxonomy.designExts.contains(normExt)
            || traits.contains(.multiArtboard)
            || traits.contains(.cmykPrint)
            || traits.contains(.pixelArt)
            || traits.contains(.tileable)
            || domainMeta?.psdLayerCount != nil
            || !(domainMeta?.exrChannels.isEmpty ?? true)
        {
            TroveGlassDivider()
            InspectorDesignSourceSection(
                appState: appState,
                itemIdx: itemIdx,
                itemId: iid,
                normExt: normExt,
                originalPath: origPath,
                domainMeta: domainMeta,
                traits: traits,
                animationsEnabled: animationsEnabled
            )
        }

        if domain == .audioSound
            || AssetTaxonomy.audioExts.contains(normExt)
            || compoundKind == .audioStems
            || domainMeta?.audioBpm != nil
            || domainMeta?.audioKey != nil
            || domainMeta?.audioLufs != nil
            || domainMeta?.audioUcsCat != nil
        {
            TroveGlassDivider()
            InspectorAudioMetadataSection(
                appState: appState,
                itemIdx: itemIdx,
                itemId: iid,
                itemName: name,
                originalPath: origPath,
                compoundKind: compoundKind,
                members: members,
                domainMeta: domainMeta,
                traits: traits,
                animationsEnabled: animationsEnabled
            )
        }

        if domain == .motionVideo
            || AssetTaxonomy.videoExts.contains(normExt)
            || compoundKind == .imageSequence
            || compoundKind == .livePhoto
            || traits.contains(.imageSequence)
            || traits.contains(.livePhoto)
            || traits.contains(.vfxOverlay)
            || traits.contains(.logColorSpace)
            || traits.contains(.interactiveMotion)
        {
            TroveGlassDivider()
            InspectorMotionMetadataSection(
                appState: appState,
                itemIdx: itemIdx,
                itemId: iid,
                normExt: normExt,
                originalPath: origPath,
                detail: detail,
                domainMeta: domainMeta,
                compoundKind: compoundKind,
                members: members,
                traits: traits,
                animationsEnabled: animationsEnabled
            )
        }

        if domain == .spatial3d
            || AssetTaxonomy.model3dExts.contains(normExt)
            || compoundKind == .pbrMaterialSet
            || compoundKind == .model3dBundle
            || traits.contains(.scene3D)
            || traits.contains(.pbrMaterial)
            || traits.contains(.hdri360)
            || traits.contains(.gaussianSplat)
            || domainMeta?.meshTriangles != nil
            || (domainMeta?.pbrSlotsMask ?? 0) != 0
        {
            TroveGlassDivider()
            InspectorSpatial3DSection(
                appState: appState,
                itemIdx: itemIdx,
                normExt: normExt,
                compoundKind: compoundKind,
                domainMeta: domainMeta,
                traits: traits,
                animationsEnabled: animationsEnabled
            )
        }

        if domain == .creativeAi
            || AssetTaxonomy.creativeToolExts.contains(normExt)
            || traits.contains(.lut3D)
            || traits.contains(.aigcModel)
            || traits.contains(.brushPack)
            || traits.contains(.workflowGraph)
            || traits.contains(.shaderLive)
            || domainMeta?.aigcArch != nil
        {
            TroveGlassDivider()
            InspectorCreativeToolsSection(
                appState: appState,
                itemIdx: itemIdx,
                itemId: iid,
                normExt: normExt,
                originalPath: origPath,
                domainMeta: domainMeta,
                traits: traits,
                animationsEnabled: animationsEnabled
            )
        }

        let parsedPayload = TroveLibraryHandle.parsePayload(from: detail)
        let parsedLinks = TroveLibraryHandle.parseLinks(from: detail)

        if domain == .textCode
            || AssetTaxonomy.docExts.contains(normExt)
            || AssetTaxonomy.codeExts.contains(normExt)
            || domainMeta?.codeLang != nil
            || domainMeta?.pageCount != nil
            || !(parsedPayload?.promptVariables.isEmpty ?? true)
            || !parsedLinks.isEmpty
        {
            TroveGlassDivider()
            InspectorTextDocAndLinksSection(
                appState: appState,
                itemIdx: itemIdx,
                itemId: iid,
                domainMeta: domainMeta,
                payload: parsedPayload,
                links: parsedLinks,
                traits: traits,
                animationsEnabled: animationsEnabled
            )
        }

        if domain == .webArchive
            || AssetTaxonomy.webArchiveExts.contains(normExt)
            || compoundKind == .archiveContainer
            || traits.contains(.archiveInspectable)
            || traits.contains(.webBookmark)
            || traits.contains(.sandboxActive)
        {
            TroveGlassDivider()
            InspectorWebArchiveSection(
                appState: appState,
                itemIdx: itemIdx,
                itemId: iid,
                normExt: normExt,
                detail: detail,
                domainMeta: domainMeta,
                traits: traits,
                animationsEnabled: animationsEnabled
            )
        }

        if let payload = parsedPayload {
            TroveGlassDivider()
            virtualPayloadSummarySection(itemIdx: itemIdx, itemId: iid, payload: payload)
        }

        TroveGlassDivider()
        ratingAndTriageSection(detail: detail, iid: iid)

        TroveGlassDivider()
        tagsAndFoldersSection(detail: detail, iid: iid)

        TroveGlassDivider()
        annotationSection(detail: detail)

        let pals = (detail["palettes"] as? [[String: Any]]) ?? []
        if !pals.isEmpty {
            TroveGlassDivider()
            palettesSection(pals: pals, itemIdx: itemIdx)
        }

        TroveGlassDivider()
        metadataSection(detail: detail)

        if let exif = TroveLibraryHandle.parseExif(from: detail), !exif.isEmpty {
            TroveGlassDivider()
            exifMetadataSection(exif: exif)
        }

        let activeSlabMeta: WallCardExtendedMeta? = (selectedExtendedMetaItemId == iid) ? selectedExtendedMeta : nil
        let hasC2PAProvenance = traits.contains(.hasC2PA)
            || (domainMeta?.hasC2PA == true)
            || ((detail["hasC2PA"] as? Bool) == true)
            || ((detail["has_c2pa"] as? Bool) == true)
            || (activeSlabMeta?.c2pa != nil)

        if let extSlab = activeSlabMeta, (extSlab.quality != nil || extSlab.aiEnrichment != nil) {
            TroveGlassDivider()
            InspectorExtendedMetaHighlightsSection(
                appState: appState,
                extendedMeta: extSlab,
                animationsEnabled: animationsEnabled
            )
        }

        let parsedAIMeta = TroveLibraryHandle.parseAIMeta(from: detail)
        if let aiMeta = parsedAIMeta, !aiMeta.isEmpty {
            TroveGlassDivider()
            aiMetadataSection(aiMeta: aiMeta, hasC2PA: hasC2PAProvenance)
        }

        InspectorC2PAProvenanceSection(
            appState: appState,
            itemId: iid,
            hintHasC2PA: hasC2PAProvenance,
            slabSummary: activeSlabMeta?.c2pa,
            animationsEnabled: animationsEnabled
        )

        TroveGlassDivider()
        InspectorRevisionChainSection(
            appState: appState,
            itemId: iid,
            slabRevisionCount: activeSlabMeta?.revisionCount,
            animationsEnabled: animationsEnabled
        )

        TroveGlassDivider()
        InspectorAssetLineageSection(
            appState: appState,
            itemId: iid,
            normExt: normExt,
            links: parsedLinks,
            slabLinkCount: activeSlabMeta?.linkCount,
            hasAIMeta: !(parsedAIMeta?.isEmpty ?? true),
            animationsEnabled: animationsEnabled
        )

        TroveGlassDivider()
        InspectorIntelligenceSection(
            appState: appState,
            faceEngine: appState.faceEngine,
            aiModels: appState.aiModels,
            semanticEngine: appState.semanticEngine,
            vision: appState.vision,
            itemIdx: itemIdx,
            iid: iid,
            hasOCR: hasOCR,
            knnRecs: $knnRecs,
            knnTargetIdx: knnTargetIdx,
            isLoadingKNN: isLoadingKNN,
            knnEmptyAfterRun: knnEmptyAfterRun,
            onRunKNN: { runKNN(for: itemIdx) },
            onRunSingleOCR: { runSingleOCR(for: itemIdx) }
        )

        TroveGlassDivider()
        InspectorVisualRadarSection(
            appState: appState,
            itemIdx: itemIdx,
            aiAllowed: detailPrivacy.aiIndexingAllowed
        ) { weights in
            closeLightboxIfOpenForNavigation()
            appState.findVisualRadarSimilar(itemIdx: itemIdx, weights: weights)
        }

        TroveGlassDivider()
        InspectorSmartCullingAndVLMCard(
            appState: appState,
            smartCulling: SmartCullingEngine.shared,
            localVLM: LocalVLMHub.shared,
            itemIdx: itemIdx,
            itemId: iid,
            aiAllowed: detailPrivacy.aiIndexingAllowed
        )
    }

    @ViewBuilder
    private func previewAndIdentitySection(detail: [String: Any], itemIdx: UInt32, privacy: ItemPrivacyFlags) -> some View {
        let iid = (detail["id"] as? String) ?? ""
        let name = (detail["name"] as? String) ?? TroveL10n.t("inspector.s2.untitled", fallback: "未命名")
        let ext = (detail["ext"] as? String)?.uppercased() ?? ""
        let w = (detail["width"] as? Int) ?? Int((detail["width"] as? Double) ?? 0)
        let h = (detail["height"] as? Int) ?? Int((detail["height"] as? Double) ?? 0)
        let sz = (detail["size"] as? NSNumber)?.int64Value ?? 0
        let dur = (detail["duration"] as? NSNumber)?.doubleValue ?? 0
        let inShelf = appState.shelfItemIds.contains(iid)

        let summaryText: String = {
            var parts: [String] = []
            if !ext.isEmpty { parts.append(ext) }
            if w > 0 && h > 0 { parts.append("\(w) × \(h)") }
            parts.append(TroveFormat.bytes(sz))
            if dur > 0.5 { parts.append(TroveFormat.duration(dur)) }
            return parts.joined(separator: " · ")
        }()

        let thumbShape = RoundedRectangle(cornerRadius: TroveGlassTokens.thumbRadius, style: .continuous)

        VStack(alignment: .leading, spacing: 10) {
            ZStack(alignment: .bottomTrailing) {
                Group {
                    if let img = inspector.selectedImage {
                        Image(nsImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else {
                        ZStack {
                            thumbShape.fill(TroveGlassTokens.recessedWellFill)
                            Image(systemName: TroveFormat.sfSymbol(forExt: ext))
                                .font(.system(size: 30, weight: .light))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 126, maxHeight: 204)
                .background(TroveGlassTokens.recessedWellFill)
                .clipShape(thumbShape)
                .overlay(
                    thumbShape
                        .strokeBorder(
                            Color.primary.opacity(isPreviewHovered ? 0.11 : 0.05),
                            lineWidth: 0.5
                        )
                        .allowsHitTesting(false)
                )

                if inspector.selectedImage != nil {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 24, height: 24)
                        .background(Color.black.opacity(0.55), in: Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
                                .allowsHitTesting(false)
                        )
                        .padding(7)
                        .opacity(isPreviewHovered ? 1 : 0)
                        .allowsHitTesting(false)
                }
            }
            .onHover { hovering in
                isPreviewHovered = hovering
            }
            .troveMotion(TroveMotion.hover, value: isPreviewHovered, enabled: animationsEnabled)
            .onTapGesture(count: 2) {
                appState.performAssetOpenTrigger(.doubleClick, targetItemIdx: itemIdx)
            }
            .accessibilityLabel(TroveL10n.f("inspector.s2.preview.a11y_label", fallback: "预览图 %@", name))
            .accessibilityHint(TroveL10n.t("inspector.s2.preview.a11y_hint", fallback: "双击按设定方式打开素材"))

            if inspector.selectedImage != nil {
                InspectorHistogramView(
                    image: inspector.selectedImage,
                    identityKey: "\(iid)-\(appState.layoutRevision)"
                )
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .top, spacing: 6) {
                    Text(name)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(.primary)
                        .textSelection(.enabled)
                        .lineLimit(2)
                        .truncationMode(.middle)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    TroveGlassIconButton(
                        systemImage: "pencil",
                        size: 22,
                        iconSize: 10.5,
                        isDisabled: !appState.isWritable
                    ) {
                        appState.promptRenamePrimaryItem()
                    }
                    .help(appState.isWritable ? TroveL10n.t("inspector.s2.rename_item_tip", fallback: "重命名条目") : appState.readOnlyReasonMessage)
                    .accessibilityLabel(TroveL10n.t("inspector.s2.rename_item_a11y", fallback: "重命名素材"))
                }

                Text(summaryText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                if selectedExtendedMetaItemId == iid, let c2paSlab = selectedExtendedMeta?.c2pa {
                    InspectorC2PABadgePill(
                        sourceType: c2paSlab.digitalSourceType,
                        verifiedChain: false,
                        issuer: c2paSlab.issuer
                    )
                    .equatable()
                    .padding(.top, 2)
                }

                if privacy.isProtected {
                    FlowLayout(spacing: 5, lineSpacing: 4) {
                        if privacy.noAI {
                            privacyStatusBadge(title: TroveL10n.t("inspector.s2.privacy.no_ai", fallback: "禁止 AI 索引"), icon: "nosign")
                        }
                        if privacy.noMCP {
                            privacyStatusBadge(title: TroveL10n.t("inspector.s2.privacy.no_mcp", fallback: "对 MCP 隐藏"), icon: "eye.slash")
                        }
                        if privacy.noCloudAI {
                            privacyStatusBadge(title: TroveL10n.t("inspector.s2.privacy.no_cloud_ai", fallback: "禁止云端 AI"), icon: "lock.shield")
                        }
                    }
                    .padding(.top, 2)
                    .help(TroveL10n.t("inspector.s2.privacy.help", fallback: "受所属文件夹隐私边界保护，可在侧栏文件夹右键「隐私边界」中调整"))
                }
            }

            ICloudItemResidencyCard(appState: appState, itemId: iid, itemIdx: itemIdx)

            // Balanced 4-slot action bar engineered to fit cleanly at min 272pt inspector width without clipping.
            HStack(spacing: 5) {
                InspectorHeroActionPill(itemIdx: itemIdx, title: TroveL10n.t("inspector.s2.hero.lightbox", fallback: "大图"), systemImage: "arrow.up.left.and.arrow.down.right") {
                    appState.openLightbox(itemIdx: itemIdx)
                }

                InspectorHeroActionPill(itemIdx: itemIdx, title: TroveL10n.t("inspector.s2.hero.quicklook", fallback: "预览"), systemImage: "eye") {
                    appState.toggleQuickLook(itemIndices: [itemIdx])
                }

                InspectorHeroActionPill(itemIdx: itemIdx, title: "Finder", systemImage: "folder") {
                    appState.libHandle?.revealItem(itemIdx: itemIdx)
                }

                Menu {
                    Button {
                        appState.toggleShelf(itemIdx: itemIdx)
                    } label: {
                        Label(
                            inShelf
                                ? TroveL10n.t("inspector.s2.menu.remove_shelf", fallback: "移出暂存架")
                                : TroveL10n.t("inspector.s2.menu.add_shelf", fallback: "加入暂存架"),
                            systemImage: inShelf ? "tray.and.arrow.up" : "tray.and.arrow.down"
                        )
                    }
                    Button {
                        appState.addItemsToMoodboard([Int(itemIdx)], boardId: appState.activeMoodboardId)
                    } label: {
                        Label(TroveL10n.t("inspector.s2.menu.add_moodboard", fallback: "加入情绪板"), systemImage: "rectangle.3.group")
                    }
                    .disabled(!appState.isWritable)
                    Button {
                        appState.togglePainterSource(itemIdx: itemIdx)
                    } label: {
                        Label(
                            appState.painterSourceItemIdx == itemIdx
                                ? TroveL10n.t("inspector.s2.menu.cancel_painter", fallback: "取消格式刷源")
                                : TroveL10n.t("inspector.s2.menu.set_painter", fallback: "设为格式刷源"),
                            systemImage: "paintbrush"
                        )
                    }
                    .disabled(!appState.isWritable && appState.painterSourceItemIdx != itemIdx)
                    Button {
                        closeLightboxIfOpenForNavigation()
                        appState.findVisualSimilar(itemIdx: itemIdx)
                    } label: {
                        Label(TroveL10n.t("inspector.s2.menu.find_visual_similar", fallback: "查找相似画面"), systemImage: "sparkles")
                    }
                    Button {
                        showVisualRadarPopover = true
                    } label: {
                        Label(TroveL10n.t("inspector.s2.menu.visual_radar", fallback: "多维视觉雷达…"), systemImage: "scope")
                    }
                    .disabled(!privacy.aiIndexingAllowed)
                    Button {
                        appState.openExportSheet()
                    } label: {
                        Label(TroveL10n.t("inspector.s2.menu.export", fallback: "导出素材…"), systemImage: "square.and.arrow.up")
                    }
                    .disabled(appState.isInPlaceOfflineReadOnly)
                    if appState.isICloudLibrary {
                        let res = appState.cloudResidency(forItemId: iid)
                        Divider()
                        if res.isCloudOnly {
                            Button {
                                Task { @MainActor in _ = await appState.hydrateItem(id: iid) }
                            } label: {
                                Label(TroveL10n.t("icloud.action.download_original", fallback: "下载原文件"), systemImage: "icloud.and.arrow.down")
                            }
                        } else if res == .downloadedSynced {
                            Button {
                                Task { @MainActor in _ = await appState.evictItems(ids: [iid]) }
                            } label: {
                                Label(TroveL10n.t("icloud.action.remove_download", fallback: "移除本地下载（释放空间）"), systemImage: "icloud.slash")
                            }
                        }
                    }
                    Divider()
                    if appState.scope == .trash {
                        Button {
                            appState.restoreSelectedFromTrash()
                        } label: {
                            Label(
                                appState.isInPlaceLibrary
                                    ? TroveL10n.t("inspector.s2.action.unhide", fallback: "取消隐藏")
                                    : TroveL10n.t("inspector.s2.action.restore_trash", fallback: "从废纸篓还原"),
                                systemImage: "arrow.uturn.backward"
                            )
                        }
                        .disabled(!appState.isWritable)
                    } else {
                        Button(role: .destructive) {
                            appState.moveSelectedToTrash()
                        } label: {
                            Label(
                                appState.isInPlaceLibrary
                                    ? TroveL10n.t("inspector.s2.action.remove_or_hide", fallback: "移除 / 隐藏…")
                                    : TroveL10n.t("inspector.s2.action.move_to_trash", fallback: "移到废纸篓"),
                                systemImage: appState.isInPlaceLibrary ? "eye.slash" : "trash"
                            )
                        }
                        .disabled(!appState.isWritable)
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(isMoreMenuHovered ? Color.primary : Color.secondary)
                        .frame(width: 28, height: 24)
                        .background(
                            isMoreMenuHovered ? TroveGlassTokens.controlSurfaceHoverFill : TroveGlassTokens.controlSurfaceFill,
                            in: RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6.5, style: .continuous))
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .troveNoFocusRing()
                .fixedSize()
                .onHover { isMoreMenuHovered = $0 }
                .troveMotion(TroveMotion.hover, value: isMoreMenuHovered, enabled: animationsEnabled)
                .help(TroveL10n.t("inspector.s2.menu.more_actions", fallback: "更多操作"))
                .accessibilityLabel(TroveL10n.t("inspector.s2.menu.more_actions", fallback: "更多操作"))
                .popover(isPresented: $showVisualRadarPopover, arrowEdge: .trailing) {
                    VisualRadarControlView(
                        appState: appState,
                        semanticEngine: appState.semanticEngine,
                        vision: appState.vision,
                        aiModels: appState.aiModels,
                        itemIdx: itemIdx,
                        aiAllowed: privacy.aiIndexingAllowed,
                        isPopover: true
                    ) { weights in
                        showVisualRadarPopover = false
                        closeLightboxIfOpenForNavigation()
                        appState.findVisualRadarSimilar(itemIdx: itemIdx, weights: weights)
                    }
                    .padding(12)
                    .frame(minWidth: 272, idealWidth: 292, maxWidth: 320)
                }
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func ratingAndTriageSection(detail: [String: Any], iid: String) -> some View {
        let star = (detail["star"] as? Int) ?? 0
        let triage = appState.extendedMeta.triageFlag(for: iid)

        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Text(TroveL10n.t("inspector.s2.rating.label", fallback: "评分"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                InspectorStarRow(
                    rating: star,
                    showClearButton: true,
                    allowClearWhenZero: false,
                    isDisabled: !appState.isWritable,
                    animationsEnabled: animationsEnabled
                ) { next in
                    appState.updateSelectedItems(spec: ["star": next])
                }
                .help(appState.isWritable ? TroveL10n.t("inspector.s2.rating.tip", fallback: "点按设置或清除评分") : appState.readOnlyReasonMessage)
            }

            HStack(spacing: 6) {
                Text(TroveL10n.t("inspector.s2.triage.label", fallback: "审片"))
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                InspectorTriagePicker(
                    selection: triage,
                    isDisabled: !appState.isWritable,
                    animationsEnabled: animationsEnabled
                ) { next in
                    guard appState.isWritable else { return }
                    appState.setTriage(next, forItemIds: [iid])
                }
                .help(appState.isWritable ? TroveL10n.t("inspector.s2.triage.tip", fallback: "设置审片状态 (P 精选 / X 淘汰 / U 清除)") : appState.readOnlyReasonMessage)
            }
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func tagsAndFoldersSection(detail: [String: Any], iid: String) -> some View {
        let itemTags = (detail["tags"] as? [String]) ?? []
        let folderIds = (detail["folders"] as? [String]) ?? []
        let folderIdSet = Set(folderIds)
        let stack = appState.extendedMeta.stack(containing: iid)

        InspectorDisclosureSection(TroveL10n.t("inspector.s2.tags.section", fallback: "标签与分类"), count: itemTags.count, animationsEnabled: animationsEnabled) {
            VStack(alignment: .leading, spacing: 10) {
                if !itemTags.isEmpty {
                    FlowLayout(spacing: 5, lineSpacing: 5) {
                        ForEach(itemTags, id: \.self) { tag in
                            InspectorTokenPill(
                                title: "#\(tag)",
                                onTap: {
                                    closeLightboxIfOpenForNavigation()
                                    appState.setScope(.tag(tag))
                                },
                                onRemove: appState.isWritable ? { appState.updateSelectedItems(spec: ["removeTags": [tag]]) } : nil
                            )
                        }
                    }
                }

                InspectorTagAutocompleteInput(
                    appState: appState,
                    text: $inspector.newTagText,
                    excludingTags: Set(itemTags),
                    placeholder: TroveL10n.t("inspector.s2.tags.placeholder", fallback: "添加标签（回车确认）…"),
                    isDisabled: !appState.isWritable,
                    helpText: appState.isWritable
                        ? TroveL10n.t("inspector.s2.tags.help", fallback: "输入标签后按回车添加（支持自动补全与逗号分隔）")
                        : appState.readOnlyReasonMessage
                ) { tagsToAdd in
                    commitTags(tagsToAdd)
                }

                let ancestors = Array(Set(itemTags.flatMap { appState.extendedMeta.ancestorTags(of: $0) })).sorted()
                let shadows = appState.extendedMeta.shadowTags(for: iid)
                if !ancestors.isEmpty || !shadows.isEmpty {
                    FlowLayout(spacing: 6, lineSpacing: 4) {
                        ForEach(ancestors, id: \.self) { anc in
                            Label(anc, systemImage: "arrow.turn.down.right")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        ForEach(shadows, id: \.self) { sh in
                            Label(sh, systemImage: "eye.slash")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                                .help(TroveL10n.t("inspector.s2.tags.shadow_help", fallback: "仅在 Trove 中生效的私有标签"))
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(appState.isInPlaceLibrary
                            ? TroveL10n.t("inspector.s2.folders.virtual_and_dirs", fallback: "虚拟合集与目录")
                            : TroveL10n.t("inspector.s2.folders.label", fallback: "文件夹"))
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if !appState.writableFolders.isEmpty {
                            FolderPickerMenu(
                                folders: appState.writableFolders,
                                checkedFolderIds: folderIdSet,
                                isDisabled: !appState.isWritable
                            ) { f in
                                if folderIdSet.contains(f.id) {
                                    appState.removeSelectedFromFolder(folderId: f.id)
                                } else {
                                    appState.addSelectedToFolder(folderId: f.id)
                                }
                            } label: {
                                Image(systemName: "plus.circle")
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(isAddFolderHovered ? Color.primary : Color.secondary)
                                    .frame(width: 22, height: 22)
                                    .background(
                                        isAddFolderHovered ? TroveGlassTokens.rowHoverFill : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .troveNoFocusRing()
                            .fixedSize()
                            .onHover { isAddFolderHovered = $0 }
                            .troveMotion(TroveMotion.hover, value: isAddFolderHovered, enabled: animationsEnabled)
                            .help(appState.isWritable
                                ? (appState.isInPlaceLibrary
                                    ? TroveL10n.t("inspector.s2.folders.toggle_virtual_tip", fallback: "归档到或移出虚拟合集")
                                    : TroveL10n.t("inspector.s2.folders.toggle_folder_tip", fallback: "归档到或移出文件夹"))
                                : appState.readOnlyReasonMessage)
                            .accessibilityLabel(TroveL10n.t("inspector.s2.folders.add_a11y", fallback: "归档到文件夹"))
                        }
                    }

                    if folderIds.isEmpty {
                        Text(TroveL10n.t("inspector.s2.folders.uncategorized", fallback: "未归类"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        FlowLayout(spacing: 5, lineSpacing: 5) {
                            ForEach(folderIds, id: \.self) { fid in
                                let folderObj = appState.flatFolders.first(where: { $0.id == fid })
                                let fname = folderObj?.name ?? fid
                                let isReadOnlyPhysicalFolder = appState.isInPlaceLibrary && (folderObj?.isPhysicalFS == true)
                                let canRemoveFromFolder = appState.isWritable && !isReadOnlyPhysicalFolder
                                InspectorTokenPill(
                                    title: fname,
                                    systemImage: isReadOnlyPhysicalFolder ? "folder" : "folder.fill",
                                    onTap: {
                                        closeLightboxIfOpenForNavigation()
                                        appState.setScope(.folder(fid))
                                    },
                                    onRemove: canRemoveFromFolder ? { appState.removeSelectedFromFolder(folderId: fid) } : nil
                                )
                            }
                        }
                    }
                }

                if let stack {
                    HStack(spacing: 6) {
                        Label(
                            TroveL10n.f("inspector.s2.stack.label", fallback: "叠放 · %@ (%lld)", stack.name, stack.memberIds.count),
                            systemImage: "square.stack.3d.up"
                        )
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.stack.ungroup", fallback: "拆散"),
                            style: .subtle,
                            isDisabled: !appState.isWritable,
                            compact: true
                        ) {
                            guard appState.isWritable else { return }
                            appState.dissolveStackContainingSelection()
                        }
                        .help(appState.isWritable ? TroveL10n.t("inspector.s2.stack.ungroup_tip", fallback: "拆散此叠放组") : appState.readOnlyReasonMessage)
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    private func commitNewTag() {
        let parts = TroveFormat.parseTags(inspector.newTagText)
        commitTags(parts)
    }

    private func commitTags(_ parts: [String]) {
        guard appState.isWritable, !parts.isEmpty else { return }
        appState.updateSelectedItems(spec: ["addTags": parts])
        inspector.newTagText = ""
    }

    @ViewBuilder
    private func annotationSection(detail: [String: Any]) -> some View {
        let saved = (detail["annotation"] as? String) ?? ""
        let isDirty = inspector.annotationDraft != saved

        InspectorDisclosureSection(TroveL10n.t("inspector.s2.note.section", fallback: "注释"), animationsEnabled: animationsEnabled) {
            if isDirty && appState.isWritable {
                TroveGlassPillButton(title: TroveL10n.t("inspector.s2.common.save", fallback: "保存"), style: .accent, compact: true) {
                    appState.updateSelectedItems(spec: ["annotation": inspector.annotationDraft])
                }
            }
        } content: {
            TroveGlassTextField(
                placeholder: TroveL10n.t("inspector.s2.note.placeholder", fallback: "添加注释…"),
                text: $inspector.annotationDraft,
                axis: .vertical,
                lineLimit: 2...5,
                font: .caption,
                isDisabled: !appState.isWritable,
                paddingH: 8,
                paddingV: 6,
                accessibilityLabelText: TroveL10n.t("inspector.s2.note.a11y", fallback: "素材注释"),
                onFocusChanged: { focused in
                    if !focused && inspector.annotationDraft != saved && appState.isWritable {
                        appState.updateSelectedItems(spec: ["annotation": inspector.annotationDraft])
                    }
                }
            )
            .help(appState.isWritable ? TroveL10n.t("inspector.s2.note.help", fallback: "编辑素材注释，失焦或点按保存按钮写入") : appState.readOnlyReasonMessage)
        }
    }

    @ViewBuilder
    private func palettesSection(pals: [[String: Any]], itemIdx: UInt32) -> some View {
        InspectorDisclosureSection(TroveL10n.t("inspector.s2.palette.section", fallback: "主色调"), animationsEnabled: animationsEnabled) {
            if let copiedHex {
                HStack(spacing: 3) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8.5, weight: .bold))
                    Text(copiedHex)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .font(.caption2.monospaced().weight(.medium))
                .foregroundStyle(.green)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.green.opacity(0.12), in: Capsule())
                .transition(.opacity)
            }
        } content: {
            HStack(spacing: 5) {
                ForEach(Array(pals.prefix(6).enumerated()), id: \.offset) { _, p in
                    if let arr = p["color"] as? [Any], arr.count >= 3 {
                        let r = (arr[0] as? NSNumber)?.intValue ?? 0
                        let g = (arr[1] as? NSNumber)?.intValue ?? 0
                        let b = (arr[2] as? NSNumber)?.intValue ?? 0
                        let hex = TroveFormat.hexColor(r, g, b)
                        let swatchColor = Color(
                            red: Double(r) / 255.0,
                            green: Double(g) / 255.0,
                            blue: Double(b) / 255.0
                        )
                        InspectorColorWell(
                            color: swatchColor,
                            hex: hex,
                            isCopied: copiedHex == hex,
                            onCopy: {
                                TrovePasteboard.copy(hex)
                                markCopiedHex(hex)
                                appState.showToast(TroveL10n.f("inspector.s2.palette.copied_hex", fallback: "已复制色值 %@", hex))
                            },
                            onCopyFormat: { label, text in
                                TrovePasteboard.copy(text)
                                markCopiedHex(text)
                                appState.showToast(TroveL10n.f("inspector.s2.palette.copied_format", fallback: "已复制 %@", label))
                            },
                            onFilterSimilar: {
                                closeLightboxIfOpenForNavigation()
                                appState.filters.colorHex = hex
                                appState.showFilterBar = true
                                appState.runQueryAndLayout()
                            },
                            onFindColorSimilar: {
                                closeLightboxIfOpenForNavigation()
                                appState.findColorSimilar(itemIdx: itemIdx)
                            }
                        )
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }

    @ViewBuilder
    private func compoundMembersSection(
        parentId: String,
        kind: CompoundKind,
        members: [AssetMemberRecord]
    ) -> some View {
        let title = kind != .none
            ? kind.displayName
            : TroveL10n.t("compound.section.title", fallback: "复合资产成员")
        InspectorDisclosureSection(title, animationsEnabled: animationsEnabled, storageKey: "compound_members") {
            Text("\(members.count)")
                .font(.caption2.monospacedDigit().weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(TroveGlassTokens.controlSurfaceFill, in: Capsule())
        } content: {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(members.prefix(12)) { member in
                    HStack(spacing: 6) {
                        Image(systemName: member.isPrimary ? "star.circle.fill" : AssetTaxonomy.sfSymbol(forExt: member.ext))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(member.isPrimary ? Color.accentColor : Color.secondary)
                            .frame(width: 15)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(member.displayFileName)
                                .font(.caption.weight(member.isPrimary ? .semibold : .regular))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            HStack(spacing: 4) {
                                Text(member.role.uppercased())
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                if member.sizeBytes > 0 {
                                    Text("· \(TroveFormat.bytes(member.sizeBytes))")
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(.tertiary)
                                }
                            }
                        }

                        Spacer(minLength: 4)

                        if member.isPrimary {
                            Text(TroveL10n.t("compound.primary_badge", fallback: "主文件"))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(Color.accentColor)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        } else {
                            Button(TroveL10n.t("compound.set_primary", fallback: "设为主")) {
                                appState.setCompoundPrimaryMember(parentId: parentId, memberId: member.id)
                            }
                            .buttonStyle(.plain)
                            .troveNoFocusRing()
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(appState.isWritable ? Color.accentColor : Color.secondary.opacity(0.5))
                            .disabled(!appState.isWritable)
                            .help(
                                appState.isWritable
                                    ? TroveL10n.t("compound.set_primary.tooltip", fallback: "将此成员设为复合资产主封面与默认检视文件")
                                    : appState.readOnlyReasonMessage
                            )
                        }
                    }
                    .padding(.vertical, 2)
                }

                if members.count > 12 {
                    Text(TroveL10n.f("compound.more_members", fallback: "以及其余 %d 个成员文件…", members.count - 12))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                HStack {
                    Spacer()
                    TroveGlassPillButton(
                        title: TroveL10n.t("compound.dissolve", fallback: "拆散为独立文件"),
                        systemImage: "rectangle.stack.badge.minus",
                        style: .destructive,
                        isDisabled: !appState.isWritable,
                        compact: true
                    ) {
                        appState.dissolveCompoundAsset(id: parentId)
                    }
                    .help(
                        appState.isWritable
                            ? TroveL10n.t("compound.dissolve.tooltip", fallback: "拆散复合包并永久豁免自动重合并（不改动磁盘文件，支持 ⌘Z 撤销）")
                            : appState.readOnlyReasonMessage
                    )
                }
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private func virtualPayloadSummarySection(itemIdx: UInt32, itemId: String, payload: AssetPayloadRecord) -> some View {
        let typed = payload.typedKind
        let title = typed?.displayName ?? TroveL10n.t("virtual.section.title", fallback: "轻量内联资产")
        InspectorDisclosureSection(title, animationsEnabled: animationsEnabled, storageKey: "virtual_payload") {
            Text(TroveL10n.t("representation.virtual", fallback: "内联"))
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(TroveGlassTokens.controlSurfaceFill, in: Capsule())
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                let swatches = payload.swatchHexColors
                if !swatches.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(Array(swatches.prefix(6).enumerated()), id: \.offset) { _, hex in
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(TroveFormat.colorFromName(hex) ?? Color.gray)
                                .frame(height: 24)
                        }
                    }
                }

                let vars = payload.promptVariables
                if !vars.isEmpty {
                    FlowLayout(spacing: 4, lineSpacing: 4) {
                        ForEach(vars.prefix(8), id: \.self) { v in
                            Text("{{\(v)}}")
                                .font(.system(size: 10, design: .monospaced).weight(.medium))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.accentColor.opacity(0.14), in: Capsule())
                        }
                    }
                }

                let snippet = payload.previewText.isEmpty ? payload.bodyText : payload.previewText
                if !snippet.isEmpty {
                    Text(snippet)
                        .font(typed == .codeSnippet ? .system(.caption2, design: .monospaced) : .caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(5)
                        .textSelection(.enabled)
                }

                FlowLayout(spacing: 6, lineSpacing: 6) {
                    TroveGlassPillButton(
                        title: TroveL10n.t("stage.action.copy_output", fallback: "一键复制"),
                        systemImage: "doc.on.doc",
                        style: .subtle,
                        compact: true
                    ) {
                        let out = payload.bodyText.isEmpty ? (payload.bodyJson ?? payload.previewText) : payload.bodyText
                        TrovePasteboard.copy(out)
                        appState.showToast(TroveL10n.t("stage.toast.copied", fallback: "已复制到剪贴板"), severity: .success)
                    }

                    TroveGlassPillButton(
                        title: TroveL10n.t("virtual.materialize_btn", fallback: "导出为文件…"),
                        systemImage: "doc.badge.arrow.up",
                        style: .subtle,
                        isDisabled: appState.isInPlaceOfflineReadOnly || itemId.isEmpty,
                        compact: true
                    ) {
                        let panel = NSOpenPanel()
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.canCreateDirectories = true
                        panel.allowsMultipleSelection = false
                        panel.title = TroveL10n.t("virtual.materialize.panel_title", fallback: "选择将虚拟资产导出为实体文件的目标目录")
                        panel.prompt = TroveL10n.t("virtual.materialize.panel_prompt", fallback: "导出到此目录")
                        panel.begin { resp in
                            guard resp == .OK, let outDir = panel.url else { return }
                            Task { @MainActor in
                                if let res = await appState.materializeVirtualAsset(itemId: itemId, outDir: outDir) {
                                    if let firstPath = res.files.first {
                                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: firstPath)])
                                    }
                                }
                            }
                        }
                    }
                    .help(appState.isInPlaceOfflineReadOnly ? appState.readOnlyReasonMessage : TroveL10n.t("virtual.materialize.help", fallback: "将此内联虚拟资产实体化输出为磁盘文件"))

                    TroveGlassPillButton(
                        title: TroveL10n.t("virtual.open_stage", fallback: "检视舞台"),
                        systemImage: "arrow.up.left.and.arrow.down.right",
                        style: .accent,
                        compact: true
                    ) {
                        appState.openLightbox(itemIdx: itemIdx)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func metadataSection(detail: [String: Any]) -> some View {
        let ext = (detail["ext"] as? String)?.uppercased() ?? "—"
        let w = (detail["width"] as? Int) ?? Int((detail["width"] as? Double) ?? 0)
        let h = (detail["height"] as? Int) ?? Int((detail["height"] as? Double) ?? 0)
        let sz = (detail["size"] as? NSNumber)?.int64Value ?? 0
        let dur = (detail["duration"] as? NSNumber)?.doubleValue ?? 0
        let btime = (detail["btime"] as? NSNumber)?.int64Value
        let mtime = (detail["mtime"] as? NSNumber)?.int64Value
        let urlStr = (detail["url"] as? String) ?? ""

        let iid = (detail["id"] as? String) ?? ""
        let trimmedURL = inspector.urlDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        let savedURL = urlStr.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlDirty = trimmedURL != savedURL
        let openableURL: URL? = {
            guard let u = URL(string: trimmedURL),
                  let scheme = u.scheme?.lowercased(),
                  scheme == "http" || scheme == "https"
            else { return nil }
            return u
        }()

        InspectorDisclosureSection(TroveL10n.t("inspector.s2.info.section", fallback: "信息"), animationsEnabled: animationsEnabled) {
            if urlDirty && appState.isWritable {
                TroveGlassPillButton(title: TroveL10n.t("inspector.s2.info.save_url", fallback: "保存链接"), style: .accent, compact: true) {
                    commitURLDraftIfNeeded(savedURL: savedURL, itemId: iid)
                }
            }
        } content: {
            VStack(spacing: 4) {
                InspectorInfoRow(label: TroveL10n.t("inspector.s2.info.format", fallback: "格式"), value: ext, monospaced: true)
                if w > 0 && h > 0 {
                    let mp = Double(w * h) / 1_000_000.0
                    let dimStr = mp >= 0.5 ? String(format: "%d × %d (%.1f MP)", w, h, mp) : "\(w) × \(h)"
                    InspectorInfoRow(label: TroveL10n.t("inspector.s2.info.dimensions", fallback: "尺寸"), value: dimStr, monospaced: true)
                }
                InspectorInfoRow(label: TroveL10n.t("inspector.s2.info.size", fallback: "大小"), value: TroveFormat.bytes(sz), monospaced: true)
                if dur > 0.5 {
                    InspectorInfoRow(label: TroveL10n.t("inspector.s2.info.duration", fallback: "时长"), value: TroveFormat.duration(dur), monospaced: true)
                }
                InspectorInfoRow(label: TroveL10n.t("inspector.s2.info.imported", fallback: "导入"), value: TroveFormat.dateMs(btime), monospaced: true)
                InspectorInfoRow(label: TroveL10n.t("inspector.s2.info.modified", fallback: "修改"), value: TroveFormat.dateMs(mtime), monospaced: true)
                if appState.isICloudLibrary, !iid.isEmpty {
                    let iCloudVal = appState.needsApplePhotosAuthorization
                        ? TroveL10n.t("apple_photos.inspector.auth_required", fallback: "需要「照片」访问权限")
                        : appState.cloudResidency(forItemId: iid).label
                    InspectorInfoRow(label: "iCloud", value: iCloudVal)
                }

                HStack(alignment: .center, spacing: 6) {
                    Text(TroveL10n.t("inspector.s2.info.source", fallback: "来源"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: 44, alignment: .leading)

                    TroveGlassTextField(
                        placeholder: TroveL10n.t("inspector.s2.info.url_placeholder", fallback: "添加来源链接…"),
                        text: $inspector.urlDraft,
                        font: .caption,
                        isDisabled: !appState.isWritable,
                        paddingH: 7,
                        paddingV: 4.5,
                        accessibilityLabelText: TroveL10n.t("inspector.s2.info.url_a11y", fallback: "来源链接"),
                        onFocusChanged: { focused in
                            if !focused {
                                commitURLDraftIfNeeded(savedURL: savedURL, itemId: iid)
                            }
                        },
                        onSubmit: {
                            commitURLDraftIfNeeded(savedURL: savedURL, itemId: iid)
                        }
                    )
                    .help(appState.isWritable ? TroveL10n.t("inspector.s2.info.url_help", fallback: "输入来源 URL，按回车或失焦保存") : appState.readOnlyReasonMessage)

                    // Fixed 24x24 trailing slot prevents TextField width shift as URL validity changes.
                    TroveGlassIconButton(
                        systemImage: "arrow.up.right.square",
                        size: 24,
                        iconSize: 11.5,
                        isActive: openableURL != nil,
                        isDisabled: openableURL == nil
                    ) {
                        if let openableURL {
                            NSWorkspace.shared.open(openableURL)
                        }
                    }
                    .help(
                        openableURL.map { TroveL10n.f("inspector.s2.info.open_url_tip", fallback: "在默认浏览器中打开 %@", $0.absoluteString) }
                            ?? TroveL10n.t("inspector.s2.info.open_url_invalid_tip", fallback: "输入有效的 http(s) 链接后可直接打开")
                    )
                    .accessibilityLabel(TroveL10n.t("inspector.s2.info.open_url_a11y", fallback: "在默认浏览器中打开来源链接"))
                }
                .padding(.top, 4)
            }
        }
    }

    // MARK: - Privacy Badge, Camera EXIF & AI Generation Metadata Sections (M3)

    private func privacyStatusBadge(title: String, icon: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(.orange)
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 2.5)
        .background(Color.orange.opacity(0.11), in: Capsule())
    }

    @ViewBuilder
    private func exifMetadataSection(exif: ItemExifInfo) -> some View {
        let triadParts: [String] = [
            exif.formattedFocalLength,
            exif.formattedAperture,
            exif.formattedShutter,
            exif.formattedISO,
        ].compactMap { $0 }

        InspectorDisclosureSection(TroveL10n.t("inspector.s2.exif.section", fallback: "相机与拍摄参数"), initiallyExpanded: true, animationsEnabled: animationsEnabled) {
            VStack(alignment: .leading, spacing: 7) {
                if !triadParts.isEmpty {
                    Text(triadParts.joined(separator: " · "))
                        .font(.caption.weight(.medium).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(2)
                        .textSelection(.enabled)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                }

                VStack(spacing: 2) {
                    if let cam = exif.camera, !cam.isEmpty {
                        InspectorClickableInfoRow(
                            label: TroveL10n.t("inspector.s2.exif.camera", fallback: "相机"),
                            value: cam,
                            tooltip: TroveL10n.f("inspector.s2.exif.filter_camera_tip", fallback: "点击按相机「%@」快速筛选", cam),
                            animationsEnabled: animationsEnabled
                        ) {
                            closeLightboxIfOpenForNavigation()
                            appState.filters.cameraFilter = cam
                            appState.showFilterBar = true
                            appState.showAdvancedFilterDrawer = true
                            appState.runQueryAndLayout()
                            appState.showToast(TroveL10n.f("inspector.s2.exif.filter_camera_toast", fallback: "已按相机「%@」筛选", cam))
                        }
                    }
                    if let lens = exif.lens, !lens.isEmpty {
                        InspectorClickableInfoRow(
                            label: TroveL10n.t("inspector.s2.exif.lens", fallback: "镜头"),
                            value: lens,
                            tooltip: TroveL10n.f("inspector.s2.exif.filter_lens_tip", fallback: "点击按镜头「%@」快速筛选", lens),
                            animationsEnabled: animationsEnabled
                        ) {
                            closeLightboxIfOpenForNavigation()
                            appState.filters.lensFilter = lens
                            appState.showFilterBar = true
                            appState.showAdvancedFilterDrawer = true
                            appState.runQueryAndLayout()
                            appState.showToast(TroveL10n.f("inspector.s2.exif.filter_lens_toast", fallback: "已按镜头「%@」筛选", lens))
                        }
                    }
                    if let fl = exif.formattedFocalLength {
                        InspectorInfoRow(label: TroveL10n.t("inspector.s2.exif.focal_length", fallback: "焦距"), value: fl, monospaced: true)
                    }
                    if let ap = exif.formattedAperture {
                        InspectorInfoRow(label: TroveL10n.t("inspector.s2.exif.aperture", fallback: "光圈"), value: ap, monospaced: true)
                    }
                    if let sh = exif.formattedShutter {
                        InspectorInfoRow(label: TroveL10n.t("inspector.s2.exif.shutter", fallback: "快门"), value: sh, monospaced: true)
                    }
                    if let iso = exif.formattedISO {
                        InspectorInfoRow(label: "ISO", value: iso, monospaced: true)
                    }
                    if let cs = exif.colorSpace, !cs.isEmpty {
                        InspectorInfoRow(label: TroveL10n.t("inspector.s2.exif.color_space", fallback: "色彩空间"), value: cs, monospaced: true)
                    }
                    if let taken = exif.takenAtMs, taken > 0 {
                        InspectorInfoRow(label: TroveL10n.t("inspector.s2.exif.taken_at", fallback: "拍摄"), value: TroveFormat.dateMs(taken), monospaced: true)
                    }
                    if let lat = exif.gpsLat, let lon = exif.gpsLon {
                        let coordStr = String(format: "%.4f, %.4f", lat, lon)
                        InspectorClickableInfoRow(
                            label: "GPS",
                            value: coordStr,
                            systemImage: "map",
                            monospaced: true,
                            tooltip: TroveL10n.t("inspector.s2.exif.gps_tip", fallback: "点击在 Apple Maps 中查看拍摄位置"),
                            animationsEnabled: animationsEnabled,
                            actionKey: String(format: "%.6f,%.6f", lat, lon)
                        ) {
                            if let url = URL(string: String(format: "https://maps.apple.com/?ll=%.6f,%.6f&q=Photo", lat, lon)) {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                }
            }
        }
    }

    private static func friendlyGeneratorLabel(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "comfyui": return "ComfyUI"
        case "a1111": return "A1111 / Forge"
        case "flux": return "Flux"
        case "novelai": return "NovelAI"
        case "midjourney": return "Midjourney"
        default: return raw
        }
    }

    @ViewBuilder
    private var c2paProvenanceBannerSection: some View {
        InspectorDisclosureSection(
            TroveL10n.t("inspector.provenance.title", fallback: "内容凭证 (C2PA)"),
            initiallyExpanded: true,
            animationsEnabled: animationsEnabled
        ) {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.seal.fill")
                    .font(.system(size: 10))
                    .foregroundStyle(.green)
                Text("C2PA")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.green)
            }
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2)
            .background(Color.green.opacity(0.14), in: Capsule())
        } content: {
            Text(TroveL10n.t("inspector.provenance.c2pa_desc", fallback: "检测到 C2PA Content Credentials 签名清单，包含来源与编辑历史凭证。"))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func aiMetadataSection(aiMeta: ItemAIMetaInfo, hasC2PA: Bool = false) -> some View {
        let samplerDisplay: String? = {
            switch (aiMeta.sampler, aiMeta.scheduler) {
            case (let s?, let sch?) where !s.isEmpty && !sch.isEmpty:
                return "\(s) / \(sch)"
            case (let s?, _) where !s.isEmpty:
                return s
            case (_, let sch?) where !sch.isEmpty:
                return sch
            default:
                return nil
            }
        }()

        let paramsDisplay: String? = {
            var parts: [String] = []
            if let steps = aiMeta.steps { parts.append("\(steps) steps") }
            if let cfg = aiMeta.cfgScale { parts.append(String(format: "CFG %.1f", cfg)) }
            return parts.isEmpty ? nil : parts.joined(separator: " · ")
        }()

        InspectorDisclosureSection(
            TroveL10n.t("inspector.ai.title", fallback: "AI 生成配方"),
            initiallyExpanded: true,
            animationsEnabled: animationsEnabled
        ) {
            if hasC2PA {
                HStack(spacing: 3.5) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.system(size: 9.5))
                    Text("C2PA")
                        .font(.system(size: 9.5, weight: .semibold))
                }
                .foregroundStyle(.green)
                .padding(.horizontal, 6)
                .padding(.vertical, 1.5)
                .background(Color.green.opacity(0.14), in: Capsule())
                .help(TroveL10n.t("inspector.provenance.c2pa_badge_help", fallback: "包含 C2PA Content Credentials 内容来源凭证"))
            }
        } content: {
            VStack(alignment: .leading, spacing: 8) {
                VStack(spacing: 2) {
                    if let gen = aiMeta.generator, !gen.isEmpty {
                        InspectorClickableInfoRow(
                            label: TroveL10n.t("inspector.ai.generator", fallback: "生成器"),
                            value: Self.friendlyGeneratorLabel(gen),
                            tooltip: TroveL10n.f("inspector.ai.filter_generator_tip", fallback: "点击筛选全部 %@ 作品", Self.friendlyGeneratorLabel(gen)),
                            animationsEnabled: animationsEnabled,
                            actionKey: gen
                        ) {
                            closeLightboxIfOpenForNavigation()
                            appState.filters.aiGenerator = gen
                            appState.showFilterBar = true
                            appState.showAdvancedFilterDrawer = true
                            appState.runQueryAndLayout()
                        }
                    }
                    if let model = aiMeta.modelName, !model.isEmpty {
                        InspectorClickableInfoRow(
                            label: TroveL10n.t("inspector.ai.model", fallback: "模型"),
                            value: model,
                            tooltip: TroveL10n.f("inspector.ai.filter_model_tip", fallback: "点击按模型「%@」快筛", model),
                            animationsEnabled: animationsEnabled
                        ) {
                            closeLightboxIfOpenForNavigation()
                            appState.filters.aiModel = model
                            appState.showFilterBar = true
                            appState.showAdvancedFilterDrawer = true
                            appState.runQueryAndLayout()
                        }
                    }
                    if let hash = aiMeta.modelHash, !hash.isEmpty {
                        InspectorInfoRow(label: "Hash", value: hash, monospaced: true)
                    }
                    if let seed = aiMeta.seed, !seed.isEmpty {
                        InspectorClickableInfoRow(
                            label: "Seed",
                            value: seed,
                            monospaced: true,
                            tooltip: TroveL10n.f("inspector.ai.search_seed_tip", fallback: "点击搜索相同种子 %@", seed),
                            animationsEnabled: animationsEnabled
                        ) {
                            closeLightboxIfOpenForNavigation()
                            appState.searchMode = .keyword
                            appState.searchText = seed
                            appState.runQueryAndLayout()
                        }
                    }
                    if let samp = samplerDisplay {
                        InspectorInfoRow(label: TroveL10n.t("inspector.ai.sampler", fallback: "采样器"), value: samp)
                    }
                    if let prm = paramsDisplay {
                        InspectorInfoRow(label: TroveL10n.t("inspector.ai.params", fallback: "参数"), value: prm, monospaced: true)
                    }
                }

                // LoRA Chips (click to quick-filter)
                if !aiMeta.loras.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("LoRA (\(aiMeta.loras.count))")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        FlowLayout(spacing: 5, lineSpacing: 5) {
                            ForEach(aiMeta.loras, id: \.self) { lora in
                                InspectorTokenPill(
                                    title: lora,
                                    systemImage: "puzzlepiece.extension",
                                    onTap: {
                                        closeLightboxIfOpenForNavigation()
                                        let base = lora.split(separator: ":").first.map(String.init) ?? lora
                                        appState.filters.aiLora = base
                                        appState.showFilterBar = true
                                        appState.showAdvancedFilterDrawer = true
                                        appState.runQueryAndLayout()
                                        appState.showToast(TroveL10n.f("inspector.s2.ai.filter_lora_toast", fallback: "已按 LoRA「%@」快筛", base))
                                    }
                                )
                                .help(TroveL10n.f("inspector.s2.ai.filter_lora_tip", fallback: "点按按 LoRA「%@」筛选", lora))
                            }
                        }
                    }
                    .padding(.top, 2)
                }

                if !aiMeta.prompt.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 6) {
                            Text("Prompt")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Button(TroveL10n.t("inspector.s2.ai.expand_full", fallback: "展开全文")) {
                                expandedAIPromptMeta = aiMeta
                            }
                            .buttonStyle(.plain)
                            .troveNoFocusRing()
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)

                            InspectorCopyActionButton(title: TroveL10n.t("inspector.s2.common.copy", fallback: "复制"), systemImage: "doc.on.doc", animationsEnabled: animationsEnabled) {
                                TrovePasteboard.copy(aiMeta.prompt)
                                appState.showToast(TroveL10n.t("inspector.s2.ai.copied_prompt", fallback: "已复制 Prompt"))
                            }
                        }

                        Text(aiMeta.prompt)
                            .font(.caption2)
                            .foregroundStyle(.primary.opacity(0.88))
                            .lineLimit(8)
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                    }
                }

                if !aiMeta.negativePrompt.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack {
                            Text("Negative Prompt")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Spacer()
                            InspectorCopyActionButton(title: TroveL10n.t("inspector.s2.common.copy", fallback: "复制"), animationsEnabled: animationsEnabled) {
                                TrovePasteboard.copy(aiMeta.negativePrompt)
                                appState.showToast(TroveL10n.t("inspector.s2.ai.copied_neg_prompt", fallback: "已复制 Negative Prompt"))
                            }
                        }

                        Text(aiMeta.negativePrompt)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(5)
                            .textSelection(.enabled)
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                    }
                }

                // ComfyUI workflow.json copy & export buttons
                if let wfJson = aiMeta.workflowJson, !wfJson.isEmpty {
                    HStack(spacing: 6) {
                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.ai.copy_workflow", fallback: "复制 workflow.json"),
                            systemImage: "curlybraces",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            TrovePasteboard.copy(wfJson)
                            appState.showToast(TroveL10n.t("inspector.s2.ai.copied_workflow", fallback: "已复制 ComfyUI workflow.json"))
                        }

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.common.export", fallback: "导出"),
                            systemImage: "square.and.arrow.up",
                            style: .subtle,
                            compact: true
                        ) {
                            exportComfyWorkflowJSON(wfJson)
                        }
                    }
                } else if let raw = aiMeta.rawParamsText, !raw.isEmpty {
                    TroveGlassPillButton(
                        title: TroveL10n.t("inspector.s2.ai.view_raw_params", fallback: "查看完整生成参数"),
                        systemImage: "doc.plaintext",
                        style: .subtle,
                        fillWidth: true,
                        compact: true
                    ) {
                        expandedAIPromptMeta = aiMeta
                    }
                }
            }
        }
    }

    private func exportComfyWorkflowJSON(_ jsonText: String) {
        let panel = NSSavePanel()
        panel.title = TroveL10n.t("inspector.s2.ai.export_workflow_title", fallback: "导出 ComfyUI workflow.json")
        let baseName = (inspector.selectedDetail?["name"] as? String) ?? "workflow"
        panel.nameFieldStringValue = "\(baseName)_workflow.json"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let dst = panel.url else { return }
        do {
            try jsonText.write(to: dst, atomically: true, encoding: .utf8)
            appState.showToast(
                TroveL10n.f("inspector.s2.ai.exported_toast", fallback: "已导出 %@", dst.lastPathComponent),
                viewActionTitle: TroveL10n.t("inspector.s2.common.reveal", fallback: "定位")
            ) {
                NSWorkspace.shared.activateFileViewerSelecting([dst])
            }
        } catch {
            appState.showToast(TroveL10n.f("inspector.s2.ai.export_failed_toast", fallback: "导出失败：%@", error.localizedDescription))
        }
    }

    // MARK: - >=2 Selected: Batch Inspector 2.0 (Total Bytes, Mixed States, Union Tag Counts, Safe Append Notes)

    private struct BatchSelectionMetrics: Sendable {
        let count: Int
        let totalBytes: Int64
        let uniformStar: Int? // nil = mixed
        let uniformTriage: TriageFlag? // nil = mixed
        let unionTags: [(tag: String, count: Int)]
    }

    private var batchInspectorView: some View {
        let selCount = selectionState.selectedItemIndices.count
        let metrics = cachedBatchMetrics.count == selCount
            ? cachedBatchMetrics
            : BatchSelectionMetrics(
                count: selCount,
                totalBytes: cachedBatchMetrics.totalBytes,
                uniformStar: cachedBatchMetrics.uniformStar,
                uniformTriage: cachedBatchMetrics.uniformTriage,
                unionTags: cachedBatchMetrics.unionTags
            )
        let roReason = appState.readOnlyReasonMessage
        let isAppendMode = batchAnnotationMode == .append
        let cloudOnlyIds = cachedBatchCloudOnlyIds
        let downloadedIds = cachedBatchDownloadedIds

        return VStack(alignment: .leading, spacing: 15) {
            // Selection Summary Header (frameless native macOS 26 style)
            HStack(spacing: 10) {
                Image(systemName: "square.stack.3d.up")
                    .font(.system(size: 20, weight: .regular))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)

                VStack(alignment: .leading, spacing: 2) {
                    Text(TroveL10n.f("inspector.s2.batch.selected_count", fallback: "已选中 %@ 项", TroveFormat.count(metrics.count)))
                        .font(.system(size: 14, weight: .semibold))
                        .lineLimit(1)
                    Text(metrics.count > 400
                        ? TroveL10n.f("inspector.s2.batch.total_bytes_sampled", fallback: "总体积 %@（前 400 项）", TroveFormat.bytes(metrics.totalBytes))
                        : TroveL10n.f("inspector.s2.batch.total_bytes", fallback: "总体积 %@", TroveFormat.bytes(metrics.totalBytes)))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            TroveGlassDivider()

            if appState.isICloudLibrary {
                VStack(alignment: .leading, spacing: 7) {
                    HStack(spacing: 6) {
                        Image(systemName: "icloud")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(TroveL10n.t("inspector.s2.batch.icloud_residency", fallback: "iCloud 驻留状态"))
                            .font(.caption.weight(.semibold))
                        Spacer()
                        Text(TroveL10n.f("inspector.s2.batch.icloud_counts", fallback: "本地 %lld · 云端 %lld", downloadedIds.count, cloudOnlyIds.count))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    HStack(spacing: 6) {
                        TroveGlassPillButton(
                            title: TroveL10n.f("inspector.s2.batch.icloud_download", fallback: "下载本地 (%lld)", cloudOnlyIds.count),
                            systemImage: "icloud.and.arrow.down",
                            style: .accent,
                            isDisabled: cloudOnlyIds.isEmpty,
                            fillWidth: true,
                            compact: true
                        ) {
                            Task { @MainActor in
                                _ = await appState.hydrateItems(ids: cloudOnlyIds)
                            }
                        }
                        TroveGlassPillButton(
                            title: TroveL10n.f("inspector.s2.batch.icloud_evict", fallback: "释放空间 (%lld)", downloadedIds.count),
                            systemImage: "icloud.slash",
                            style: .subtle,
                            isDisabled: downloadedIds.isEmpty,
                            fillWidth: true,
                            compact: true
                        ) {
                            Task { @MainActor in
                                _ = await appState.evictItems(ids: downloadedIds)
                            }
                        }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 9)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                .troveRecessedWell(cornerRadius: TroveGlassTokens.cardRadius)

                TroveGlassDivider()
            }

            // Batch Rating & Triage (frameless)
            VStack(spacing: 10) {
                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Text(TroveL10n.t("inspector.s2.rating.label", fallback: "评分"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if metrics.uniformStar == nil {
                            Text(TroveL10n.t("inspector.s2.batch.mixed_badge", fallback: "混合"))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                    }
                    Spacer(minLength: 4)
                    InspectorStarRow(
                        rating: metrics.uniformStar ?? 0,
                        showClearButton: true,
                        allowClearWhenZero: true,
                        isDisabled: !appState.isWritable,
                        animationsEnabled: animationsEnabled
                    ) { star in
                        appState.updateSelectedItems(spec: ["star": star])
                    }
                    .help(appState.isWritable ? TroveL10n.t("inspector.s2.batch.rating_tip", fallback: "批量设置或清零所选素材评分") : roReason)
                }

                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Text(TroveL10n.t("inspector.s2.triage.label", fallback: "审片"))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if metrics.uniformTriage == nil {
                            Text(TroveL10n.t("inspector.s2.batch.mixed_badge", fallback: "混合"))
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                    }
                    Spacer(minLength: 4)
                    InspectorTriagePicker(
                        selection: metrics.uniformTriage ?? batchTriage,
                        isDisabled: !appState.isWritable,
                        animationsEnabled: animationsEnabled
                    ) { next in
                        guard appState.isWritable else { return }
                        batchTriage = next
                        appState.setTriageForSelection(next)
                    }
                    .help(appState.isWritable ? TroveL10n.t("inspector.s2.batch.triage_tip", fallback: "批量设置审片标记") : roReason)
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            TroveGlassDivider()

            // Batch Tags & Folders Glass Card
            InspectorDisclosureSection(TroveL10n.t("inspector.s2.batch.tags_folders_section", fallback: "批量标签与文件夹"), count: metrics.unionTags.count, animationsEnabled: animationsEnabled) {
                let commonTags = cachedBatchCommonTags
                let commonFolders = cachedBatchCommonFolders
                let totalSampled = min(metrics.count, 400)

                VStack(alignment: .leading, spacing: 10) {
                    if !metrics.unionTags.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(TroveL10n.t("inspector.s2.batch.union_tags_hint", fallback: "并集标签（部分共有显示计数）"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            FlowLayout(spacing: 5, lineSpacing: 5) {
                                ForEach(metrics.unionTags.prefix(24), id: \.tag) { entry in
                                    let isPartial = entry.count < totalSampled
                                    InspectorTokenPill(
                                        title: isPartial ? "#\(entry.tag) \(entry.count)/\(totalSampled)" : "#\(entry.tag)",
                                        onTap: {
                                            if isPartial && appState.isWritable {
                                                appState.updateSelectedItems(spec: ["addTags": [entry.tag]])
                                            } else {
                                                closeLightboxIfOpenForNavigation()
                                                appState.setScope(.tag(entry.tag))
                                            }
                                        },
                                        onRemove: appState.isWritable ? {
                                            Task { @MainActor in
                                                _ = await appState.batchRemoveTags([entry.tag])
                                            }
                                        } : nil
                                    )
                                    .help(
                                        !appState.isWritable
                                            ? TroveL10n.t("inspector.s2.batch.tag_filter_tip", fallback: "点按按此标签筛选")
                                            : (isPartial
                                                ? TroveL10n.t("inspector.s2.batch.tag_partial_tip", fallback: "点按补全给全部选中项，点 × 从全部选中项移除")
                                                : TroveL10n.t("inspector.s2.batch.tag_full_tip", fallback: "点按按此标签筛选，点 × 批量移除"))
                                    )
                                }
                            }
                        }
                    } else {
                        Text(TroveL10n.t("inspector.s2.batch.no_tags", fallback: "所选素材暂无标签"))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }

                    InspectorTagAutocompleteInput(
                        appState: appState,
                        text: $inspector.newTagText,
                        excludingTags: Set(commonTags),
                        placeholder: TroveL10n.t("inspector.s2.batch.add_tags_placeholder", fallback: "批量添加标签（回车确认）…"),
                        isDisabled: !appState.isWritable,
                        helpText: appState.isWritable
                            ? TroveL10n.t("inspector.s2.batch.add_tags_help", fallback: "输入标签后按回车批量添加（支持自动补全）")
                            : roReason
                    ) { tagsToAdd in
                        commitTags(tagsToAdd)
                    }

                    if !commonFolders.isEmpty {
                        VStack(alignment: .leading, spacing: 5) {
                            Text(TroveL10n.f("inspector.s2.batch.common_folders", fallback: "共同文件夹 (%lld)", commonFolders.count))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            FlowLayout(spacing: 5, lineSpacing: 5) {
                                ForEach(commonFolders, id: \.self) { fid in
                                    let folderObj = appState.summary.folderById[fid]
                                    let fname = folderObj?.name ?? fid
                                    let isReadOnlyPhysicalFolder = appState.isInPlaceLibrary && (folderObj?.isPhysicalFS == true)
                                    let canRemoveFromFolder = appState.isWritable && !isReadOnlyPhysicalFolder
                                    InspectorTokenPill(
                                        title: fname,
                                        systemImage: isReadOnlyPhysicalFolder ? "folder" : "folder.fill",
                                        onTap: {
                                            closeLightboxIfOpenForNavigation()
                                            appState.setScope(.folder(fid))
                                        },
                                        onRemove: canRemoveFromFolder ? {
                                            Task { @MainActor in
                                                _ = await appState.batchRemoveFromFolders([fid])
                                            }
                                        } : nil
                                    )
                                }
                            }
                        }
                        .padding(.top, 2)
                    }

                    if !appState.writableFolders.isEmpty {
                        let pickerShape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)
                        FolderPickerMenu(
                            folders: appState.writableFolders,
                            checkedFolderIds: Set(commonFolders),
                            isDisabled: !appState.isWritable
                        ) { f in
                            appState.addSelectedToFolder(folderId: f.id)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "folder.badge.plus")
                                    .font(.system(size: 11.5, weight: .medium))
                                Text(appState.isInPlaceLibrary
                                    ? TroveL10n.t("inspector.s2.batch.archive_virtual", fallback: "归档到虚拟合集…")
                                    : TroveL10n.t("inspector.s2.batch.archive_folder", fallback: "归档到文件夹…"))
                                    .font(.system(size: 11.5, weight: .medium))
                                    .lineLimit(1)
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(.tertiary)
                            }
                            .foregroundStyle(.primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity)
                            .background(
                                isBatchFolderHovered ? TroveGlassTokens.controlSurfaceHoverFill : TroveGlassTokens.controlSurfaceFill,
                                in: pickerShape
                            )
                            .contentShape(pickerShape)
                        }
                        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                        .troveNoFocusRing()
                        .opacity(appState.isWritable ? 1.0 : 0.48)
                        .onHover { isBatchFolderHovered = $0 }
                        .troveMotion(TroveMotion.hover, value: isBatchFolderHovered, enabled: animationsEnabled)
                        .help(appState.isWritable ? TroveL10n.t("inspector.s2.batch.archive_tip", fallback: "批量归档所选素材") : roReason)
                    }
                }
            }

            TroveGlassDivider()

            // Batch Annotation
            InspectorDisclosureSection(TroveL10n.t("inspector.s2.batch_note.section", fallback: "批量注释"), animationsEnabled: animationsEnabled) {
                TroveGlassSegmentedControl(
                    options: BatchAnnotationMode.allCases,
                    selection: $batchAnnotationMode,
                    title: { $0.label },
                    compact: true,
                    darkStage: false,
                    equalWidth: false,
                    animationsEnabled: animationsEnabled
                )
                .fixedSize()
            } content: {
                VStack(alignment: .leading, spacing: 8) {
                    TroveGlassTextField(
                        placeholder: isAppendMode
                            ? TroveL10n.t("inspector.s2.batch_note.append_placeholder", fallback: "输入要追加到末尾的注释…")
                            : TroveL10n.t("inspector.s2.batch_note.overwrite_placeholder", fallback: "输入要批量覆盖所选素材的注释…"),
                        text: $batchAnnotationDraft,
                        axis: .vertical,
                        lineLimit: 2...4,
                        font: .caption,
                        isDisabled: !appState.isWritable,
                        paddingH: 8,
                        paddingV: 6,
                        accessibilityLabelText: TroveL10n.t("inspector.s2.batch_note.a11y", fallback: "批量注释输入")
                    )
                    .help(appState.isWritable
                        ? (isAppendMode
                            ? TroveL10n.t("inspector.s2.batch_note.append_tip", fallback: "将新注释安全追加到每项现有注释末尾")
                            : TroveL10n.t("inspector.s2.batch_note.overwrite_tip", fallback: "覆盖全部选中项的原有注释"))
                        : roReason)

                    HStack(spacing: 8) {
                        Button(TroveL10n.t("inspector.s2.batch_note.clear_btn", fallback: "清空注释…")) {
                            confirmAndClearBatchAnnotations(count: metrics.count)
                        }
                        .buttonStyle(.plain)
                        .troveNoFocusRing()
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.red.opacity(appState.isWritable ? 0.88 : 0.40))
                        .disabled(!appState.isWritable)

                        Spacer()

                        TroveGlassPillButton(
                            title: isAppendMode
                                ? TroveL10n.t("inspector.s2.batch_note.append_btn", fallback: "追加注释")
                                : TroveL10n.t("inspector.s2.batch_note.overwrite_btn", fallback: "覆盖注释"),
                            style: .accent,
                            isDisabled: !appState.isWritable || batchAnnotationDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            compact: true
                        ) {
                            let text = batchAnnotationDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty else { return }
                            if isAppendMode {
                                applyBatchAppendAnnotation(text)
                            } else {
                                Task { @MainActor in
                                    _ = await appState.batchUpdateAnnotation(text)
                                }
                            }
                        }
                    }
                }
            }

            TroveGlassDivider()

            // Batch Actions
            InspectorDisclosureSection(TroveL10n.t("inspector.s2.batch.actions_section", fallback: "操作"), animationsEnabled: animationsEnabled) {
                VStack(alignment: .leading, spacing: 8) {
                    LazyVGrid(
                        columns: [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)],
                        spacing: 6
                    ) {
                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.batch.act.rename", fallback: "批量重命名…"),
                            systemImage: "pencil.and.list.clipboard",
                            style: .subtle,
                            isDisabled: !appState.isWritable,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.openBatchSheet(.batchRename)
                        }
                        .help(appState.isWritable ? TroveL10n.t("inspector.s2.batch.act.rename_tip", fallback: "前后缀、正则替换与序号模板批量重命名") : roReason)

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.batch.act.export", fallback: "导出…"),
                            systemImage: "square.and.arrow.up",
                            style: .subtle,
                            isDisabled: appState.isInPlaceOfflineReadOnly,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.openExportSheet()
                        }
                        .help(appState.isInPlaceOfflineReadOnly ? roReason : TroveL10n.t("inspector.s2.batch.act.export_tip", fallback: "导出或转码缩放所选素材 (⇧⌘E)"))

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.batch.act.stack", fallback: "成叠"),
                            systemImage: "square.stack.3d.up",
                            style: .subtle,
                            isDisabled: !appState.isWritable,
                            fillWidth: true,
                            compact: true
                        ) {
                            guard appState.isWritable else { return }
                            appState.createStackFromSelection()
                        }
                        .help(appState.isWritable ? TroveL10n.t("inspector.s2.batch.act.stack_tip", fallback: "合并为叠放组 (⌘G)") : roReason)

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.batch.act.compare", fallback: "对比"),
                            systemImage: "rectangle.split.2x1",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.openCompare()
                        }
                        .help("\(TroveL10n.termCompare) (C)")

                        TroveGlassPillButton(
                            title: TroveL10n.termSurvey,
                            systemImage: "square.grid.3x2",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.openSurvey()
                        }
                        .help("\(TroveL10n.termSurvey) (N)")

                        TroveGlassPillButton(
                            title: TroveL10n.t("inspector.s2.batch.act.shelf", fallback: "暂存"),
                            systemImage: "tray",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.toggleShelfForSelection()
                        }
                        .help(TroveL10n.t("inspector.s2.batch.act.shelf_tip", fallback: "加入暂存架 (B)"))

                        TroveGlassPillButton(
                            title: TroveL10n.termMoodboard,
                            systemImage: "rectangle.3.group",
                            style: .subtle,
                            isDisabled: !appState.isWritable,
                            fillWidth: true,
                            compact: true
                        ) {
                            guard appState.isWritable else { return }
                            _ = appState.addSelectedToMoodboard(boardId: appState.activeMoodboardId)
                        }
                        .help(appState.isWritable ? TroveL10n.t("inspector.s2.batch.act.moodboard_tip", fallback: "加入当前情绪板") : roReason)

                        TroveGlassPillButton(
                            title: TroveL10n.termQuickLook,
                            systemImage: "eye",
                            style: .subtle,
                            fillWidth: true,
                            compact: true
                        ) {
                            appState.toggleQuickLook()
                        }
                        .help("\(TroveL10n.termQuickLook) (⌥Space / ⌘Y)")

                        if appState.scope == .trash {
                            TroveGlassPillButton(
                                title: appState.isInPlaceLibrary
                                    ? TroveL10n.t("inspector.s2.action.unhide", fallback: "取消隐藏")
                                    : TroveL10n.t("inspector.s2.batch.act.restore_all", fallback: "全部还原"),
                                systemImage: "arrow.uturn.backward",
                                style: .subtle,
                                isDisabled: !appState.isWritable,
                                fillWidth: true,
                                compact: true
                            ) {
                                appState.restoreSelectedFromTrash()
                            }
                            .help(appState.isWritable ? appState.restoreFromTrashActionTitle : roReason)
                        } else {
                            TroveGlassPillButton(
                                title: appState.isInPlaceLibrary
                                    ? TroveL10n.t("inspector.s2.batch.act.hide_remove", fallback: "隐藏/移除")
                                    : TroveL10n.t("inspector.s2.action.move_to_trash", fallback: "移到废纸篓"),
                                systemImage: appState.isInPlaceLibrary ? "eye.slash" : "trash",
                                style: .destructive,
                                isDisabled: !appState.isWritable,
                                fillWidth: true,
                                compact: true
                            ) {
                                appState.moveSelectedToTrash()
                            }
                            .help(appState.isWritable ? "\(appState.moveToTrashActionTitle) (⌘⌫)" : roReason)
                        }
                    }

                    HStack {
                        Spacer()
                        TroveGlassPillButton(title: TroveL10n.t("inspector.s2.batch.act.deselect", fallback: "取消选择"), style: .subtle, compact: true) {
                            appState.clearSelection()
                        }
                    }
                    .padding(.top, 2)
                }
            }
        }
    }

    private func confirmAndClearBatchAnnotations(count: Int) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = TroveL10n.f("inspector.s2.batch_note.clear_alert.title", fallback: "确认清空已选 %lld 项素材的全部注释？", count)
        alert.informativeText = TroveL10n.f("inspector.s2.batch_note.clear_alert.message", fallback: "此操作将移除这 %lld 项现有的注释文本（可用 ⌘Z 撤销）。", count)
        alert.addButton(withTitle: TroveL10n.t("inspector.s2.batch_note.clear_alert.confirm", fallback: "确认清空"))
        alert.addButton(withTitle: TroveL10n.t("inspector.s2.common.cancel", fallback: "取消"))
        if alert.runModal() == .alertFirstButtonReturn {
            batchAnnotationDraft = ""
            Task { @MainActor in
                _ = await appState.batchUpdateAnnotation("")
            }
        }
    }

    private func applyBatchAppendAnnotation(_ appendix: String) {
        guard let lib = appState.libHandle else { return }
        let ordered = appState.orderedSelectedIndices()
        guard !ordered.isEmpty else { return }
        Task { @MainActor in
            let prepared: (groups: [(text: String, ids: [String])], totalUpdated: Int) = await Task.detached(priority: .userInitiated) {
                // Group identical target annotation texts off-main so empty-note items batch into a single write without hitching the UI.
                var buckets: [String: [String]] = [:]
                var bucketOrder: [String] = []
                var totalUpdated = 0
                for idx in ordered {
                    guard let detail = lib.itemDetailDict(itemIdx: idx),
                          let iid = detail["id"] as? String, !iid.isEmpty else { continue }
                    let existing = ((detail["annotation"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let merged = existing.isEmpty ? appendix : "\(existing)\n\(appendix)"
                    if buckets[merged] == nil { bucketOrder.append(merged) }
                    buckets[merged, default: []].append(iid)
                    totalUpdated += 1
                }
                let groups: [(text: String, ids: [String])] = bucketOrder.compactMap { txt in
                    guard let ids = buckets[txt], !ids.isEmpty else { return nil }
                    return (txt, ids)
                }
                return (groups, totalUpdated)
            }.value

            guard appState.libHandle === lib, prepared.totalUpdated > 0 else { return }
            let groups = prepared.groups
            let totalUpdated = prepared.totalUpdated
            let outcome = await appState.runSerializedWriteAsync(
                refreshQuery: true,
                operation: { handle, jdir in
                    var lastRes: [String: Any]? = nil
                    for g in groups {
                        let res = handle.updateItems(ids: g.ids, spec: ["annotation": g.text], journalDir: jdir)
                        lastRes = res
                        if (res?["status"] as? String) != "success" {
                            return res
                        }
                    }
                    return lastRes
                }
            )
            if outcome?.ok == true {
                batchAnnotationDraft = ""
                appState.showToast(TroveL10n.f("inspector.s2.batch_note.appended_toast", fallback: "已为 %lld 项素材追加注释", totalUpdated), undoable: true)
            } else {
                appState.showToast(outcome?.errorMessage ?? TroveL10n.t("inspector.s2.batch_note.append_failed_toast", fallback: "追加注释失败"), severity: .warning)
            }
        }
    }
}

// MARK: - Inspector Hero Action Pill & Clickable Info Row

private struct InspectorHeroActionPill: View, Equatable {
    let itemIdx: UInt32
    let title: String
    let systemImage: String
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.itemIdx == rhs.itemIdx
            && lhs.title == rhs.title
            && lhs.systemImage == rhs.systemImage
    }

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6.5, style: .continuous)
        Button(action: action) {
            HStack(spacing: 3.5) {
                Image(systemName: systemImage)
                    .font(.system(size: 10, weight: .medium))
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 5)
            .frame(maxWidth: .infinity)
            .frame(height: 24)
            .background(
                isHovered ? TroveGlassTokens.controlSurfaceHoverFill : TroveGlassTokens.controlSurfaceFill,
                in: shape
            )
            .contentShape(shape)
        }
        .buttonStyle(TroveRestrainedPressButtonStyle())
        .troveNoFocusRing()
        .onHover { isHovered = $0 }
        .troveMotion(TroveMotion.hover, value: isHovered)
    }
}

private struct InspectorClickableInfoRow: View, Equatable {
    let label: String
    let value: String
    var systemImage: String = "line.3.horizontal.decrease.circle"
    var monospaced: Bool = false
    let tooltip: String
    var animationsEnabled: Bool = true
    var actionKey: String = ""
    let action: () -> Void

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.label == rhs.label
            && lhs.value == rhs.value
            && lhs.systemImage == rhs.systemImage
            && lhs.monospaced == rhs.monospaced
            && lhs.tooltip == rhs.tooltip
            && lhs.animationsEnabled == rhs.animationsEnabled
            && lhs.actionKey == rhs.actionKey
    }

    @ViewState private var isHovered: Bool = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .frame(width: 58, alignment: .leading)
            Spacer(minLength: 4)
            Button(action: action) {
                HStack(spacing: 4) {
                    Text(value)
                        .font(monospaced ? .caption.monospacedDigit() : .caption)
                        .foregroundStyle(Color.accentColor)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                    Image(systemName: systemImage)
                        .font(.system(size: 10))
                        .foregroundStyle(Color.accentColor.opacity(isHovered ? 1.0 : 0.78))
                }
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(isHovered ? TroveGlassTokens.rowHoverFill : Color.clear, in: shape)
                .contentShape(shape)
            }
            .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
            .troveNoFocusRing()
            .onHover { isHovered = $0 }
            .troveMotion(TroveMotion.hover, value: isHovered, enabled: animationsEnabled)
            .help(tooltip)
            .accessibilityLabel("\(label) \(value)")
            .accessibilityHint(tooltip)
        }
        .padding(.vertical, 1)
    }
}

private struct ExpandedPromptWrapper: Identifiable {
    let id = UUID()
    let meta: ItemAIMetaInfo
}

private struct AIGCFullPromptSheet: View {
    let aiMeta: ItemAIMetaInfo
    @ObservedObject var appState: AppState
    let onClose: () -> Void

    @ViewState private var hoveredTokenIdx: Int? = nil

    private var promptTokens: [String] {
        aiMeta.prompt
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label(TroveL10n.t("inspector.s2.aigc_sheet.title", fallback: "AI 生成配方全文"), systemImage: "wand.and.stars")
                    .font(.headline)
                Spacer()
                if let gen = aiMeta.generator {
                    Text(gen)
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(TroveGlassTokens.rowSelectedFill, in: Capsule())
                }
                TroveGlassPillButton(title: TroveL10n.t("inspector.s2.common.done", fallback: "完成"), style: .subtle, compact: true, action: onClose)
                    .keyboardShortcut(.cancelAction)
            }

            TroveGlassDivider()

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if !aiMeta.prompt.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(TroveL10n.t("inspector.s2.aigc_sheet.positive_prompt", fallback: "Positive Prompt（点按词元单条复制）"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                TroveGlassPillButton(title: TroveL10n.t("inspector.s2.aigc_sheet.copy_full_prompt", fallback: "复制完整 Prompt"), systemImage: "doc.on.doc", style: .subtle, compact: true) {
                                    TrovePasteboard.copy(aiMeta.prompt)
                                    appState.showToast(TroveL10n.t("inspector.s2.aigc_sheet.copied_full_prompt", fallback: "已复制完整 Prompt"))
                                }
                            }

                            Text(aiMeta.prompt)
                                .font(.callout)
                                .textSelection(.enabled)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)

                            if promptTokens.count > 1 {
                                FlowLayout(spacing: 5, lineSpacing: 5) {
                                    ForEach(Array(promptTokens.prefix(60).enumerated()), id: \.offset) { idx, tok in
                                        let isWeighted = tok.contains(":") || tok.hasPrefix("(")
                                        let isHov = hoveredTokenIdx == idx
                                        Button {
                                            TrovePasteboard.copy(tok)
                                            appState.showToast(TroveL10n.f("inspector.s2.aigc_sheet.copied_token", fallback: "已复制词元：%@", tok))
                                        } label: {
                                            Text(tok)
                                                .font(.caption2)
                                                .foregroundStyle(isWeighted ? Color.accentColor : Color.primary)
                                                .padding(.horizontal, 7.5)
                                                .padding(.vertical, 3)
                                                .background(
                                                    isWeighted
                                                        ? Color.accentColor.opacity(isHov ? 0.22 : 0.14)
                                                        : (isHov ? TroveGlassTokens.recessedWellHoverFill : TroveGlassTokens.recessedWellFill),
                                                    in: Capsule()
                                                )
                                        }
                                        .buttonStyle(TroveRestrainedPressButtonStyle(enableScale: false))
                                        .troveNoFocusRing()
                                        .onHover { hovering in
                                            hoveredTokenIdx = hovering ? idx : (hoveredTokenIdx == idx ? nil : hoveredTokenIdx)
                                        }
                                    }
                                }
                                .troveMotion(TroveMotion.hover, value: hoveredTokenIdx)
                            }
                        }
                    }

                    if !aiMeta.negativePrompt.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("Negative Prompt")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                TroveGlassPillButton(title: TroveL10n.t("inspector.s2.common.copy", fallback: "复制"), systemImage: "doc.on.doc", style: .subtle, compact: true) {
                                    TrovePasteboard.copy(aiMeta.negativePrompt)
                                    appState.showToast(TroveL10n.t("inspector.s2.ai.copied_neg_prompt", fallback: "已复制 Negative Prompt"))
                                }
                            }
                            Text(aiMeta.negativePrompt)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                        }
                    }

                    if let raw = aiMeta.rawParamsText, !raw.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(TroveL10n.t("inspector.s2.aigc_sheet.raw_params", fallback: "原始生成参数"))
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                TroveGlassPillButton(title: TroveL10n.t("inspector.s2.aigc_sheet.copy_raw", fallback: "复制原文"), systemImage: "doc.on.doc", style: .subtle, compact: true) {
                                    TrovePasteboard.copy(raw)
                                    appState.showToast(TroveL10n.t("inspector.s2.aigc_sheet.copied_raw", fallback: "已复制原始生成参数"))
                                }
                            }
                            Text(raw)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                        }
                    }
                }
            }
        }
        .padding(18)
        .frame(width: 620, height: 520)
    }
}

// MARK: - Tag Autocomplete Dropdown Input (Single & Batch Inspector, Borderless Liquid Glass)

private struct InspectorTagAutocompleteInput: View {
    @ObservedObject var appState: AppState
    @Binding var text: String
    let excludingTags: Set<String>
    let placeholder: String
    let isDisabled: Bool
    let helpText: String
    let onCommitTags: ([String]) -> Void

    @FocusState private var isFocused: Bool
    @ViewState private var isHovered: Bool = false
    @ViewState private var highlightedIndex: Int = -1
    @ViewState private var dismissedForText: String? = nil

    private var activeToken: String {
        let separators = CharacterSet(charactersIn: ",，\n")
        if let range = text.rangeOfCharacter(from: separators, options: .backwards) {
            return String(text[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var precedingTags: [String] {
        let separators = CharacterSet(charactersIn: ",，\n")
        guard let range = text.rangeOfCharacter(from: separators, options: .backwards) else {
            return []
        }
        return TroveFormat.parseTags(String(text[..<range.lowerBound]))
    }

    private var suggestions: [TagCount] {
        guard isFocused, !isDisabled, dismissedForText != text else { return [] }
        let q = activeToken
        guard !q.isEmpty else { return [] }
        let combinedExclude = excludingTags.union(precedingTags)
        return appState.tagAutocompleteSuggestions(for: q, excluding: combinedExclude, limit: 8)
    }

    var body: some View {
        let currentSuggestions = suggestions
        let showDropdown = !currentSuggestions.isEmpty
        let inputShape = RoundedRectangle(cornerRadius: TroveGlassTokens.controlRadius, style: .continuous)

        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                Image(systemName: "number")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isFocused ? Color.accentColor : Color.secondary.opacity(0.75))
                    .frame(width: 12)

                TextField(placeholder, text: $text)
                    .textFieldStyle(.plain)
                    .font(.caption)
                    .focused($isFocused)
                    .disabled(isDisabled)
                    .troveNoFocusRing()
                    .troveOnChange(of: text) { _, _ in
                        dismissedForText = nil
                        highlightedIndex = -1
                    }
                    .troveOnChange(of: isFocused) { _, focused in
                        if !focused {
                            highlightedIndex = -1
                        }
                    }
                    .troveOnKeyPress(.downArrow) {
                        guard showDropdown else { return .ignored }
                        if highlightedIndex < currentSuggestions.count - 1 {
                            highlightedIndex += 1
                        } else {
                            highlightedIndex = 0
                        }
                        return .handled
                    }
                    .troveOnKeyPress(.upArrow) {
                        guard showDropdown else { return .ignored }
                        if highlightedIndex > 0 {
                            highlightedIndex -= 1
                        } else {
                            highlightedIndex = currentSuggestions.count - 1
                        }
                        return .handled
                    }
                    .troveOnKeyPress(.escape) {
                        guard showDropdown else { return .ignored }
                        dismissedForText = text
                        highlightedIndex = -1
                        return .handled
                    }
                    .onSubmit {
                        if showDropdown, highlightedIndex >= 0, highlightedIndex < currentSuggestions.count {
                            selectSuggestion(currentSuggestions[highlightedIndex].name)
                        } else {
                            let parsed = TroveFormat.parseTags(text)
                            if !parsed.isEmpty {
                                onCommitTags(parsed)
                                highlightedIndex = -1
                            }
                        }
                    }

                // Fixed 16x16 clear slot avoids horizontal jitter while typing.
                ZStack {
                    if !text.isEmpty && !isDisabled {
                        Button {
                            text = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(.tertiary)
                                .frame(width: 16, height: 16)
                                .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .troveNoFocusRing()
                        .accessibilityLabel(TroveL10n.t("inspector.s2.tags.clear_input_a11y", fallback: "清空标签输入"))
                    }
                }
                .frame(width: 16, height: 16)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                isFocused
                    ? TroveGlassTokens.inputWellFocusedFill
                    : (isHovered ? TroveGlassTokens.recessedWellHoverFill : TroveGlassTokens.inputWellFill),
                in: inputShape
            )
            .troveFocusHairline(
                isFocused: isFocused,
                cornerRadius: TroveGlassTokens.controlRadius
            )
            .opacity(isDisabled ? 0.55 : 1.0)
            .onHover { isHovered = $0 }
            .troveMotion(TroveMotion.hover, value: isFocused, enabled: appState.displayOptions.enableAnimations)
            .troveMotion(TroveMotion.hover, value: isHovered, enabled: appState.displayOptions.enableAnimations)
            .help(helpText)

            if showDropdown {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(currentSuggestions.enumerated()), id: \.element.id) { idx, tag in
                        let isHighlighted = idx == highlightedIndex
                        Button {
                            selectSuggestion(tag.name)
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "number")
                                    .font(.system(size: 10))
                                    .foregroundStyle(isHighlighted ? Color.accentColor : Color.secondary)
                                Text(tag.name)
                                    .font(.caption)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Spacer(minLength: 4)
                                Text("\(tag.count)")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                isHighlighted ? TroveGlassTokens.rowSelectedFill : Color.clear,
                                in: RoundedRectangle(cornerRadius: TroveGlassTokens.chipRadius, style: .continuous)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .troveNoFocusRing()
                        .onHover { hovering in
                            if hovering {
                                highlightedIndex = idx
                            }
                        }
                    }
                }
                .padding(4)
                .troveGlassRoundedRect(cornerRadius: TroveGlassTokens.cardRadius, interactive: false)
                .troveMotion(TroveMotion.hover, value: highlightedIndex, enabled: appState.displayOptions.enableAnimations)
            }
        }
    }

    private func selectSuggestion(_ tagName: String) {
        var all = precedingTags
        if !all.contains(where: { $0.lowercased() == tagName.lowercased() }) {
            all.append(tagName)
        }
        onCommitTags(all)
        highlightedIndex = -1
        dismissedForText = nil
    }
}

// MARK: - Smart Culling & Local VLM Structured Understanding Card (v0.8.0)

private struct InspectorSmartCullingAndVLMCard: View {
    @ObservedObject var appState: AppState
    @ObservedObject var smartCulling: SmartCullingEngine
    @ObservedObject var localVLM: LocalVLMHub
    let itemIdx: UInt32
    let itemId: String
    let aiAllowed: Bool

    @ViewState private var isRunningSingleCulling: Bool = false
    @ViewState private var isRunningSingleVLM: Bool = false

    var body: some View {
        let metrics = smartCulling.metrics(for: itemId)
        let isBest = smartCulling.isBestShot(itemId)
        let vlmRec = localVLM.record(for: itemId)

        InspectorDisclosureSection(TroveL10n.t("inspector.s2.culling.section", fallback: "AI 审片与画面理解"), animationsEnabled: appState.displayOptions.enableAnimations) {
            VStack(alignment: .leading, spacing: 12) {
                // 1. Smart Culling (0 MB Apple Vision Aesthetics + Sharpness + Blink + Best Shot)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Label(TroveL10n.t("inspector.s2.culling.quality_label", fallback: "AI 审片质量"), systemImage: "wand.and.stars")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        if isBest {
                            Label("Best Shot", systemImage: "crown.fill")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.yellow)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.yellow.opacity(0.16), in: Capsule())
                        }
                    }

                    if let m = metrics {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(TroveL10n.t("inspector.s2.culling.aesthetics", fallback: "美学评分"))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                Text("\(Int((m.aestheticNormalized * 100).rounded()))%")
                                    .font(.callout.monospacedDigit().weight(.semibold))
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(TroveL10n.t("inspector.s2.culling.sharpness", fallback: "清晰度"))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                Text("\(Int((m.sharpnessScore * 100).rounded()))%")
                                    .font(.callout.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(m.isBlurry ? .orange : .primary)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(TroveL10n.t("inspector.s2.culling.composite", fallback: "综合"))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                                Text("\(Int((m.compositeScore * 100).rounded()))")
                                    .font(.callout.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(Color.accentColor)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(8)
                        .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)

                        if !m.alertBadges.isEmpty {
                            FlowLayout(spacing: 5, lineSpacing: 4) {
                                ForEach(m.alertBadges, id: \.self) { badge in
                                    let displayBadge: String = {
                                        switch badge {
                                        case "闭眼":
                                            return TroveL10n.t("inspector.s2.culling.badge_eyes_closed", fallback: "闭眼")
                                        case "模糊":
                                            return TroveL10n.t("inspector.s2.culling.badge_blurry", fallback: "模糊")
                                        case "截图/实用图":
                                            return TroveL10n.t("inspector.s2.culling.badge_utility", fallback: "截图/实用图")
                                        default:
                                            return badge
                                        }
                                    }()
                                    Label(displayBadge, systemImage: badge == "闭眼" ? "eye.slash" : (badge == "模糊" ? "aqi.medium" : "rectangle.dashed"))
                                        .font(.caption2.weight(.medium))
                                        .foregroundStyle(.orange)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(Color.orange.opacity(0.14), in: Capsule())
                                }
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            Text(TroveL10n.t("inspector.s2.culling.not_analyzed", fallback: "尚未分析美学与清晰度"))
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                            Spacer(minLength: 4)
                            if isRunningSingleCulling {
                                ProgressView()
                                    .controlSize(.mini)
                                    .frame(width: 44, height: 22)
                            } else {
                                TroveGlassPillButton(
                                    title: TroveL10n.t("inspector.s2.culling.evaluate_btn", fallback: "评估"),
                                    style: .subtle,
                                    isDisabled: !aiAllowed || isRunningSingleCulling,
                                    compact: true
                                ) {
                                    guard !isRunningSingleCulling else { return }
                                    isRunningSingleCulling = true
                                    Task { @MainActor in
                                        _ = await smartCulling.analyzeSingleItem(itemIdx: itemIdx, appState: appState)
                                        isRunningSingleCulling = false
                                    }
                                }
                            }
                        }
                    }
                }

                // 2. Local VLM Structured Understanding (Caption / Style / Lighting / Mood / Shadow Tags)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Label(TroveL10n.t("inspector.s2.vlm.title", fallback: "Local VLM 摘要"), systemImage: "brain.head.profile")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if isRunningSingleVLM {
                            HStack(spacing: 4) {
                                ProgressView().controlSize(.mini)
                                Text(TroveL10n.t("inspector.s2.vlm.analyzing", fallback: "分析中…"))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                        } else {
                            TroveGlassPillButton(
                                title: vlmRec == nil
                                    ? TroveL10n.t("inspector.s2.vlm.analyze_btn", fallback: "VLM 分析")
                                    : TroveL10n.t("inspector.s2.vlm.reanalyze_btn", fallback: "重新分析"),
                                systemImage: "sparkles",
                                style: .subtle,
                                isDisabled: !aiAllowed || isRunningSingleVLM,
                                compact: true
                            ) {
                                guard !isRunningSingleVLM else { return }
                                isRunningSingleVLM = true
                                Task { @MainActor in
                                    defer { isRunningSingleVLM = false }
                                    do {
                                        _ = try await localVLM.enrichItem(itemIdx: itemIdx, appState: appState)
                                        appState.showToast(TroveL10n.t("inspector.s2.vlm.done_toast", fallback: "已完成 Local VLM 画面理解"))
                                    } catch {
                                        appState.showToast(
                                            TroveL10n.f("inspector.s2.vlm.failed_toast", fallback: "VLM 分析失败：%@", error.localizedDescription),
                                            severity: .warning
                                        )
                                    }
                                }
                            }
                            .help(aiAllowed
                                ? TroveL10n.f("inspector.s2.vlm.analyze_tip", fallback: "调用本机 %@ 生成画面描述、风格与光影摘要（零外传）", localVLM.backend.shortLabel)
                                : TroveL10n.t("inspector.s2.vlm.privacy_blocked_tip", fallback: "受文件夹隐私边界限制，已禁止 AI 分析"))
                        }
                    }

                    if let rec = vlmRec {
                        if !rec.caption.isEmpty {
                            Text(rec.caption)
                                .font(.caption)
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .fixedSize(horizontal: false, vertical: true)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .troveRecessedWell(cornerRadius: TroveGlassTokens.controlRadius)
                        }

                        let metaChips: [(String, String)] = [
                            (TroveL10n.t("inspector.s2.vlm.chip_style", fallback: "风格"), rec.style),
                            (TroveL10n.t("inspector.s2.vlm.chip_lighting", fallback: "光影"), rec.lighting),
                            (TroveL10n.t("inspector.s2.vlm.chip_mood", fallback: "氛围"), rec.mood),
                        ].filter { !$0.1.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

                        if !metaChips.isEmpty {
                            FlowLayout(spacing: 5, lineSpacing: 4) {
                                ForEach(metaChips, id: \.0) { label, val in
                                    Text(TroveL10n.f("inspector.s2.vlm.chip_kv", fallback: "%@：%@", label, val))
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2.5)
                                        .background(TroveGlassTokens.rowSelectedFill, in: Capsule())
                                }
                            }
                        }

                        if !rec.shadowTags.isEmpty {
                            FlowLayout(spacing: 5, lineSpacing: 4) {
                                ForEach(rec.shadowTags.prefix(10), id: \.self) { tag in
                                    Text("#\(tag)")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                        .padding(.horizontal, 6.5)
                                        .padding(.vertical, 2)
                                        .background(TroveGlassTokens.recessedWellFill, in: Capsule())
                                }
                            }
                        }
                    } else {
                        Text(TroveL10n.t("inspector.s2.vlm.empty_hint", fallback: "点按「VLM 分析」调用本机模型生成非侵入式画面描述与风格/光影标签。"))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }
}

