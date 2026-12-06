import CoreGraphics
import Foundation

extension AppState {
    // MARK: - v0.8.0 AI Subsystems (Zero-Invasion Accessors for Wave 2 & Views)

    var backgroundScheduler: TroveBackgroundScheduler { TroveBackgroundScheduler.shared }
    var smartCulling: SmartCullingEngine { SmartCullingEngine.shared }
    var localVLM: LocalVLMHub { LocalVLMHub.shared }
    var visualRecipe: VisualRecipeSessionStore { VisualRecipeSessionStore.store(for: self) }

    var isSemanticInputActive: Bool {
        searchMode == .semantic
            || searchText.trimmingCharacters(in: .whitespaces).hasPrefix("~")
            || semanticReferenceItemIdx != nil
    }

    var isSemanticOrSimilarityActive: Bool {
        isSemanticInputActive || activeSimilarityBanner != nil
    }

    var effectiveSemanticQueryText: String {
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("~") {
            return String(trimmed.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return trimmed
    }

    func toggleSearchMode() {
        if searchMode == .semantic {
            exitSemanticSearch()
        } else {
            searchMode = .semantic
            if scope == .people || scope == .moodboards {
                setScope(.all)
            }
            let cleaned = effectiveSemanticQueryText
            if !cleaned.isEmpty || semanticReferenceItemIdx != nil {
                runSemanticSearch()
            }
        }
    }

    func triggerSemanticSearch(
        query: String,
        negative: String? = nil,
        referenceIdx: UInt32? = nil
    ) {
        searchMode = .semantic
        searchText = query
        if let negative {
            semanticNegativeQuery = negative
        }
        semanticReferenceItemIdx = referenceIdx
        if scope == .people || scope == .moodboards {
            setScope(.all)
        }
        runSemanticSearch()
    }

    func startImagePlusTextSemanticSearch(itemIdx: UInt32) {
        guard !isItemHiddenInLockedVault(itemIdx: itemIdx) else {
            showLockedVaultBlockedToast()
            return
        }
        guard isAIIndexingAllowed(itemIdx: itemIdx) else {
            showToast("该素材受隐私规则保护，未执行 AI 语义搜图", severity: .warning)
            return
        }
        searchMode = .semantic
        semanticReferenceItemIdx = itemIdx
        if scope == .people || scope == .moodboards {
            setScope(.all)
        }
        let name = libHandle?.itemBrief(itemIdx: itemIdx)?.name ?? "所选素材"
        showToast("已固定参考图「\(name)」，可输入文字进一步描述")
        runSemanticSearch()
    }

    func exitSemanticSearch() {
        semanticSearchTask?.cancel()
        semanticSearchTask = nil
        isSemanticSearching = false
        searchMode = .keyword
        semanticNegativeQuery = ""
        semanticReferenceItemIdx = nil
        semanticScoreById.removeAll()
        semanticEngine.lastMatchedTimestampById.removeAll()
        semanticStatusMessage = nil
        semanticLatencyMs = 0
        if searchText.trimmingCharacters(in: .whitespaces).hasPrefix("~") {
            searchText = ""
        }
        activeWhitelistIds = nil
        activeSimilarityBanner = nil
        restorePreSimilaritySortIfNeeded()
        runQueryAndLayout()
    }

    /// Returns the best matched video scene timestamp (seconds) from the latest semantic/keyframe search, if any.
    func semanticMatchedTimestamp(for itemId: String) -> Double? {
        semanticEngine.lastMatchedTimestampById[itemId]
    }

    func activateRelevanceSort() {
        videoShuffleSeed = nil
        watchSortOverride = nil
        if sortField != .relevance {
            preSimilaritySortField = sortField
            preSimilaritySortDirection = sortDirection
            sortField = .relevance
            sortDirection = .desc
        }
    }

    func restorePreSimilaritySortIfNeeded() {
        if sortField == .relevance {
            sortField = preSimilaritySortField ?? .btime
            sortDirection = preSimilaritySortDirection ?? .desc
        }
        preSimilaritySortField = nil
        preSimilaritySortDirection = nil
    }

    func onSearchTextChanged(_ newVal: String) {
        searchDebounceTask?.cancel()
        semanticSearchTask?.cancel()
        let trimmed = newVal.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("~") || searchMode == .semantic || semanticReferenceItemIdx != nil {
            let semQ = effectiveSemanticQueryText
            if semQ.isEmpty && semanticReferenceItemIdx == nil {
                activeWhitelistIds = nil
                semanticScoreById.removeAll()
                semanticEngine.lastMatchedTimestampById.removeAll()
                semanticStatusMessage = nil
                restorePreSimilaritySortIfNeeded()
                runQueryAndLayout()
                return
            }
            searchDebounceTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 210_000_000)
                guard !Task.isCancelled else { return }
                self?.runSemanticSearch()
            }
            return
        }
        if activeWhitelistIds != nil && activeSimilarityBanner == nil {
            activeWhitelistIds = nil
            restorePreSimilaritySortIfNeeded()
        }
        if trimmed.isEmpty {
            runQueryAndLayoutAsync()
            return
        }
        searchDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 110_000_000)
            guard !Task.isCancelled else { return }
            self?.runQueryAndLayoutAsync()
        }
    }

    /// Prepares the lightweight scope query spec on `@MainActor` (or returns `nil` when unscoped),
    /// allowing the heavy Rust FFI `runQueryV2` + `allItemIds` scan to execute off-MainActor.
    private func prepareScopeAllowedQuery(extraFilterTokens: [String] = []) -> PreparedScopeQuery? {
        guard let lib = libHandle else { return nil }
        let hasFontLensFilter = (lensState.resolvedLens == .fontTryoutWall && fontLensState.hasActiveFontFilters)
        let hasVideoLensFilter = (lensState.resolvedLens == .videoWall && videoLensState.isAnyFilterActive)
        let hiddenVaultIds = privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        if scope == .all
            && !filters.isActive
            && cloudFilterMode == .all
            && !hasFontLensFilter
            && !hasVideoLensFilter
            && extraFilterTokens.isEmpty
            && hiddenVaultIds.isEmpty
        {
            return nil
        }
        return prepareScopeQuery(
            baseQ: extraFilterTokens.joined(separator: " "),
            lib: lib,
            applyActiveWhitelist: false
        )
    }

    nonisolated private static func resolveScopeAllowedIds(
        prepared: PreparedScopeQuery,
        lib: TroveLibraryHandle
    ) -> Set<String> {
        guard let qh = lib.runQueryV2(
            q: prepared.fullQ,
            folder: prepared.folderArg,
            tag: prepared.tagArg,
            ext: prepared.extArg,
            sort: "btime_desc",
            idWhitelist: prepared.orderedWhitelist,
            conditionsJSON: prepared.condJSON,
            includeDeleted: prepared.deletedOnly,
            deletedOnly: prepared.deletedOnly,
            unfiled: prepared.unfiled,
            untagged: prepared.untagged,
            missing: prepared.missing
        ) else {
            // Fail-closed: never return `nil` (unrestricted) when a scoped/vault query fails.
            return Set<String>()
        }

        var out = Set<String>()
        out.reserveCapacity(qh.total)
        if qh.total <= 4096 {
            for p in 0..<qh.total {
                if Task.isCancelled { return Set<String>() }
                if let idx = qh.itemIdx(at: p), let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                    out.insert(iid)
                }
            }
        } else {
            let allIds = lib.allItemIds()
            for p in 0..<qh.total {
                if Task.isCancelled { return Set<String>() }
                if let idx = qh.itemIdx(at: p), Int(idx) < allIds.count {
                    let iid = allIds[Int(idx)]
                    if !iid.isEmpty { out.insert(iid) }
                }
            }
        }
        return out
    }

    /// Computes candidate IDs matching the active sidebar scope, structured filters, lens filters,
    /// cloud residency, triage, tag ontology expansion, and inline filter tokens so Rust `trove-vec`
    /// Scope-Aware pre-filtering enforces every active qualifier without losing recall in narrow scopes.
    func computeCurrentScopeAllowedIds(extraFilterTokens: [String] = []) -> Set<String>? {
        guard let lib = libHandle,
              let prepared = prepareScopeAllowedQuery(extraFilterTokens: extraFilterTokens)
        else { return nil }
        return Self.resolveScopeAllowedIds(prepared: prepared, lib: lib)
    }

    func runSemanticSearch() {
        semanticSearchTask?.cancel()
        guard let lib = libHandle else { return }
        let rawQuery = effectiveSemanticQueryText
        let split = Self.splitSemanticQueryAndFilterTokens(rawQuery)
        let query = split.freeText
        let filterTokens = split.filterTokens
        let neg = semanticNegativeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let refIdx = semanticReferenceItemIdx

        if query.isEmpty && refIdx == nil {
            activeWhitelistIds = nil
            semanticScoreById.removeAll()
            semanticEngine.lastMatchedTimestampById.removeAll()
            semanticStatusMessage = nil
            restorePreSimilaritySortIfNeeded()
            runQueryAndLayoutAsync()
            return
        }

        localVLM.ensureLoaded(for: libraryPath)
        let hasSemanticIndex = aiModels.isSemanticReady
            && (semanticEngine.indexedCount > 0 || semanticEngine.indexedVideoKeyframeCount > 0)
        let canFallbackToVLMSearch = !query.isEmpty && refIdx == nil && localVLM.enrichedCount > 0

        if !hasSemanticIndex && !canFallbackToVLMSearch {
            if !aiModels.isSemanticReady {
                semanticStatusMessage = "尚未安装语义搜索模型"
            } else {
                semanticStatusMessage = "当前资源库尚未建立语义索引"
            }
            activeWhitelistIds = nil
            semanticEngine.lastMatchedTimestampById.removeAll()
            runQueryAndLayoutAsync()
            return
        }

        isSemanticSearching = true
        semanticStatusMessage = nil
        let packId = aiModels.activeSemanticPackId
        let sens = semanticSensitivity
        let preparedScope = prepareScopeAllowedQuery(extraFilterTokens: filterTokens)
        let blockedFolders = restrictedAIFolderIds().union(
            privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        )
        let useRustRRF = semanticEngine.isRustVecIndexActive
        let hasVideoKeyframes = semanticEngine.indexedVideoKeyframeCount > 0

        semanticSearchTask = Task { [weak self] in
            guard let self else { return }
            let t0 = CFAbsoluteTimeGetCurrent()
            let precomputed: (allowed: Set<String>?, kwIds: [String]) = await Task.detached(priority: .userInitiated) {
                let allowed = preparedScope.map { Self.resolveScopeAllowedIds(prepared: $0, lib: lib) }
                guard !Task.isCancelled else { return (nil, []) }
                var keywordRankedIds: [String] = []
                if !query.isEmpty && refIdx == nil {
                    if let kwQ = lib.runQueryV2(
                        q: query,
                        sort: "btime_desc",
                        idWhitelist: allowed.map(Array.init)
                    ), kwQ.total > 0 {
                        let cap = min(kwQ.total, 250)
                        keywordRankedIds.reserveCapacity(cap)
                        for p in 0..<cap {
                            if Task.isCancelled { break }
                            if let idx = kwQ.itemIdx(at: p), let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                                keywordRankedIds.append(iid)
                            }
                        }
                    }
                }
                return (allowed, keywordRankedIds)
            }.value
            guard !Task.isCancelled, self.libHandle === lib else { return }
            let scopedAllowedIds = precomputed.allowed

            // Fold Local VLM captions, style, lighting, mood & shadowTags into lexical matches so VLM metadata is searchable.
            let vlmMatchedIds: [String] = (!query.isEmpty && refIdx == nil)
                ? Array(self.localVLM.matchingItemIds(forQuery: query, allowedIds: scopedAllowedIds).prefix(250))
                : []
            var kwSnap = precomputed.kwIds
            if !vlmMatchedIds.isEmpty {
                var seenKW = Set(kwSnap)
                for iid in vlmMatchedIds where seenKW.insert(iid).inserted {
                    kwSnap.append(iid)
                }
            }

            do {
                let hits: [SemanticHit]
                if hasSemanticIndex {
                    hits = try await self.semanticEngine.search(
                        query: query,
                        negativeQuery: neg,
                        referenceItemIdx: refIdx,
                        allowedIds: scopedAllowedIds,
                        lexicalRankedIds: (refIdx == nil && !kwSnap.isEmpty) ? kwSnap : nil,
                        lib: lib,
                        sensitivity: sens,
                        packId: packId,
                        restrictedFolderIds: blockedFolders
                    )
                } else {
                    hits = []
                }

                // Wire dedicated video keyframe search so indexed video scenes always surface with exact seek timestamps.
                let videoKFHits: [VideoKeyframeHit]
                if hasSemanticIndex && hasVideoKeyframes && !query.isEmpty && refIdx == nil {
                    videoKFHits = (try? await self.semanticEngine.searchVideoKeyframes(
                        query: query,
                        allowedIds: scopedAllowedIds,
                        limit: min(36, sens.maxResults),
                        packId: packId
                    )) ?? []
                } else {
                    videoKFHits = []
                }

                guard !Task.isCancelled, self.libHandle === lib else { return }
                let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
                self.isSemanticSearching = false
                self.semanticLatencyMs = ms

                var scores: [String: Float] = [:]
                var timestampsById: [String: Double] = [:]
                var ids: [String] = []

                if let rIdx = refIdx, isAIIndexingAllowed(itemIdx: rIdx), let refId = lib.itemId(itemIdx: rIdx) {
                    ids.append(refId)
                    scores[refId] = 1.0
                }

                // When Rust `trove-vec` is active, `hits` is already RRF-fused in Rust;
                // otherwise apply Swift `SemanticHybridFusion.fuseRRF` fallback (also handles pure VLM/lexical mode).
                if (!useRustRRF || !hasSemanticIndex) && !kwSnap.isEmpty && refIdx == nil {
                    let fused = SemanticHybridFusion.fuseRRF(
                        keywordRankedIds: kwSnap,
                        semanticHits: hits,
                        k: 60.0,
                        keywordWeight: 0.85,
                        semanticWeight: 1.15,
                        limit: sens.maxResults
                    )
                    ids.reserveCapacity(fused.count)
                    for item in fused where scores[item.id] == nil {
                        if let idx = itemIndex(forItemId: item.id), !isAIIndexingAllowed(itemIdx: idx) {
                            continue
                        }
                        ids.append(item.id)
                        scores[item.id] = item.semanticProbability ?? min(0.95, item.rrfScore * 32.0)
                        if let ts = item.matchedTimestampSeconds {
                            timestampsById[item.id] = ts
                        }
                    }
                } else {
                    ids.reserveCapacity(hits.count + 1)
                    for h in hits where scores[h.id] == nil {
                        if let idx = itemIndex(forItemId: h.id), !isAIIndexingAllowed(itemIdx: idx) {
                            continue
                        }
                        ids.append(h.id)
                        scores[h.id] = h.probability
                        if let ts = h.matchedTimestampSeconds {
                            timestampsById[h.id] = ts
                        }
                    }
                }

                // Merge top video keyframe hits and preserve best scene timestamps for Lightbox jump-to-scene.
                for vf in videoKFHits {
                    if let idx = itemIndex(forItemId: vf.itemId), !isAIIndexingAllowed(itemIdx: idx) {
                        continue
                    }
                    if timestampsById[vf.itemId] == nil {
                        timestampsById[vf.itemId] = vf.timestampSeconds
                    }
                    if scores[vf.itemId] == nil {
                        ids.append(vf.itemId)
                        scores[vf.itemId] = vf.probability
                    } else if let prev = scores[vf.itemId], vf.probability > prev {
                        scores[vf.itemId] = vf.probability
                    }
                }

                self.semanticEngine.lastMatchedTimestampById = timestampsById
                self.semanticScoreById = scores
                self.activeWhitelistIds = ids
                self.activateRelevanceSort()
                self.runQueryAndLayout()
            } catch {
                guard !Task.isCancelled, self.libHandle === lib else { return }
                self.isSemanticSearching = false
                self.semanticStatusMessage = error.localizedDescription
            }
        }
    }

    // MARK: - RoI Crop Search, Visual Radar & Video Keyframe Search (Wave 2 Entry Points)

    /// Executes a Region-of-Interest (RoI) visual semantic search from a cropped rectangle in the Lightbox.
    func searchByImageRegion(itemIdx: UInt32, normalizedRect: CGRect, query: String = "") {
        guard let lib = libHandle else { return }
        guard aiModels.isSemanticReady else {
            showToast("请先在智能中心安装语义搜图模型")
            openAIStudio(tab: .models)
            return
        }
        guard isAIIndexingAllowed(itemIdx: itemIdx) else {
            showToast("该素材受隐私规则保护，未执行局部区域检索")
            return
        }

        let name = lib.itemBrief(itemIdx: itemIdx)?.name ?? "所选素材"
        let preparedScope = prepareScopeAllowedQuery()
        let sens = semanticSensitivity
        let packId = aiModels.activeSemanticPackId
        showToast("正在检索「\(name)」局部区域相似画面…")

        semanticSearchTask?.cancel()
        isSemanticSearching = true
        semanticSearchTask = Task { [weak self] in
            guard let self else { return }
            let allowed: Set<String>? = await Task.detached(priority: .userInitiated) {
                preparedScope.map { Self.resolveScopeAllowedIds(prepared: $0, lib: lib) }
            }.value
            guard !Task.isCancelled, self.libHandle === lib else { return }
            do {
                let hits = try await self.semanticEngine.searchByRegion(
                    itemIdx: itemIdx,
                    normalizedRect: normalizedRect,
                    query: query,
                    allowedIds: allowed,
                    lib: lib,
                    sensitivity: sens,
                    packId: packId
                )
                guard !Task.isCancelled, self.libHandle === lib else { return }
                self.isSemanticSearching = false
                var ids: [String] = []
                var scores: [String: Float] = [:]
                for h in hits {
                    if let idx = self.itemIndex(forItemId: h.id), !self.isAIIndexingAllowed(itemIdx: idx) {
                        continue
                    }
                    ids.append(h.id)
                    scores[h.id] = h.probability
                }
                if ids.isEmpty {
                    self.showToast("未找到匹配该局部区域的相似素材")
                    return
                }
                self.semanticScoreById = scores
                self.activeWhitelistIds = ids
                self.activeSimilarityBanner = "局部区域相似「\(name)」（共 \(ids.count) 项）"
                self.activateRelevanceSort()
                self.runQueryAndLayout()
            } catch {
                guard !Task.isCancelled, self.libHandle === lib else { return }
                self.isSemanticSearching = false
                self.showToast("局部区域检索失败：\(error.localizedDescription)")
            }
        }
    }

    /// Executes Multi-Dimensional Visual Radar search fusing SigLIP 2 × FeaturePrint Rev 2 × OKLab.
    func findVisualRadarSimilar(itemIdx: UInt32, weights: VisualRadarWeights = .balanced) {
        guard let lib = libHandle else { return }
        guard isAIIndexingAllowed(itemIdx: itemIdx) else {
            showToast("该素材受隐私规则保护，未执行多维视觉雷达检索")
            return
        }
        let name = lib.itemBrief(itemIdx: itemIdx)?.name ?? "所选素材"
        let preparedScope = prepareScopeAllowedQuery()
        showToast("正在执行多维视觉雷达检索…")

        Task { [weak self] in
            guard let self else { return }
            let allowed: Set<String>? = await Task.detached(priority: .userInitiated) {
                preparedScope.map { Self.resolveScopeAllowedIds(prepared: $0, lib: lib) }
            }.value
            guard self.libHandle === lib else { return }
            let hits = await self.vision.findMultiDimensionalSimilar(
                itemIdx: itemIdx,
                appState: self,
                weights: weights,
                allowedIds: allowed,
                limit: 60
            )
            guard self.libHandle === lib else { return }
            let safeHits = hits.filter { h in
                if let idx = self.itemIndex(forItemId: h.id), !self.isAIIndexingAllowed(itemIdx: idx) {
                    return false
                }
                return true
            }
            guard !safeHits.isEmpty else {
                self.showToast("未找到更多多维视觉相似素材")
                return
            }
            let targetId = self.isAIIndexingAllowed(itemIdx: itemIdx) ? lib.itemId(itemIdx: itemIdx) : nil
            var scores: [String: Float] = [:]
            if let targetId { scores[targetId] = 1.0 }
            for h in safeHits { scores[h.id] = h.fusedScore }
            self.semanticScoreById = scores
            self.activeWhitelistIds = (targetId.map { [$0] } ?? []) + safeHits.map(\.id)
            let nw = weights.normalized
            self.activeSimilarityBanner = String(
                format: "视觉雷达「%@」（语义%d%%·构图%d%%·配色%d%% · 共 %d 项）",
                name,
                Int((nw.semantic * 100).rounded()),
                Int((nw.composition * 100).rounded()),
                Int((nw.color * 100).rounded()),
                safeHits.count
            )
            self.activateRelevanceSort()
            self.runQueryAndLayout()
        }
    }

    /// Searches indexed video keyframes and returns hits with exact `timestampSeconds`.
    func searchVideoKeyframes(query: String, limit: Int = 36) async -> [VideoKeyframeHit] {
        guard let lib = libHandle, aiModels.isSemanticReady else { return [] }
        let preparedScope = prepareScopeAllowedQuery()
        let allowed: Set<String>? = await Task.detached(priority: .userInitiated) {
            preparedScope.map { Self.resolveScopeAllowedIds(prepared: $0, lib: lib) }
        }.value
        guard libHandle === lib else { return [] }
        let rawHits = (try? await semanticEngine.searchVideoKeyframes(
            query: query,
            allowedIds: allowed,
            limit: limit,
            packId: aiModels.activeSemanticPackId
        )) ?? []
        return rawHits.filter { hit in
            if let idx = itemIndex(forItemId: hit.itemId), !isAIIndexingAllowed(itemIdx: idx) {
                return false
            }
            return true
        }
    }

    // MARK: - Positive/Negative Visual Recipe Search (`w₁·A + w₂·B - w₃·C`)

    /// Adds or updates a single asset reference in the per-window Visual Recipe builder.
    @discardableResult
    func addItemToVisualRecipe(itemIdx: UInt32, positive: Bool = true, defaultWeight: Float = 1.0) -> Bool {
        guard let lib = libHandle else { return false }
        guard !isItemHiddenInLockedVault(itemIdx: itemIdx) else {
            showLockedVaultBlockedToast()
            return false
        }
        guard isAIIndexingAllowed(itemIdx: itemIdx) else {
            showToast(
                TroveL10n.t("visual_recipe.toast.privacy_blocked", fallback: "该素材受隐私规则保护，未加入视觉配方"),
                severity: .warning
            )
            return false
        }
        guard let brief = lib.itemBrief(itemIdx: itemIdx), !brief.id.isEmpty else { return false }
        let signedWeight = positive ? abs(defaultWeight) : -abs(defaultWeight)
        let thumbPath = AICoreMLSupport.preferredLocalAssetPath(
            primary: lib.thumbPath(itemIdx: itemIdx),
            fallback: lib.originalPath(itemIdx: itemIdx),
            skipDataless: true
        )
        visualRecipe.upsertEntry(
            itemId: brief.id,
            itemIdx: itemIdx,
            displayName: brief.name.isEmpty ? brief.id : brief.name,
            thumbPath: thumbPath,
            weight: signedWeight
        )
        showToast(
            positive
                ? TroveL10n.f("visual_recipe.toast.added_pos", fallback: "已加入正向参考「%@」", brief.name)
                : TroveL10n.f("visual_recipe.toast.added_neg", fallback: "已加入负向排除「%@」", brief.name)
        )
        return true
    }

    /// Adds currently selected assets (up to 8) into the Visual Recipe builder as positive or negative terms.
    @discardableResult
    func addSelectedItemsToVisualRecipe(positive: Bool = true) -> Int {
        guard let lib = libHandle else { return 0 }
        let selected = orderedSelectedIndices()
        let targets = selected.isEmpty ? (primarySelectedIndex.map { [$0] } ?? []) : Array(selected.prefix(8))
        var added = 0
        for idx in targets {
            guard !isItemHiddenInLockedVault(itemIdx: idx),
                  isAIIndexingAllowed(itemIdx: idx),
                  let brief = lib.itemBrief(itemIdx: idx),
                  !brief.id.isEmpty
            else { continue }
            let thumbPath = AICoreMLSupport.preferredLocalAssetPath(
                primary: lib.thumbPath(itemIdx: idx),
                fallback: lib.originalPath(itemIdx: idx),
                skipDataless: true
            )
            visualRecipe.upsertEntry(
                itemId: brief.id,
                itemIdx: idx,
                displayName: brief.name.isEmpty ? brief.id : brief.name,
                thumbPath: thumbPath,
                weight: positive ? 1.0 : -0.8
            )
            added += 1
        }
        if added > 0 {
            showToast(
                positive
                    ? TroveL10n.f("visual_recipe.toast.added_batch_pos", fallback: "已将 %d 项加入视觉配方正向参考", added)
                    : TroveL10n.f("visual_recipe.toast.added_batch_neg", fallback: "已将 %d 项加入视觉配方负向排除", added)
            )
        }
        return added
    }

    /// Executes Positive/Negative Visual Recipe search (`w₁·A + w₂·B - w₃·C` + optional text overlay)
    /// directly via Rust `TroveVecIndexHandle.recipeSearch`.
    func runVisualRecipeSearch(
        terms: [VisualRecipeEntry]? = nil,
        textQuery: String? = nil,
        textWeight: Float? = nil,
        excludeInputs: Bool? = nil
    ) {
        guard let lib = libHandle else { return }
        guard aiModels.isSemanticReady else {
            showToast(TroveL10n.t("visual_recipe.toast.need_model", fallback: "请先在智能中心安装语义搜图模型"))
            openAIStudio(tab: .models)
            return
        }
        guard semanticEngine.indexedCount >= 2 else {
            showToast(TroveL10n.t("visual_recipe.toast.need_index", fallback: "请先在智能中心建立当前资源库的语义索引"))
            openAIStudio(tab: .overview)
            return
        }

        let store = visualRecipe
        let effectiveTerms = (terms ?? store.entries).filter { abs($0.weight) > 0.01 }
        let effectiveText = (textQuery ?? store.textOverlay).trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveTextWeight = textWeight ?? store.textWeight
        let effectiveExclude = excludeInputs ?? store.excludeInputItems

        guard !effectiveTerms.isEmpty || !effectiveText.isEmpty else {
            showToast(TroveL10n.t("visual_recipe.toast.empty_recipe", fallback: "请至少添加一项正向/负向参考素材或输入文本叠加词"))
            return
        }

        // Filter out locked-vault / AI-restricted reference items before sending to Rust VecIndex
        var safeTerms: [(itemId: String, weight: Float)] = []
        safeTerms.reserveCapacity(effectiveTerms.count)
        for entry in effectiveTerms {
            if isItemHiddenInLockedVault(itemId: entry.itemId) { continue }
            if let idx = entry.itemIdx ?? itemIndex(forItemId: entry.itemId), !isAIIndexingAllowed(itemIdx: idx) {
                continue
            }
            safeTerms.append((itemId: entry.itemId, weight: entry.weight))
        }
        guard !safeTerms.isEmpty || !effectiveText.isEmpty else {
            showToast(TroveL10n.t("visual_recipe.toast.privacy_blocked", fallback: "该素材受隐私规则保护，未加入视觉配方"), severity: .warning)
            return
        }

        let preparedScope = prepareScopeAllowedQuery()
        let sens = semanticSensitivity
        let packId = aiModels.activeSemanticPackId
        let formulaText = store.formulaSummary

        semanticSearchTask?.cancel()
        isSemanticSearching = true
        store.isSearching = true

        semanticSearchTask = Task { [weak self] in
            guard let self else { return }
            let t0 = CFAbsoluteTimeGetCurrent()
            let allowed: Set<String>? = await Task.detached(priority: .userInitiated) {
                preparedScope.map { Self.resolveScopeAllowedIds(prepared: $0, lib: lib) }
            }.value
            guard !Task.isCancelled, self.libHandle === lib else {
                store.isSearching = false
                return
            }

            do {
                let output = try await self.semanticEngine.recipeSearch(
                    terms: safeTerms,
                    textQuery: effectiveText,
                    textWeight: effectiveTextWeight,
                    excludeTermIds: effectiveExclude,
                    allowedIds: allowed,
                    lexicalRankedIds: nil,
                    sensitivity: sens,
                    packId: packId
                )
                guard !Task.isCancelled, self.libHandle === lib else {
                    store.isSearching = false
                    return
                }
                self.isSemanticSearching = false
                store.isSearching = false
                store.lastMissingCount = output.missingItemIds.count
                self.semanticLatencyMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0

                var ids: [String] = []
                var scores: [String: Float] = [:]
                for h in output.hits {
                    if self.isItemHiddenInLockedVault(itemId: h.id) { continue }
                    if let idx = self.itemIndex(forItemId: h.id), !self.isAIIndexingAllowed(itemIdx: idx) {
                        continue
                    }
                    ids.append(h.id)
                    scores[h.id] = h.probability
                }
                store.lastResultCount = ids.count

                if ids.isEmpty {
                    if !output.missingItemIds.isEmpty {
                        self.showToast(
                            TroveL10n.f(
                                "visual_recipe.toast.missing_vectors",
                                fallback: "配方中 %d 项参考素材尚未建立语义向量，请先更新语义索引",
                                output.missingItemIds.count
                            ),
                            severity: .warning
                        )
                    } else {
                        self.showToast(TroveL10n.t("visual_recipe.toast.no_hits", fallback: "未找到符合当前视觉配方的匹配素材"))
                    }
                    return
                }

                if self.scope == .people || self.scope == .moodboards {
                    self.setScope(.all)
                }
                self.semanticScoreById = scores
                self.activeWhitelistIds = ids
                self.activeSimilarityBanner = TroveL10n.f(
                    "visual_recipe.banner",
                    fallback: "视觉配方 %@（共 %lld 项）",
                    formulaText.isEmpty ? "Recipe" : formulaText,
                    ids.count
                )
                self.activateRelevanceSort()
                self.runQueryAndLayout()

                if !output.missingItemIds.isEmpty {
                    self.showToast(
                        TroveL10n.f(
                            "visual_recipe.toast.partial_missing",
                            fallback: "已命中 %d 项（配方中 %d 项参考图尚未编码向量，已自动跳过）",
                            ids.count,
                            output.missingItemIds.count
                        ),
                        severity: .info
                    )
                }
            } catch {
                guard !Task.isCancelled, self.libHandle === lib else {
                    store.isSearching = false
                    return
                }
                self.isSemanticSearching = false
                store.isSearching = false
                self.showToast(
                    TroveL10n.f("visual_recipe.toast.failed", fallback: "视觉配方检索失败：%@", error.localizedDescription),
                    severity: .error
                )
            }
        }
    }

    // MARK: - AIGC Lineage Reconciliation (`aigc_links.reconcile`)

    /// Reconciles AIGC lineage edges (`prompt_output`, `workflow_output`, `model_sample`) in SQLite.
    @discardableResult
    func reconcileAIGCLinks(
        assetIds: [String]? = nil,
        dryRun: Bool = false,
        showToast: Bool = true
    ) async -> AIGCLinksReconcileResult? {
        guard let lib = libHandle else { return nil }
        guard libraryKind != .eagleLegacy else {
            if showToast {
                self.showToast(TroveL10n.t("aistudio.aigc.sqlite_only", fallback: "当前为旧版 Eagle 资源库，仅 .trovelib / 原位库支持 SQLite 血缘对账"))
            }
            return nil
        }
        if !dryRun && !isWritable {
            if showToast {
                self.showToast(readOnlyReasonMessage, severity: .warning)
            }
            return nil
        }
        let result: AIGCLinksReconcileResult? = await Task.detached(priority: .utility) {
            lib.reconcileAIGCLinks(assetIds: assetIds, dryRun: dryRun)
        }.value
        guard libHandle === lib else { return result }
        if let result {
            if showToast {
                if result.created > 0 {
                    self.showToast(
                        TroveL10n.f(
                            "aistudio.aigc.reconcile_done",
                            fallback: "AIGC 血缘对账完成：新建 %d 条链接（已跳过 %d 条）",
                            result.created,
                            result.skipped
                        ),
                        severity: .success
                    )
                } else {
                    self.showToast(
                        TroveL10n.f(
                            "aistudio.aigc.reconcile_none",
                            fallback: "AIGC 血缘对账完成：所有血缘链接均为最新（已跳过 %d 条）",
                            result.skipped
                        )
                    )
                }
            }
        } else if showToast {
            self.showToast(TroveL10n.t("aistudio.aigc.reconcile_failed", fallback: "AIGC 血缘对账未返回有效结果"), severity: .warning)
        }
        return result
    }
}
