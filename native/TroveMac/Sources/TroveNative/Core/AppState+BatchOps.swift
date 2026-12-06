import AppKit
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

extension AppState {
    // MARK: - Unified Async Serialized Write Helper

    struct SerializedWriteOutcome {
        let ok: Bool
        let response: [String: Any]?
        let summary: [String: Any]?
        let errorMessage: String?
    }

    func runSerializedWriteAsync(
        showBusySpinner: Bool = false,
        rebindMediaIndices: Bool = false,
        reloadSQLiteWorkflow: Bool = false,
        refreshQuery: Bool = true,
        operation: @escaping (TroveLibraryHandle, String) -> [String: Any]?
    ) async -> SerializedWriteOutcome? {
        guard let lib = libHandle else { return nil }
        guard guardWritableForLibraryMutation() else { return nil }

        let pathSnap = libraryPath
        if showBusySpinner {
            isLoadingLibrary = true
        }

        let (res, ok, sum) = await executeOnWriteQueue(lib: lib) { lib, jdir in
            let res = operation(lib, jdir)
            return (res, FFIJSON.isSuccess(res))
        }
        let outcome = SerializedWriteOutcome(
            ok: ok,
            response: res,
            summary: sum,
            errorMessage: res?["message"] as? String
        )

        if showBusySpinner {
            isLoadingLibrary = false
        }
        guard libHandle === lib else { return outcome }

        if outcome.ok {
            if reloadSQLiteWorkflow && libraryKind != .eagleLegacy {
                extendedMeta.reloadFromSQLite()
            }
            if rebindMediaIndices {
                mediaPipeline?.rebindItemIndices(lib: lib)
            }
            if let sum = outcome.summary {
                applySummaryDict(sum, fallbackPath: pathSnap, itemCount: lib.itemCount)
            } else {
                refreshSummary()
            }
            if refreshQuery {
                pendingScrollAnchor = wallView?.captureScrollAnchor()
                runQueryAndLayout()
            }
            loadPrimaryInspector()
        } else {
            refreshWritableStatus(silent: true)
        }

        return outcome
    }

    // MARK: - Duplicate Detection & Merging

    func openCompare(indices: [UInt32]) {
        let valid = Array(indices.prefix(4))
        guard !valid.isEmpty else { return }
        compareItemIndices = valid
    }

    func scanDuplicates(
        mode: String = "exact",
        threshold: Int = 3,
        minSize: Int = 1024
    ) async -> DuplicateScanResult? {
        guard let lib = libHandle else { return nil }
        let normMode = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "similar" ? "similar" : "exact"
        let effThreshold = max(0, min(7, threshold))
        let effMinSize = max(0, minSize)

        let result = await Task.detached(priority: .userInitiated) {
            lib.findDuplicates(mode: normMode, threshold: effThreshold, minSize: effMinSize)
        }.value

        guard libHandle === lib, let res = result else { return nil }
        let hiddenVaultIds = privacyVault.hiddenFolderIds(folderTree: folderTree, libraryKey: currentVaultLibraryKey)
        guard !hiddenVaultIds.isEmpty else { return res }

        var filteredGroups: [DuplicateGroupInfo] = []
        filteredGroups.reserveCapacity(res.groups.count)
        var totalGrouped = 0
        var totalDup = 0
        var totalWasted: UInt64 = 0

        for grp in res.groups {
            let visibleItems = grp.items.filter { item in
                let folders = item.folders.isEmpty
                    ? (itemIndex(forItemId: item.id).flatMap { lib.itemBrief(itemIdx: $0)?.folders } ?? [])
                    : item.folders
                return !folders.contains(where: { hiddenVaultIds.contains($0) })
            }
            guard visibleItems.count >= 2 else { continue }
            let keepId = visibleItems.contains(where: { $0.id == grp.recommendedKeepId })
                ? grp.recommendedKeepId
                : DuplicateGroupInfo.chooseRecommendedKeepId(from: visibleItems, fallback: visibleItems[0].id)
            let totalSz = visibleItems.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
            let wasted = visibleItems
                .filter { $0.id != keepId }
                .reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }

            filteredGroups.append(DuplicateGroupInfo(
                id: grp.id,
                key: grp.key,
                mode: grp.mode,
                distance: grp.distance,
                size: totalSz,
                wastedBytes: wasted,
                recommendedKeepId: keepId,
                items: visibleItems
            ))
            totalGrouped += visibleItems.count
            totalDup += max(0, visibleItems.count - 1)
            totalWasted += wasted
        }

        return DuplicateScanResult(
            mode: res.mode,
            threshold: res.threshold,
            groups: filteredGroups,
            duplicateItemCount: totalDup,
            totalGroupedItems: totalGrouped,
            wastedBytes: totalWasted,
            scannedCount: res.scannedCount,
            hashedCount: res.hashedCount,
            cachedCount: res.cachedCount,
            capped: res.capped
        )
    }

    private struct DuplicateUpgradeMigrationPlan: Sendable {
        let keepId: String
        let dropIds: [String]
        let targetStar: Int?
        let targetAnnotation: String?
        let targetTriage: TriageFlag?
        let mergedVideoBookmarks: [LightboxVideoBookmark]?

        var itemUpdateSpec: [String: Any] {
            var spec: [String: Any] = [:]
            if let targetStar {
                spec["star"] = targetStar
            }
            if let targetAnnotation {
                spec["annotation"] = targetAnnotation
            }
            return spec
        }
    }

    private static func triagePriority(_ flag: TriageFlag) -> Int {
        switch flag {
        case .pick: return 2
        case .none: return 1
        case .reject: return 0
        }
    }

    private static func readStarAndAnnotation(lib: TroveLibraryHandle, itemIdx: UInt32) -> (star: Int, annotation: String) {
        if let det = lib.itemDetailDict(itemIdx: itemIdx) {
            let star = (det["star"] as? NSNumber)?.intValue ?? 0
            let note = (det["annotation"] as? String) ?? ""
            return (max(0, min(5, star)), note)
        }
        if let brief = lib.itemBrief(itemIdx: itemIdx) {
            return (max(0, min(5, brief.star ?? 0)), brief.annotation ?? "")
        }
        return (0, "")
    }

    private static func mergeVideoBookmarkLists(
        keepBookmarks: [LightboxVideoBookmark],
        dropBookmarkLists: [[LightboxVideoBookmark]]
    ) -> [LightboxVideoBookmark] {
        var result: [LightboxVideoBookmark] = []
        var keyToIndex: [String: Int] = [:]
        var usedIds = Set<String>()

        func dedupKey(for bm: LightboxVideoBookmark) -> String {
            let quantizedTs = Int((bm.timestampSeconds * 100.0).rounded())
            let normLabel = bm.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return "\(quantizedTs)|\(normLabel)"
        }

        func ingest(_ bm: LightboxVideoBookmark) {
            let key = dedupKey(for: bm)
            if let idx = keyToIndex[key] {
                var existing = result[idx]
                // Preserve richer range end timestamp, note, and non-default color
                if existing.endTimestampSeconds == nil, let incomingEnd = bm.endTimestampSeconds {
                    existing.endTimestampSeconds = incomingEnd
                }
                let existingNote = existing.note.trimmingCharacters(in: .whitespacesAndNewlines)
                let incomingNote = bm.note.trimmingCharacters(in: .whitespacesAndNewlines)
                if existingNote.isEmpty && !incomingNote.isEmpty {
                    existing.note = incomingNote
                } else if !existingNote.isEmpty && !incomingNote.isEmpty && existingNote != incomingNote {
                    existing.note = "\(existingNote)\n\(incomingNote)"
                }
                if existing.color == "blue" && bm.color != "blue" {
                    existing.color = bm.color
                }
                result[idx] = existing
                return
            }

            let resolvedId = usedIds.insert(bm.id).inserted ? bm.id : UUID().uuidString
            let entry = LightboxVideoBookmark(
                id: resolvedId,
                timestampSeconds: bm.timestampSeconds,
                endTimestampSeconds: bm.endTimestampSeconds,
                label: bm.label,
                note: bm.note,
                color: bm.color
            )
            keyToIndex[key] = result.count
            result.append(entry)
        }

        for bm in keepBookmarks {
            ingest(bm)
        }
        for list in dropBookmarkLists {
            for bm in list {
                ingest(bm)
            }
        }

        result.sort { $0.timestampSeconds < $1.timestampSeconds }
        return result
    }

    private func prepareDuplicateUpgradePlan(
        keepId: String,
        dropIds: [String],
        mergeAnnotationsAndRating: Bool,
        mergeVideoBookmarks: Bool
    ) -> DuplicateUpgradeMigrationPlan {
        guard let lib = libHandle else {
            return DuplicateUpgradeMigrationPlan(
                keepId: keepId,
                dropIds: dropIds,
                targetStar: nil,
                targetAnnotation: nil,
                targetTriage: nil,
                mergedVideoBookmarks: nil
            )
        }

        var targetStar: Int? = nil
        var targetAnnotation: String? = nil
        var targetTriage: TriageFlag? = nil
        var mergedBookmarks: [LightboxVideoBookmark]? = nil

        if mergeAnnotationsAndRating {
            let keepInfo = itemIndex(forItemId: keepId).map { Self.readStarAndAnnotation(lib: lib, itemIdx: $0) }
                ?? (star: 0, annotation: "")
            var bestStar = keepInfo.star
            var noteParts: [String] = []
            var seenNotes = Set<String>()
            let trimmedKeepNote = keepInfo.annotation.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedKeepNote.isEmpty {
                noteParts.append(trimmedKeepNote)
                seenNotes.insert(trimmedKeepNote)
            }

            let keepTriage = extendedMeta.triageFlag(for: keepId)
            var bestTriage = keepTriage

            for dropId in dropIds {
                if let idx = itemIndex(forItemId: dropId) {
                    let dropInfo = Self.readStarAndAnnotation(lib: lib, itemIdx: idx)
                    if dropInfo.star > bestStar {
                        bestStar = dropInfo.star
                    }
                    let trimmedDropNote = dropInfo.annotation.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmedDropNote.isEmpty && seenNotes.insert(trimmedDropNote).inserted {
                        noteParts.append(trimmedDropNote)
                    }
                }
                let dropTriage = extendedMeta.triageFlag(for: dropId)
                if Self.triagePriority(dropTriage) > Self.triagePriority(bestTriage) {
                    bestTriage = dropTriage
                }
            }

            if bestStar > keepInfo.star {
                targetStar = bestStar
            }
            let combinedNote = noteParts.joined(separator: "\n---\n")
            if !combinedNote.isEmpty && combinedNote != trimmedKeepNote {
                targetAnnotation = combinedNote
            }
            if bestTriage != keepTriage {
                targetTriage = bestTriage
            }
        }

        if mergeVideoBookmarks {
            let libKey = extendedMeta.currentLibraryKey
            let keepSQLite = extendedMeta.loadVideoBookmarks(lib: lib, itemId: keepId)
            let keepLegacy = libKey.isEmpty ? [] : TrovePaths.loadVideoBookmarks(forLibraryKey: libKey, itemId: keepId)
            let keepCombined = keepSQLite.isEmpty ? keepLegacy : keepSQLite

            var dropLists: [[LightboxVideoBookmark]] = []
            for dropId in dropIds {
                let dropSQLite = extendedMeta.loadVideoBookmarks(lib: lib, itemId: dropId)
                let dropLegacy = libKey.isEmpty ? [] : TrovePaths.loadVideoBookmarks(forLibraryKey: libKey, itemId: dropId)
                let combined = dropSQLite.isEmpty ? dropLegacy : dropSQLite
                if !combined.isEmpty {
                    dropLists.append(combined)
                }
            }

            if !dropLists.isEmpty {
                let merged = Self.mergeVideoBookmarkLists(
                    keepBookmarks: keepCombined,
                    dropBookmarkLists: dropLists
                )
                if !merged.isEmpty && merged != keepSQLite {
                    mergedBookmarks = merged
                }
            }
        }

        return DuplicateUpgradeMigrationPlan(
            keepId: keepId,
            dropIds: dropIds,
            targetStar: targetStar,
            targetAnnotation: targetAnnotation,
            targetTriage: targetTriage,
            mergedVideoBookmarks: mergedBookmarks
        )
    }

    private func applyPostMergeWorkflowMigrations(_ plans: [DuplicateUpgradeMigrationPlan], lib: TroveLibraryHandle) {
        let libKey = extendedMeta.currentLibraryKey
        for plan in plans {
            if let triage = plan.targetTriage {
                _ = extendedMeta.setTriage(triage, for: [plan.keepId])
            }
            if let bookmarks = plan.mergedVideoBookmarks {
                _ = extendedMeta.saveVideoBookmarks(lib: lib, itemId: plan.keepId, bookmarks: bookmarks)
                if libraryKind == .eagleLegacy && !libKey.isEmpty {
                    TrovePaths.saveVideoBookmarks(bookmarks, forLibraryKey: libKey, itemId: plan.keepId)
                }
            }
        }
    }

    private nonisolated static func executeSingleDuplicateMergeOnWriteQueue(
        lib: TroveLibraryHandle,
        keepId: String,
        dropIds: [String],
        mergeTags: Bool,
        mergeFolders: Bool,
        upgradeSpec: [String: Any] = [:],
        journalDir: String
    ) -> [String: Any]? {
        let res = lib.mergeDuplicates(
            keepId: keepId,
            dropIds: dropIds,
            mergeTags: mergeTags,
            mergeFolders: mergeFolders,
            journalDir: journalDir
        )
        if (res?["status"] as? String) == "success", !upgradeSpec.isEmpty {
            _ = lib.updateItems(ids: [keepId], spec: upgradeSpec, journalDir: journalDir)
        }
        return res
    }

    @discardableResult
    func mergeDuplicateGroup(
        keepId: String,
        dropIds: [String],
        mergeTags: Bool = true,
        mergeFolders: Bool = true,
        mergeAnnotationsAndRating: Bool = true,
        mergeVideoBookmarks: Bool = true
    ) async -> Bool {
        let cleanKeep = keepId.trimmingCharacters(in: .whitespacesAndNewlines)
        var seen = Set<String>([cleanKeep])
        let cleanDrops = dropIds
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }

        guard !cleanKeep.isEmpty, !cleanDrops.isEmpty else {
            showToast(TroveL10n.t("dup.toast.nothing_to_merge", fallback: "没有可合并的重复条目"))
            return false
        }

        let upgradePlan = prepareDuplicateUpgradePlan(
            keepId: cleanKeep,
            dropIds: cleanDrops,
            mergeAnnotationsAndRating: mergeAnnotationsAndRating,
            mergeVideoBookmarks: mergeVideoBookmarks
        )
        let upgradeSpec = upgradePlan.itemUpdateSpec

        guard let outcome = await runSerializedWriteAsync(
            rebindMediaIndices: true,
            operation: { handle, jdir in
                Self.executeSingleDuplicateMergeOnWriteQueue(
                    lib: handle,
                    keepId: cleanKeep,
                    dropIds: cleanDrops,
                    mergeTags: mergeTags,
                    mergeFolders: mergeFolders,
                    upgradeSpec: upgradeSpec,
                    journalDir: jdir
                )
            }
        ) else { return false }

        if outcome.ok {
            if let lib = libHandle {
                applyPostMergeWorkflowMigrations([upgradePlan], lib: lib)
                if upgradePlan.targetTriage != nil || upgradePlan.mergedVideoBookmarks != nil {
                    runQueryAndLayout()
                    loadPrimaryInspector()
                }
            }
            let trashDesc = libraryKind == .inPlaceFolder
                ? TroveL10n.t("dup.toast.hidden_verb", fallback: "已隐藏")
                : TroveL10n.t("dup.toast.trashed_verb", fallback: "已移入废纸篓")
            showToast(TroveL10n.f(
                "dup.toast.merged_single",
                fallback: "已合并保留所选素材，%d 项重复副本%@（可用 ⌘Z 撤销）",
                cleanDrops.count,
                trashDesc
            ))
            return true
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("dup.toast.merge_failed", fallback: "合并重复条目失败"))
            return false
        }
    }

    @discardableResult
    func mergeAllDuplicateGroups(
        _ groups: [DuplicateGroupInfo],
        keepIdOverrides: [String: String] = [:],
        mergeTags: Bool = true,
        mergeFolders: Bool = true,
        mergeAnnotationsAndRating: Bool = true,
        mergeVideoBookmarks: Bool = true
    ) async -> Int {
        guard let lib = libHandle else { return 0 }
        guard guardWritableForLibraryMutation() else { return 0 }
        guard !groups.isEmpty else { return 0 }

        var plans: [DuplicateUpgradeMigrationPlan] = []
        plans.reserveCapacity(groups.count)
        for group in groups {
            let preferred = keepIdOverrides[group.id] ?? group.recommendedKeepId
            let keepId = group.items.contains(where: { $0.id == preferred })
                ? preferred
                : (group.items.first?.id ?? "")
            guard !keepId.isEmpty else { continue }
            var seen = Set<String>([keepId])
            let drops = group.items.map(\.id).filter { !$0.isEmpty && seen.insert($0).inserted }
            if !drops.isEmpty {
                plans.append(prepareDuplicateUpgradePlan(
                    keepId: keepId,
                    dropIds: drops,
                    mergeAnnotationsAndRating: mergeAnnotationsAndRating,
                    mergeVideoBookmarks: mergeVideoBookmarks
                ))
            }
        }
        guard !plans.isEmpty else {
            showToast(TroveL10n.t("dup.toast.no_groups", fallback: "没有可合并的重复组"))
            return 0
        }

        let pathSnap = libraryPath
        let planList = plans
        let (batchStats, _, batchSummary) = await executeOnWriteQueue(lib: lib) { lib, jdir in
            var okGroups = 0
            var okDrops = 0
            var okPlans: [DuplicateUpgradeMigrationPlan] = []
            var lastErr: String? = nil
            for plan in planList {
                let res = Self.executeSingleDuplicateMergeOnWriteQueue(
                    lib: lib,
                    keepId: plan.keepId,
                    dropIds: plan.dropIds,
                    mergeTags: mergeTags,
                    mergeFolders: mergeFolders,
                    upgradeSpec: plan.itemUpdateSpec,
                    journalDir: jdir
                )
                if FFIJSON.isSuccess(res) {
                    okGroups += 1
                    okDrops += plan.dropIds.count
                    okPlans.append(plan)
                } else {
                    lastErr = (res?["message"] as? String) ?? lastErr
                }
            }
            return ((mergedGroups: okGroups, mergedDrops: okDrops, succeededPlans: okPlans, lastError: lastErr), okGroups > 0)
        }

        guard libHandle === lib else { return batchStats.mergedGroups }

        if batchStats.mergedGroups > 0 {
            applyPostMergeWorkflowMigrations(batchStats.succeededPlans, lib: lib)
            mediaPipeline?.rebindItemIndices(lib: lib)
            if let sum = batchSummary {
                applySummaryDict(sum, fallbackPath: pathSnap, itemCount: lib.itemCount)
            } else {
                refreshSummary()
            }
            pendingScrollAnchor = wallView?.captureScrollAnchor()
            runQueryAndLayout()
            loadPrimaryInspector()
            showToast(TroveL10n.f(
                "dup.toast.merged_all",
                fallback: "已合并 %d 组，清理 %d 项重复素材（可用 ⌘Z 撤销）",
                batchStats.mergedGroups,
                batchStats.mergedDrops
            ))
        } else {
            refreshWritableStatus(silent: true)
            showToast(batchStats.lastError ?? TroveL10n.t("dup.toast.merge_all_failed", fallback: "批量合并重复组失败"))
        }

        return batchStats.mergedGroups
    }

    // MARK: - Out-of-Library Export & Transcode

    func exportItems(ids: [String], request: ExportTransformRequest) async -> ExportTransformResult? {
        guard let lib = libHandle else {
            showToast(TroveL10n.t("batchops.s2.toast.open_library_first", fallback: "请先打开资源库"))
            return nil
        }
        var seen = Set<String>()
        let cleanIds = ids
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard !cleanIds.isEmpty else {
            showToast(TroveL10n.t("batchops.s2.export.select_items_first", fallback: "请先选择要导出的素材"))
            return nil
        }
        if libraryKind == .inPlaceFolder && isInPlaceOfflineReadOnly {
            showToast(TroveL10n.t("batchops.s2.export.inplace_offline", fallback: "原位目录当前离线，无法读取原文件导出"))
            return nil
        }

        let libPathSnap = libraryPath
        let outDirURL = request.outDir.standardizedFileURL
        if !libPathSnap.isEmpty && ImportPipelineController.isSameOrInsideLibrary(outDirURL, libraryPath: libPathSnap) {
            showToast(TroveL10n.t("batchops.s2.export.dest_inside_library", fallback: "导出目标目录不能位于当前资源库内"))
            return nil
        }

        if isApplePhotosLibrary {
            return await exportApplePhotosItems(ids: cleanIds, request: request)
        }

        // On-demand iCloud hydration gate: materialize any SF_DATALESS export targets with visible
        // progress before invoking Rust export so batch export never stalls or fails on cloud stubs.
        if isICloudLibrary {
            var datalessIds: [String] = []
            for iid in cleanIds {
                if let idx = itemIndex(forItemId: iid),
                   let origPath = lib.originalPath(itemIdx: idx), !origPath.isEmpty,
                   cloudProvider.isDataless(path: origPath)
                {
                    datalessIds.append(iid)
                }
            }
            if !datalessIds.isEmpty {
                let hydrated = await hydrateItems(ids: datalessIds)
                guard libHandle === lib else { return nil }
                if hydrated.succeeded == 0 && datalessIds.count == cleanIds.count {
                    showToast(
                        TroveL10n.t("batchops.s2.export.icloud_hydrate_failed", fallback: "无法从 iCloud 下载所选原文件，已取消导出"),
                        severity: .warning
                    )
                    return nil
                }
            }
        }

        let outcome: (result: ExportTransformResult?, errorMessage: String?) =
            await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                var isDir: ObjCBool = false
                if !fm.fileExists(atPath: outDirURL.path, isDirectory: &isDir) {
                    do {
                        try fm.createDirectory(at: outDirURL, withIntermediateDirectories: true)
                    } catch {
                        return (nil, TroveL10n.f("batchops.s2.export.create_dir_failed", fallback: "无法创建导出目录：%@", error.localizedDescription))
                    }
                } else if !isDir.boolValue {
                    return (nil, TroveL10n.t("batchops.s2.export.dest_not_folder", fallback: "导出目标路径不是文件夹"))
                }

                var cleanReq = request
                cleanReq.outDir = outDirURL
                let raw = lib.exportTransform(ids: cleanIds, request: cleanReq, journalDir: nil)
                if let parsed = TroveLibraryHandle.parseExportTransformResult(from: raw) {
                    return (parsed, nil)
                }
                let msg = (raw?["message"] as? String) ?? TroveL10n.t("batchops.s2.export.failed", fallback: "导出失败")
                return (nil, msg)
            }.value

        guard libHandle === lib else { return outcome.result }

        if let res = outcome.result {
            if res.exportedCount > 0 && res.failedCount == 0 {
                showToast(
                    TroveL10n.f(
                        "batchops.s2.export.done_size",
                        fallback: "已导出 %lld 项（%@）",
                        res.exportedCount,
                        TroveFormat.bytesU64(res.totalBytes)
                    )
                )
            } else if res.exportedCount > 0 {
                showToast(
                    TroveL10n.f("batchops.s2.export.done_partial", fallback: "已导出 %lld 项，失败 %lld 项", res.exportedCount, res.failedCount)
                )
            } else if let firstErr = res.errors.first {
                showToast(TroveL10n.f("batchops.s2.export.failed_detail", fallback: "导出失败：%@", firstErr))
            } else {
                showToast(TroveL10n.t("batchops.s2.export.none_exported", fallback: "未导出任何文件（可能缺少原文件）"))
            }
            return res
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.export.failed", fallback: "导出失败"))
            return nil
        }
    }

    // MARK: - Global Tags, Tag Groups & Autocomplete

    @discardableResult
    func renameGlobalTag(from oldName: String, to newName: String) async -> Bool {
        let oldClean = oldName.trimmingCharacters(in: .whitespacesAndNewlines)
        let newClean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !oldClean.isEmpty, !newClean.isEmpty else {
            showToast(TroveL10n.t("batchops.s2.tag.empty_name", fallback: "标签名不能为空"))
            return false
        }
        guard oldClean != newClean else {
            showToast(TroveL10n.t("batchops.s2.tag.same_name", fallback: "新旧标签名相同"))
            return false
        }

        let shouldSwitchScope: Bool = {
            if case .tag(let current) = scope {
                return current.lowercased() == oldClean.lowercased()
            }
            return false
        }()

        guard let outcome = await runSerializedWriteAsync(
            refreshQuery: !shouldSwitchScope,
            operation: { handle, jdir in
                handle.renameGlobalTag(from: oldClean, to: newClean, journalDir: jdir)
            }
        ) else { return false }

        if outcome.ok {
            extendedMeta.cascadeGlobalTagRenamed(from: oldClean, to: newClean)
            if shouldSwitchScope {
                scope = .tag(newClean)
                runQueryAndLayout()
            }
            showToast(TroveL10n.f("batchops.s2.tag.renamed", fallback: "已将标签 #%@ 重命名为 #%@", oldClean, newClean))
            return true
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.tag.rename_failed", fallback: "重命名标签失败"))
            return false
        }
    }

    @discardableResult
    func mergeGlobalTags(sources: [String], into target: String) async -> Bool {
        let dstClean = target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !dstClean.isEmpty else {
            showToast(TroveL10n.t("batchops.s2.tag.target_empty", fallback: "目标标签名不能为空"))
            return false
        }
        var seen = Set<String>([dstClean.lowercased()])
        let cleanSources = sources
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        guard !cleanSources.isEmpty else {
            showToast(TroveL10n.t("batchops.s2.tag.select_source", fallback: "请选择至少一个不同于目标的源标签"))
            return false
        }

        let shouldSwitchScope: Bool = {
            if case .tag(let current) = scope {
                return cleanSources.contains(where: { $0.lowercased() == current.lowercased() })
            }
            return false
        }()

        guard let outcome = await runSerializedWriteAsync(
            refreshQuery: !shouldSwitchScope,
            operation: { handle, jdir in
                handle.mergeGlobalTags(sources: cleanSources, into: dstClean, journalDir: jdir)
            }
        ) else { return false }

        if outcome.ok {
            extendedMeta.cascadeGlobalTagsMerged(sources: cleanSources, into: dstClean)
            if shouldSwitchScope {
                scope = .tag(dstClean)
                runQueryAndLayout()
            }
            showToast(TroveL10n.f("batchops.s2.tag.merged", fallback: "已将 %lld 个标签合并至 #%@", cleanSources.count, dstClean))
            return true
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.tag.merge_failed", fallback: "合并标签失败"))
            return false
        }
    }

    @discardableResult
    func deleteGlobalTag(_ name: String) async -> Bool {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            showToast(TroveL10n.t("batchops.s2.tag.empty_name", fallback: "标签名不能为空"))
            return false
        }

        let isViewingDeletedTag: Bool = {
            if case .tag(let current) = scope {
                return current.lowercased() == clean.lowercased()
            }
            return false
        }()

        guard let outcome = await runSerializedWriteAsync(
            refreshQuery: !isViewingDeletedTag,
            operation: { handle, jdir in
                handle.deleteGlobalTag(clean, journalDir: jdir)
            }
        ) else { return false }

        if outcome.ok {
            extendedMeta.cascadeGlobalTagsDeleted([clean])
            if isViewingDeletedTag {
                setScope(.all)
            }
            showToast(TroveL10n.f("batchops.s2.tag.deleted", fallback: "已删除标签 #%@（可用 ⌘Z 撤销）", clean))
            return true
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.tag.delete_failed", fallback: "删除标签失败"))
            return false
        }
    }

    @discardableResult
    func deleteGlobalTags(_ names: [String]) async -> (deleted: Int, failed: Int) {
        let cleanNames = Self.dedupTrimmedTags(names)
        guard !cleanNames.isEmpty else { return (0, 0) }
        guard let lib = libHandle else { return (0, cleanNames.count) }
        guard guardWritableForLibraryMutation() else { return (0, cleanNames.count) }

        let deletedLowerSet = Set(cleanNames.map { $0.lowercased() })
        let isViewingDeletedTag: Bool = {
            if case .tag(let current) = scope {
                return deletedLowerSet.contains(current.lowercased())
            }
            return false
        }()

        let pathSnap = libraryPath
        let (counts, _, summary) = await executeOnWriteQueue(lib: lib) { lib, jdir in
            var okCount = 0
            var failCount = 0
            for tagName in cleanNames {
                if FFIJSON.isSuccess(lib.deleteGlobalTag(tagName, journalDir: jdir)) {
                    okCount += 1
                } else {
                    failCount += 1
                }
            }
            return ((deleted: okCount, failed: failCount), okCount > 0)
        }

        guard libHandle === lib else { return (counts.deleted, counts.failed) }

        if counts.deleted > 0 {
            extendedMeta.cascadeGlobalTagsDeleted(cleanNames)
            if let sum = summary {
                applySummaryDict(sum, fallbackPath: pathSnap, itemCount: lib.itemCount)
            } else {
                refreshSummary()
            }
            if isViewingDeletedTag {
                setScope(.all)
            } else {
                pendingScrollAnchor = wallView?.captureScrollAnchor()
                runQueryAndLayout()
                loadPrimaryInspector()
            }
            if counts.failed == 0 {
                showToast(TroveL10n.f("batchops.s2.tag.batch_deleted", fallback: "已批量删除 %lld 个全局标签（可用 ⌘Z 撤销）", counts.deleted))
            } else {
                showToast(
                    TroveL10n.f("batchops.s2.tag.batch_deleted_partial", fallback: "已删除 %lld 个标签，%lld 个删除失败", counts.deleted, counts.failed),
                    severity: .warning
                )
            }
        } else {
            refreshWritableStatus(silent: true)
            showToast(TroveL10n.t("batchops.s2.tag.batch_delete_failed", fallback: "批量删除标签失败"), severity: .warning)
        }
        return (counts.deleted, counts.failed)
    }

    @discardableResult
    func createTagGroup(
        name: String,
        color: String? = nil,
        tags: [String] = []
    ) async -> TagGroupItem? {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            showToast(TroveL10n.t("batchops.s2.tag_group.empty_name", fallback: "标签组名称不能为空"))
            return nil
        }
        let cleanColor = color?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTags = Self.dedupTrimmedTags(tags)

        guard let outcome = await runSerializedWriteAsync(
            refreshQuery: false,
            operation: { handle, jdir in
                handle.createTagGroup(
                    name: cleanName,
                    color: cleanColor,
                    tags: cleanTags,
                    journalDir: jdir
                )
            }
        ) else { return nil }

        if outcome.ok {
            let data = outcome.response?["data"] as? [String: Any]
            let resultDict = data?["result"] as? [String: Any]
            let newId = (resultDict?["id"] as? String)
                ?? (data?["id"] as? String)
                ?? ""
            let created = tagGroups.first(where: { !newId.isEmpty && $0.id == newId })
                ?? tagGroups.last(where: { $0.name == cleanName })
                ?? TagGroupItem(
                    id: newId.isEmpty ? UUID().uuidString : newId,
                    name: cleanName,
                    color: cleanColor,
                    tags: cleanTags
                )
            showToast(TroveL10n.f("batchops.s2.tag_group.created", fallback: "已新建标签组「%@」", cleanName))
            return created
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.tag_group.create_failed", fallback: "新建标签组失败"))
            return nil
        }
    }

    @discardableResult
    func updateTagGroup(
        id: String,
        name: String? = nil,
        color: String? = nil,
        tags: [String]? = nil
    ) async -> Bool {
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return false }
        let cleanName = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let cleanName, cleanName.isEmpty {
            showToast(TroveL10n.t("batchops.s2.tag_group.empty_name", fallback: "标签组名称不能为空"))
            return false
        }
        let cleanColor = color?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanTags = tags.map(Self.dedupTrimmedTags)

        guard let outcome = await runSerializedWriteAsync(
            refreshQuery: false,
            operation: { handle, jdir in
                handle.updateTagGroup(
                    id: cleanId,
                    name: cleanName,
                    color: cleanColor,
                    tags: cleanTags,
                    journalDir: jdir
                )
            }
        ) else { return false }

        if outcome.ok {
            showToast(TroveL10n.t("batchops.s2.tag_group.updated", fallback: "已更新标签组"))
            return true
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.tag_group.update_failed", fallback: "更新标签组失败"))
            return false
        }
    }

    @discardableResult
    func deleteTagGroup(id: String) async -> Bool {
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return false }

        guard let outcome = await runSerializedWriteAsync(
            refreshQuery: false,
            operation: { handle, jdir in
                handle.deleteTagGroup(id: cleanId, journalDir: jdir)
            }
        ) else { return false }

        if outcome.ok {
            showToast(TroveL10n.t("batchops.s2.tag_group.deleted", fallback: "已删除标签组（可用 ⌘Z 撤销）"))
            return true
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.tag_group.delete_failed", fallback: "删除标签组失败"))
            return false
        }
    }

    /// Returns ranked tag autocomplete suggestions:
    /// exact match -> prefix match -> substring contains -> synonym alias match, tie-broken by frequency desc.
    /// Includes both library tags and private shadow tags, and resolves `tagSynonyms` aliases to their canonical tag.
    func tagAutocompleteSuggestions(
        for query: String,
        excluding: Set<String> = [],
        limit: Int = 12
    ) -> [TagCount] {
        guard limit > 0 else { return [] }
        let excludedLow = Set(
            excluding
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        // Merge library tags + shadow tags into a single deduplicated candidate map (preserving canonical casing & combined counts).
        var mergedByLow: [String: TagCount] = [:]
        mergedByLow.reserveCapacity(tags.count + 32)
        for t in tags {
            let low = t.name.lowercased()
            if !excludedLow.contains(low) {
                mergedByLow[low] = t
            }
        }
        if !extendedMeta.doc.shadowTags.isEmpty {
            var shadowCounts: [String: (name: String, count: Int)] = [:]
            for (_, sTags) in extendedMeta.doc.shadowTags {
                for st in sTags {
                    let clean = st.trimmingCharacters(in: .whitespacesAndNewlines)
                    let low = clean.lowercased()
                    guard !low.isEmpty, !excludedLow.contains(low) else { continue }
                    if var cur = shadowCounts[low] {
                        cur.count += 1
                        shadowCounts[low] = cur
                    } else {
                        shadowCounts[low] = (clean, 1)
                    }
                }
            }
            for (low, info) in shadowCounts {
                if let existing = mergedByLow[low] {
                    mergedByLow[low] = TagCount(name: existing.name, count: existing.count + info.count)
                } else {
                    mergedByLow[low] = TagCount(name: info.name, count: info.count)
                }
            }
        }

        let candidates = Array(mergedByLow.values)
        if q.isEmpty {
            let sorted = candidates.sorted { a, b in
                if a.count != b.count { return a.count > b.count }
                return a.name.localizedStandardCompare(b.name) == .orderedAscending
            }
            return Array(sorted.prefix(limit))
        }

        var exactHits: [TagCount] = []
        var prefixHits: [TagCount] = []
        var containsHits: [TagCount] = []
        var matchedLow = Set<String>()

        for tag in candidates {
            let low = tag.name.lowercased()
            if low == q {
                exactHits.append(tag)
                matchedLow.insert(low)
            } else if low.hasPrefix(q) {
                prefixHits.append(tag)
                matchedLow.insert(low)
            } else if low.contains(q) {
                containsHits.append(tag)
                matchedLow.insert(low)
            }
        }

        // Also match synonym aliases (e.g., typing "ui" suggests canonical tag "UI设计").
        if !extendedMeta.doc.tagSynonyms.isEmpty {
            for (alias, rawCanonical) in extendedMeta.doc.tagSynonyms {
                let aliasLow = alias.lowercased()
                let isExactAlias = (aliasLow == q)
                let isPrefixAlias = !isExactAlias && aliasLow.hasPrefix(q)
                let isContainsAlias = !isExactAlias && !isPrefixAlias && aliasLow.contains(q)
                guard isExactAlias || isPrefixAlias || isContainsAlias else { continue }
                let canonical = extendedMeta.canonicalTag(rawCanonical)
                let canonLow = canonical.lowercased()
                guard !canonLow.isEmpty, !excludedLow.contains(canonLow), matchedLow.insert(canonLow).inserted else { continue }
                let entry = mergedByLow[canonLow] ?? TagCount(name: canonical, count: 0)
                if isExactAlias {
                    exactHits.append(entry)
                } else if isPrefixAlias {
                    prefixHits.append(entry)
                } else {
                    containsHits.append(entry)
                }
            }
        }

        let freqSorter: (TagCount, TagCount) -> Bool = { a, b in
            if a.count != b.count { return a.count > b.count }
            if a.name.count != b.name.count { return a.name.count < b.name.count }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }

        exactHits.sort(by: freqSorter)
        prefixHits.sort(by: freqSorter)
        containsHits.sort(by: freqSorter)

        var merged: [TagCount] = []
        merged.reserveCapacity(min(limit, exactHits.count + prefixHits.count + containsHits.count))
        for bucket in [exactHits, prefixHits, containsHits] {
            for item in bucket {
                merged.append(item)
                if merged.count >= limit {
                    return merged
                }
            }
        }
        return merged
    }

    // MARK: - Batch Editing Closed Loop & Batch Rename

    func commonTagsForSelection() -> [String] {
        guard let lib = libHandle, !selectedItemIndices.isEmpty else { return [] }
        let sel = selectedItemIndices
        let firstIdx = primarySelectedIndex.flatMap { sel.contains($0) ? $0 : nil } ?? sel.first!
        guard let firstBrief = lib.itemBrief(itemIdx: firstIdx) else { return [] }

        var commonOrder: [String] = []
        var commonLowSet = Set<String>()
        for t in firstBrief.tags {
            let low = t.lowercased()
            if !low.isEmpty && commonLowSet.insert(low).inserted {
                commonOrder.append(t)
            }
        }
        if commonLowSet.isEmpty { return [] }

        var scanned = 1
        for idx in sel where idx != firstIdx {
            guard scanned < 400 else { break }
            scanned += 1
            guard let brief = lib.itemBrief(itemIdx: idx) else { return [] }
            let itemLow = Set(brief.tags.map { $0.lowercased() })
            commonLowSet.formIntersection(itemLow)
            if commonLowSet.isEmpty { return [] }
        }

        return commonOrder.filter { commonLowSet.contains($0.lowercased()) }
    }

    func commonFoldersForSelection() -> [String] {
        guard let lib = libHandle, !selectedItemIndices.isEmpty else { return [] }
        let sel = selectedItemIndices
        let firstIdx = primarySelectedIndex.flatMap { sel.contains($0) ? $0 : nil } ?? sel.first!
        guard let firstBrief = lib.itemBrief(itemIdx: firstIdx) else { return [] }

        var commonOrder: [String] = []
        var commonSet = Set<String>()
        for fid in firstBrief.folders {
            if !fid.isEmpty && commonSet.insert(fid).inserted {
                commonOrder.append(fid)
            }
        }
        if commonSet.isEmpty { return [] }

        var scanned = 1
        for idx in sel where idx != firstIdx {
            guard scanned < 400 else { break }
            scanned += 1
            guard let brief = lib.itemBrief(itemIdx: idx) else { return [] }
            commonSet.formIntersection(Set(brief.folders))
            if commonSet.isEmpty { return [] }
        }

        return commonOrder.filter { commonSet.contains($0) }
    }

    @discardableResult
    func updateItemsAsync(
        ids: [String],
        spec: [String: Any],
        successToast: String? = nil
    ) async -> Bool {
        guard !ids.isEmpty, !spec.isEmpty else { return false }

        var normalizedSpec = spec
        if let addT = spec["addTags"] as? [String], !addT.isEmpty {
            normalizedSpec["addTags"] = addT.map { extendedMeta.canonicalTag($0) }.filter { !$0.isEmpty }
        }
        let specCopy = normalizedSpec

        guard let outcome = await runSerializedWriteAsync(
            operation: { handle, jdir in
                handle.updateItems(ids: ids, spec: specCopy, journalDir: jdir)
            }
        ) else { return false }

        if outcome.ok {
            if let successToast, !successToast.isEmpty {
                showToast(successToast)
            }
            return true
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.toast.write_denied", fallback: "写入被拒绝"))
            return false
        }
    }

    @discardableResult
    func batchRemoveTags(_ tags: [String]) async -> Bool {
        let clean = Self.dedupTrimmedTags(tags)
        let ids = selectedItemIds()
        guard !ids.isEmpty, !clean.isEmpty else { return false }
        let label = clean.map { "#\($0)" }.joined(separator: ", ")
        return await updateItemsAsync(
            ids: ids,
            spec: ["removeTags": clean],
            successToast: TroveL10n.f("batchops.s2.batch.removed_tags", fallback: "已从 %lld 项移除标签 %@", ids.count, label)
        )
    }

    @discardableResult
    func batchRemoveFromFolders(_ folderIds: [String]) async -> Bool {
        let clean = Self.dedupTrimmedIds(folderIds)
        let ids = selectedItemIds()
        guard !ids.isEmpty, !clean.isEmpty else { return false }
        return await updateItemsAsync(
            ids: ids,
            spec: ["removeFolders": clean],
            successToast: TroveL10n.f("batchops.s2.batch.removed_from_folders", fallback: "已将 %lld 项移出所选文件夹", ids.count)
        )
    }

    @discardableResult
    func batchUpdateAnnotation(_ text: String) async -> Bool {
        let ids = selectedItemIds()
        guard !ids.isEmpty else { return false }
        if ids.count == 1 {
            inspector.annotationDraft = text
            if var det = inspector.selectedDetail {
                det["annotation"] = text
                inspector.selectedDetail = det
            }
        }
        let toast = text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? TroveL10n.f("batchops.s2.batch.cleared_annotations", fallback: "已清空 %lld 项注释", ids.count)
            : TroveL10n.f("batchops.s2.batch.updated_annotations", fallback: "已批量更新 %lld 项注释", ids.count)
        return await updateItemsAsync(
            ids: ids,
            spec: ["annotation": text],
            successToast: toast
        )
    }

    @discardableResult
    func updateSelectedURL(_ url: String) async -> Bool {
        let ids = selectedItemIds()
        guard !ids.isEmpty else { return false }
        let clean = url.trimmingCharacters(in: .whitespacesAndNewlines)
        if ids.count == 1 {
            inspector.urlDraft = clean
            if var det = inspector.selectedDetail {
                det["url"] = clean
                inspector.selectedDetail = det
            }
        }
        let toast = clean.isEmpty
            ? TroveL10n.t("batchops.s2.batch.cleared_url", fallback: "已清空来源链接")
            : TroveL10n.t("batchops.s2.batch.updated_url", fallback: "已更新来源链接")
        return await updateItemsAsync(
            ids: ids,
            spec: ["url": clean],
            successToast: toast
        )
    }

    private struct RenameSourceItem: Sendable {
        let id: String
        let name: String
        let ext: String
        let dateStr: String
        let camera: String
        let dims: String
        let folder: String
        let parentDirCanonical: String
    }

    private nonisolated static func sanitizeFilenameToken(_ raw: String) -> String {
        let cleaned = raw
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: "\\", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned
    }

    private nonisolated static func renderMetadataTokens(
        in text: String,
        item: RenameSourceItem
    ) -> String {
        text
            .replacingOccurrences(of: "{date}", with: item.dateStr)
            .replacingOccurrences(of: "{camera}", with: item.camera)
            .replacingOccurrences(of: "{w}x{h}", with: item.dims)
            .replacingOccurrences(of: "{folder}", with: item.folder)
            .replacingOccurrences(of: "{ext}", with: item.ext)
    }

    private nonisolated static func computeLocalBatchRenameRows(
        items: [RenameSourceItem],
        request: BatchRenameRequest,
        checkDiskCollisions: Bool
    ) -> [BatchRenamePreviewRow] {
        var compiledRegex: NSRegularExpression? = nil
        var regexError: String? = nil
        if request.useRegex && !request.findText.isEmpty {
            let opts: NSRegularExpression.Options = request.caseSensitive ? [] : [.caseInsensitive]
            do {
                compiledRegex = try NSRegularExpression(pattern: request.findText, options: opts)
            } catch {
                regexError = TroveL10n.f("batchops.s2.rename.invalid_regex", fallback: "正则表达式无效：%@", error.localizedDescription)
            }
        }

        let digits = max(1, min(8, request.digits))
        var seenDiskTargets = Set<String>()
        var rows: [BatchRenamePreviewRow] = []
        rows.reserveCapacity(items.count)

        for (index, item) in items.enumerated() {
            var base = item.name
            var conflict: String? = nil

            if let regexError {
                conflict = regexError
            } else if !request.findText.isEmpty {
                if let regex = compiledRegex {
                    let fullRange = NSRange(base.startIndex..., in: base)
                    base = regex.stringByReplacingMatches(
                        in: base,
                        options: [],
                        range: fullRange,
                        withTemplate: request.replaceText
                    )
                } else {
                    let cmpOpts: String.CompareOptions = request.caseSensitive ? [] : [.caseInsensitive]
                    base = base.replacingOccurrences(of: request.findText, with: request.replaceText, options: cmpOpts)
                }
            }

            let resolvedPrefix = renderMetadataTokens(in: request.prefix, item: item)
            let resolvedSuffix = renderMetadataTokens(in: request.suffix, item: item)
            var candidate = "\(resolvedPrefix)\(base)\(resolvedSuffix)"

            if request.mode == .sequenceTemplate || request.enableNumbering {
                let seqNum = request.startNumber + index
                let padded = String(format: "%0*d", digits, seqNum)
                let tpl = request.template.trimmingCharacters(in: .whitespacesAndNewlines)
                if tpl.isEmpty {
                    candidate = "\(candidate)_\(padded)"
                } else {
                    var rendered = renderMetadataTokens(
                        in: tpl
                            .replacingOccurrences(of: "{name}", with: candidate)
                            .replacingOccurrences(of: "{n}", with: padded),
                        item: item
                    )
                    if request.enableNumbering && request.mode != .sequenceTemplate && !tpl.contains("{n}") {
                        rendered += "_\(padded)"
                    }
                    candidate = rendered
                }
            }

            candidate = request.caseTransform.apply(to: candidate)

            let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
            if conflict == nil {
                if trimmed.isEmpty {
                    conflict = TroveL10n.t("batchops.s2.rename.conflict.empty", fallback: "新名称不能为空")
                } else if trimmed == "." || trimmed == ".." {
                    conflict = TroveL10n.t("batchops.s2.rename.conflict.dots", fallback: "新名称不能为 . 或 ..")
                } else if trimmed.contains("/") || trimmed.contains("\\") || trimmed.contains(":") || trimmed.contains("\0") {
                    conflict = TroveL10n.t("batchops.s2.rename.conflict.invalid_chars", fallback: "名称不能包含路径分隔符或冒号")
                } else if trimmed.count > 200 {
                    conflict = TroveL10n.t("batchops.s2.rename.conflict.too_long", fallback: "名称过长（最多 200 字符）")
                } else if checkDiskCollisions {
                    let dirKey = item.parentDirCanonical.lowercased()
                    let key = "\(dirKey)/\(trimmed.lowercased()).\(item.ext.lowercased())"
                    if !seenDiskTargets.insert(key).inserted {
                        conflict = TroveL10n.t("batchops.s2.rename.conflict.disk_collision", fallback: "同目录下磁盘文件名冲突")
                    }
                }
            }

            let changed = (trimmed != item.name)
            rows.append(BatchRenamePreviewRow(
                id: item.id,
                oldName: item.name,
                newName: trimmed,
                ext: item.ext,
                changed: changed,
                conflict: conflict
            ))
        }

        return rows
    }

    func previewBatchRename(
        ids: [String],
        request: BatchRenameRequest,
        maxPreviewCount: Int? = nil
    ) async -> [BatchRenamePreviewRow] {
        guard let lib = libHandle, !ids.isEmpty else { return [] }
        let targetIds = (maxPreviewCount != nil && maxPreviewCount! > 0 && ids.count > maxPreviewCount!)
            ? Array(ids.prefix(maxPreviewCount!))
            : ids
        let isInPlace = (libraryKind == .inPlaceFolder)
        let effectiveRenameDisk = isInPlace && request.renameDiskFile
        let folderNameMap = Dictionary(
            flatFolders.map { ($0.id, $0.name) },
            uniquingKeysWith: { first, _ in first }
        )
        let cachedIndexMap: [String: UInt32]? = (itemIdToIndexRev == lib.rev) ? itemIdToIndexCache : nil
        let needsExif = request.template.contains("{camera}")
            || request.template.contains("{date}")
            || request.prefix.contains("{camera}")
            || request.suffix.contains("{camera}")
            || request.prefix.contains("{date}")
            || request.suffix.contains("{date}")

        let detached = Task.detached(priority: .userInitiated) { () -> [BatchRenamePreviewRow] in
            let indexMap: [String: UInt32]
            if let cachedIndexMap {
                indexMap = cachedIndexMap
            } else {
                let allIds = lib.allItemIds()
                var built: [String: UInt32] = [:]
                built.reserveCapacity(allIds.count)
                for (i, iid) in allIds.enumerated() where !iid.isEmpty {
                    built[iid] = UInt32(i)
                }
                indexMap = built
            }

            let df = DateFormatter()
            df.dateFormat = "yyyyMMdd"

            var orderedItems: [RenameSourceItem] = []
            orderedItems.reserveCapacity(targetIds.count)
            for (pos, iid) in targetIds.enumerated() {
                if (pos & 0x3F) == 0 && Task.isCancelled { return [] }
                guard let idx = indexMap[iid],
                      let brief = lib.itemBrief(itemIdx: idx)
                else { continue }
                let exif = needsExif ? lib.itemExif(itemIdx: idx) : nil
                let tsMs = exif?.takenAtMs ?? brief.btime ?? brief.mtime ?? 0
                let tsSec = tsMs > 10_000_000_000 ? Double(tsMs) / 1000.0 : Double(tsMs)
                let dateStr = tsSec > 0 ? df.string(from: Date(timeIntervalSince1970: tsSec)) : df.string(from: Date())
                let camera = Self.sanitizeFilenameToken(exif?.camera ?? "")
                let w = Int((brief.width ?? 0).rounded())
                let h = Int((brief.height ?? 0).rounded())
                let dims = (w > 0 && h > 0) ? "\(w)x\(h)" : ""
                let firstFolder = brief.folders.first.flatMap { folderNameMap[$0] } ?? ""
                let parentDirCanon: String
                if effectiveRenameDisk {
                    let origPath = lib.originalPath(itemIdx: idx) ?? brief.path ?? ""
                    parentDirCanon = origPath.isEmpty
                        ? ""
                        : ImportPipelineController.canonicalNormalizedPath(
                            URL(fileURLWithPath: origPath).deletingLastPathComponent()
                        )
                } else {
                    parentDirCanon = ""
                }
                orderedItems.append(RenameSourceItem(
                    id: iid,
                    name: brief.name,
                    ext: brief.ext,
                    dateStr: dateStr,
                    camera: camera,
                    dims: dims,
                    folder: Self.sanitizeFilenameToken(firstFolder),
                    parentDirCanonical: parentDirCanon
                ))
            }
            guard !orderedItems.isEmpty, !Task.isCancelled else { return [] }

            var rows = Self.computeLocalBatchRenameRows(
                items: orderedItems,
                request: request,
                checkDiskCollisions: effectiveRenameDisk
            )
            let validPairs: [(String, String)] = rows.compactMap { row in
                guard row.changed && row.isValid else { return nil }
                return (row.id, row.newName)
            }
            guard !validPairs.isEmpty, !Task.isCancelled else { return rows }

            // Also run Rust `rename.batch` dry_run=true to merge backend validation / conflict checks.
            if let dryRes = lib.previewRenameBatch(pairs: validPairs, renameDisk: effectiveRenameDisk, journalDir: nil),
               (dryRes["status"] as? String) == "success",
               let data = dryRes["data"] as? [String: Any]
            {
                var rustConflicts: [String: String] = [:]
                if let failedArr = data["failed"] as? [[String: Any]] {
                    for entry in failedArr {
                        if let iid = entry["id"] as? String,
                           let reason = (entry["reason"] as? String) ?? (entry["error"] as? String),
                           !reason.isEmpty
                        {
                            rustConflicts[iid] = reason
                        }
                    }
                }
                if let previewItems = data["items"] as? [[String: Any]] {
                    for entry in previewItems {
                        guard let iid = entry["id"] as? String else { continue }
                        let okFlag = (entry["ok"] as? Bool) ?? true
                        let reason = (entry["reason"] as? String)
                            ?? (entry["conflict"] as? String)
                            ?? (entry["error"] as? String)
                        if !okFlag, let reason, !reason.isEmpty {
                            rustConflicts[iid] = reason
                        } else if let reason, !reason.isEmpty, (entry["changed"] as? Bool) != false {
                            rustConflicts[iid] = reason
                        }
                    }
                }
                if !rustConflicts.isEmpty {
                    rows = rows.map { row in
                        if row.conflict == nil, let rc = rustConflicts[row.id] {
                            return BatchRenamePreviewRow(
                                id: row.id,
                                oldName: row.oldName,
                                newName: row.newName,
                                ext: row.ext,
                                changed: row.changed,
                                conflict: rc
                            )
                        }
                        return row
                    }
                }
            }
            return rows
        }
        let rows = await withTaskCancellationHandler {
            await detached.value
        } onCancel: {
            detached.cancel()
        }
        guard libHandle === lib, !Task.isCancelled else { return [] }
        return rows
    }

    @discardableResult
    func executeBatchRename(
        ids: [String],
        request: BatchRenameRequest
    ) async -> Bool {
        guard libHandle != nil else { return false }
        guard guardWritableForLibraryMutation() else { return false }
        guard !ids.isEmpty else { return false }

        let rows = await previewBatchRename(ids: ids, request: request)
        let validChanged = rows.filter { $0.changed && $0.isValid }
        if validChanged.isEmpty {
            if let firstConflict = rows.compactMap(\.conflict).first {
                showToast(TroveL10n.f("batchops.s2.rename.validation_failed", fallback: "批量重命名校验失败：%@", firstConflict))
            } else {
                showToast(TroveL10n.t("batchops.s2.rename.nothing_to_rename", fallback: "没有需要重命名的条目"))
            }
            return false
        }

        let isInPlace = (libraryKind == .inPlaceFolder)
        let effectiveRenameDisk = isInPlace && request.renameDiskFile
        let pairs: [(String, String)] = validChanged.map { ($0.id, $0.newName) }

        guard let outcome = await runSerializedWriteAsync(
            rebindMediaIndices: true,
            operation: { handle, jdir in
                handle.executeRenameBatch(pairs: pairs, renameDisk: effectiveRenameDisk, journalDir: jdir)
            }
        ) else { return false }

        if outcome.ok {
            let data = outcome.response?["data"] as? [String: Any]
            let renamedCount = (data?["renamed"] as? NSNumber)?.intValue ?? pairs.count
            let failedArr = (data?["failed"] as? [Any]) ?? []
            for (iid, _) in pairs {
                mediaPipeline?.invalidateItem(itemId: iid)
            }
            if renamedCount > 0 {
                let aliasOnly = (isInPlace && !effectiveRenameDisk)
                if failedArr.isEmpty {
                    showToast(
                        aliasOnly
                            ? TroveL10n.f("batchops.s2.rename.done_alias", fallback: "已批量重命名 %lld 项（仅改显示标题，可用 ⌘Z 撤销）", renamedCount)
                            : TroveL10n.f("batchops.s2.rename.done", fallback: "已批量重命名 %lld 项（可用 ⌘Z 撤销）", renamedCount)
                    )
                } else {
                    showToast(
                        aliasOnly
                            ? TroveL10n.f("batchops.s2.rename.done_skipped_alias", fallback: "已批量重命名 %lld 项，跳过 %lld 项（仅改显示标题，可用 ⌘Z 撤销）", renamedCount, failedArr.count)
                            : TroveL10n.f("batchops.s2.rename.done_skipped", fallback: "已批量重命名 %lld 项，跳过 %lld 项（可用 ⌘Z 撤销）", renamedCount, failedArr.count)
                    )
                }
                return true
            } else {
                showToast(TroveL10n.t("batchops.s2.rename.none_renamed", fallback: "未重命名任何条目"))
                return false
            }
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.rename.failed", fallback: "批量重命名失败"))
            return false
        }
    }

    // MARK: - Smart Folders & Folder Organization

    @discardableResult
    func saveSmartFolder(
        editingId: String?,
        name: String,
        conditions: [SmartFolderConditionGroup],
        icon: String = "",
        iconColor: String = ""
    ) async -> Bool {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else {
            showToast(TroveL10n.t("batchops.s2.sf.enter_name", fallback: "请输入智能文件夹名称"))
            return false
        }
        let nonEmptyGroups = conditions.filter { !$0.rules.isEmpty }
        guard !nonEmptyGroups.isEmpty else {
            showToast(TroveL10n.t("batchops.s2.sf.add_condition", fallback: "请至少添加一条筛选条件"))
            return false
        }
        let condsJSON = nonEmptyGroups.map { $0.toJSONObject() }
        let editingClean = editingId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let isEditing = (editingClean?.isEmpty == false)

        let shouldRefreshQuery: Bool = {
            if let sfid = editingClean, case .smartFolder(let cur) = scope {
                return cur == sfid
            }
            return false
        }()

        guard let outcome = await runSerializedWriteAsync(
            refreshQuery: shouldRefreshQuery,
            operation: { handle, jdir in
                if let sfid = editingClean, !sfid.isEmpty {
                    var patch: [String: Any] = [
                        "name": cleanName,
                        "conditions": condsJSON,
                    ]
                    if !icon.isEmpty { patch["icon"] = icon }
                    if !iconColor.isEmpty { patch["iconColor"] = iconColor }
                    return handle.updateSmartFolder(id: sfid, patch: patch, journalDir: jdir)
                } else {
                    return handle.createSmartFolder(
                        name: cleanName,
                        conditions: condsJSON,
                        icon: icon,
                        iconColor: iconColor,
                        journalDir: jdir
                    )
                }
            }
        ) else { return false }

        if outcome.ok {
            showToast(
                isEditing
                    ? TroveL10n.f("batchops.s2.sf.updated", fallback: "已更新智能文件夹「%@」", cleanName)
                    : TroveL10n.f("batchops.s2.sf.created", fallback: "已新建智能文件夹「%@」", cleanName)
            )
            return true
        } else {
            showToast(
                outcome.errorMessage ?? (
                    isEditing
                        ? TroveL10n.t("batchops.s2.sf.update_failed", fallback: "更新智能文件夹失败")
                        : TroveL10n.t("batchops.s2.sf.create_failed", fallback: "新建智能文件夹失败")
                )
            )
            return false
        }
    }

    @discardableResult
    func deleteSmartFolder(id: String) async -> Bool {
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return false }

        let isCurrentScope: Bool = {
            if case .smartFolder(let cur) = scope { return cur == cleanId }
            return false
        }()

        guard let outcome = await runSerializedWriteAsync(
            refreshQuery: !isCurrentScope,
            operation: { handle, jdir in
                handle.deleteSmartFolder(id: cleanId, journalDir: jdir)
            }
        ) else { return false }

        if outcome.ok {
            if isCurrentScope {
                setScope(.all)
            }
            showToast(TroveL10n.t("batchops.s2.sf.deleted", fallback: "已删除智能文件夹（可用 ⌘Z 撤销）"))
            return true
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.sf.delete_failed", fallback: "删除智能文件夹失败"))
            return false
        }
    }

    @discardableResult
    func moveFolder(id: String, newParentId: String?, index: Int? = nil) async -> Bool {
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return false }
        if libraryKind == .inPlaceFolder,
           flatFolders.first(where: { $0.id == cleanId })?.isPhysicalFS == true
        {
            showToast(TroveL10n.t("batchops.s2.folder.inplace_readonly_move", fallback: "原位模式下磁盘物理目录为只读镜像，请在 Finder 中移动"))
            return false
        }
        let targetParent = newParentId?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let targetParent, !targetParent.isEmpty {
            if targetParent == cleanId {
                showToast(TroveL10n.t("batchops.s2.folder.move_into_self", fallback: "不能将文件夹移入自身"))
                return false
            }
            if libraryKind == .inPlaceFolder,
               flatFolders.first(where: { $0.id == targetParent })?.isPhysicalFS == true
            {
                showToast(TroveL10n.t("batchops.s2.folder.virtual_into_physical", fallback: "不能将虚拟合集移入只读磁盘物理目录"))
                return false
            }
        }

        guard let outcome = await runSerializedWriteAsync(
            refreshQuery: false,
            operation: { handle, jdir in
                handle.moveFolder(
                    id: cleanId,
                    newParentId: (targetParent?.isEmpty == false) ? targetParent : nil,
                    index: index,
                    journalDir: jdir
                )
            }
        ) else { return false }

        if outcome.ok {
            showToast(TroveL10n.t("batchops.s2.folder.moved", fallback: "已移动文件夹（可用 ⌘Z 撤销）"))
            return true
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.folder.move_failed", fallback: "移动文件夹失败"))
            return false
        }
    }

    @discardableResult
    func reorderFolders(parentId: String?, orderedIds: [String]) async -> Bool {
        let cleanOrder = Self.dedupTrimmedIds(orderedIds)
        guard !cleanOrder.isEmpty else { return false }
        if libraryKind == .inPlaceFolder {
            let physicalSet = Set(flatFolders.filter(\.isPhysicalFS).map(\.id))
            if cleanOrder.contains(where: { physicalSet.contains($0) }) {
                showToast(TroveL10n.t("batchops.s2.folder.inplace_no_reorder", fallback: "原位模式下磁盘物理目录按文件系统排序，不支持手动重排"))
                return false
            }
        }
        let cleanParent = parentId?.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let outcome = await runSerializedWriteAsync(
            refreshQuery: false,
            operation: { handle, jdir in
                handle.sortFolders(
                    parentId: (cleanParent?.isEmpty == false) ? cleanParent : nil,
                    orderedIds: cleanOrder,
                    journalDir: jdir
                )
            }
        ) else { return false }

        if outcome.ok {
            showToast(TroveL10n.t("batchops.s2.folder.order_updated", fallback: "已更新文件夹顺序"))
            return true
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.folder.reorder_failed", fallback: "重排文件夹顺序失败"))
            return false
        }
    }

    @discardableResult
    func setFolderOrderBy(id: String, orderBy: String, increasing: Bool) async -> Bool {
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanOrder = orderBy.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard !cleanId.isEmpty, !cleanOrder.isEmpty else { return false }

        guard let outcome = await runSerializedWriteAsync(
            refreshQuery: false,
            operation: { handle, jdir in
                handle.setFolderOrderBy(
                    id: cleanId,
                    orderBy: cleanOrder,
                    increasing: increasing,
                    journalDir: jdir
                )
            }
        ) else { return false }

        if outcome.ok {
            let label = FolderOrderByOption(rawValue: cleanOrder)?.label ?? cleanOrder
            let dir = increasing
                ? TroveL10n.t("batchops.s2.sort.asc", fallback: "升序")
                : TroveL10n.t("batchops.s2.sort.desc", fallback: "降序")
            showToast(TroveL10n.f("batchops.s2.folder.order_by_set", fallback: "已设置文件夹排序：%@（%@）", label, dir))
            return true
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.folder.order_by_failed", fallback: "设置文件夹排序失败"))
            return false
        }
    }

    // MARK: - Trash Empty, Missing Relink & Library Snapshot

    @discardableResult
    func emptyTrash(ids: [String]? = nil) async -> Bool {
        if libraryKind == .inPlaceFolder {
            showToast(TroveL10n.t("batchops.s2.trash.inplace_forbidden", fallback: "原位模式禁止清空废纸篓：请选中隐藏素材后选择「移至 macOS 系统废纸篓」"))
            return false
        }
        guard libHandle != nil else { return false }
        guard guardWritableForLibraryMutation() else { return false }

        let targetIds: [String]?
        if let ids {
            let clean = Self.dedupTrimmedIds(ids)
            guard !clean.isEmpty else {
                showToast(TroveL10n.t("batchops.s2.trash.none_to_clear", fallback: "没有可清理的废纸篓条目"))
                return false
            }
            targetIds = clean
        } else {
            targetIds = nil
        }
        guard let outcome = await runSerializedWriteAsync(
            rebindMediaIndices: true,
            operation: { handle, jdir in
                handle.emptyTrash(ids: targetIds, journalDir: jdir)
            }
        ) else { return false }

        if outcome.ok {
            if scope == .trash {
                clearSelection()
            }
            let data = outcome.response?["data"] as? [String: Any]
            let removed = (data?["removed"] as? NSNumber)?.intValue ?? 0
            if removed > 0 {
                showToast(TroveL10n.f("batchops.s2.trash.emptied_quarantined", fallback: "已清空废纸篓（%lld 项已移至库外安全隔离区）", removed))
            } else {
                showToast(TroveL10n.t("batchops.s2.trash.already_empty", fallback: "废纸篓已经是空的"))
            }
            return true
        } else {
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.trash.empty_failed", fallback: "清空废纸篓失败"))
            return false
        }
    }

    func missingItems() -> [MissingItemEntry] {
        guard let lib = libHandle,
              let qh = lib.runQueryV2(sort: "btime_desc", missing: true)
        else { return [] }

        var out: [MissingItemEntry] = []
        out.reserveCapacity(qh.total)
        for p in 0..<qh.total {
            guard let idx = qh.itemIdx(at: p),
                  let brief = lib.itemBrief(itemIdx: idx)
            else { continue }
            let expectedPath = brief.path ?? lib.originalPath(itemIdx: idx) ?? ""
            out.append(MissingItemEntry(
                id: brief.id,
                itemIdx: idx,
                name: brief.name,
                ext: brief.ext,
                expectedPath: expectedPath,
                size: brief.size ?? 0
            ))
        }
        return out
    }

    func loadMissingItemsAsync() async -> [MissingItemEntry] {
        guard let lib = libHandle else { return [] }
        let detached = Task.detached(priority: .userInitiated) { () -> [MissingItemEntry] in
            guard let qh = lib.runQueryV2(sort: "btime_desc", missing: true) else { return [] }
            var out: [MissingItemEntry] = []
            out.reserveCapacity(qh.total)
            for p in 0..<qh.total {
                if (p & 0x3F) == 0 && Task.isCancelled { return [] }
                guard let idx = qh.itemIdx(at: p),
                      let brief = lib.itemBrief(itemIdx: idx)
                else { continue }
                let expectedPath = brief.path ?? lib.originalPath(itemIdx: idx) ?? ""
                out.append(MissingItemEntry(
                    id: brief.id,
                    itemIdx: idx,
                    name: brief.name,
                    ext: brief.ext,
                    expectedPath: expectedPath,
                    size: brief.size ?? 0
                ))
            }
            return out
        }
        let entries = await withTaskCancellationHandler {
            await detached.value
        } onCancel: {
            detached.cancel()
        }
        guard libHandle === lib, !Task.isCancelled else { return [] }
        return entries
    }

    @discardableResult
    func relinkMissingItem(itemId: String, newFileURL: URL) async -> MissingRelinkResult {
        let cleanId = itemId.trimmingCharacters(in: .whitespacesAndNewlines)
        let stdPath = newFileURL.standardizedFileURL.path

        guard libHandle != nil else {
            return MissingRelinkResult(
                itemId: cleanId,
                newPath: stdPath,
                succeeded: false,
                message: TroveL10n.t("batchops.s2.err.no_library_open", fallback: "尚未打开资源库")
            )
        }
        guard libraryKind != .eagleLegacy else {
            let msg = TroveL10n.t("batchops.s2.relink.eagle_unsupported", fallback: "Eagle 兼容库暂不支持缺失文件重定位（迁移为 .trovelib 后可用）")
            showToast(msg)
            return MissingRelinkResult(itemId: cleanId, newPath: stdPath, succeeded: false, message: msg)
        }
        guard guardWritableForLibraryMutation() else {
            return MissingRelinkResult(itemId: cleanId, newPath: stdPath, succeeded: false, message: readOnlyReasonMessage)
        }
        guard FileManager.default.fileExists(atPath: stdPath) else {
            let msg = TroveL10n.t("batchops.s2.relink.target_missing", fallback: "所选目标文件不存在")
            showToast(msg)
            return MissingRelinkResult(itemId: cleanId, newPath: stdPath, succeeded: false, message: msg)
        }

        guard let outcome = await runSerializedWriteAsync(
            rebindMediaIndices: true,
            operation: { handle, jdir in
                handle.relinkMissingItem(id: cleanId, newPath: stdPath, journalDir: jdir)
            }
        ) else {
            return MissingRelinkResult(
                itemId: cleanId,
                newPath: stdPath,
                succeeded: false,
                message: TroveL10n.t("batchops.s2.relink.cancelled", fallback: "重定位请求被取消")
            )
        }

        if outcome.ok {
            mediaPipeline?.invalidateItem(itemId: cleanId)
            showToast(TroveL10n.t("batchops.s2.relink.done", fallback: "已重新关联缺失文件"))
            return MissingRelinkResult(itemId: cleanId, newPath: stdPath, succeeded: true, message: nil)
        } else {
            let msg = outcome.errorMessage ?? TroveL10n.t("batchops.s2.relink.failed", fallback: "重定位缺失文件失败")
            showToast(msg)
            return MissingRelinkResult(itemId: cleanId, newPath: stdPath, succeeded: false, message: msg)
        }
    }

    private nonisolated static func scanAutoRelinkMatches(
        in scanRoot: URL,
        entries: [MissingItemEntry]
    ) -> [(itemId: String, newPath: String)] {
        struct CandidateFile {
            let url: URL
            let extLower: String
            let size: Int64
        }

        let fm = FileManager.default
        var byFilename: [String: [CandidateFile]] = [:]
        var byAssetIdPrefix: [String: [CandidateFile]] = [:]

        if let enumerator = fm.enumerator(
            at: scanRoot,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) {
            while let rawObj = enumerator.nextObject() {
                guard let url = rawObj as? URL else { continue }
                let vals = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
                guard vals?.isRegularFile == true else { continue }
                let stdURL = url.standardizedFileURL
                let fileNameLow = stdURL.lastPathComponent.lowercased()
                let extLow = stdURL.pathExtension.lowercased()
                let sz = Int64(vals?.fileSize ?? 0)
                let cand = CandidateFile(url: stdURL, extLower: extLow, size: sz)
                byFilename[fileNameLow, default: []].append(cand)
                if let sepRange = fileNameLow.range(of: "__") {
                    let prefix = String(fileNameLow[..<sepRange.lowerBound])
                    if !prefix.isEmpty {
                        byAssetIdPrefix[prefix, default: []].append(cand)
                    }
                }
            }
        }

        func pickBestCandidate(from candidates: [CandidateFile], entry: MissingItemEntry) -> String? {
            guard !candidates.isEmpty else { return nil }
            let entryExtLow = entry.ext.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let extPool: [CandidateFile] = entryExtLow.isEmpty
                ? candidates
                : candidates.filter { $0.extLower == entryExtLow }
            guard !extPool.isEmpty else { return nil }

            let expectedParentLow: String = {
                guard !entry.expectedPath.isEmpty else { return "" }
                return URL(fileURLWithPath: entry.expectedPath)
                    .deletingLastPathComponent()
                    .lastPathComponent
                    .lowercased()
            }()

            func disambiguateByParent(_ pool: [CandidateFile]) -> String? {
                if pool.count == 1 { return pool[0].url.path }
                guard !expectedParentLow.isEmpty else { return nil }
                let parentHits = pool.filter {
                    $0.url.deletingLastPathComponent().lastPathComponent.lowercased() == expectedParentLow
                }
                return parentHits.count == 1 ? parentHits[0].url.path : nil
            }

            // When the original file size is known, strictly verify size equality to prevent
            // relinking to an unrelated file that happens to share the same filename (e.g. IMG_0001.JPG).
            if entry.size > 0 {
                let sizeMatched = extPool.filter { $0.size == entry.size }
                guard !sizeMatched.isEmpty else { return nil }
                return disambiguateByParent(sizeMatched)
            }

            return disambiguateByParent(extPool)
        }

        var resolved: [(String, String)] = []
        resolved.reserveCapacity(entries.count)
        for entry in entries {
            var candidateNames: [String] = []
            func appendName(_ raw: String) {
                let low = raw.lowercased()
                if !low.isEmpty && !candidateNames.contains(low) {
                    candidateNames.append(low)
                }
            }

            if !entry.expectedPath.isEmpty {
                appendName(URL(fileURLWithPath: entry.expectedPath).lastPathComponent)
            }
            if !entry.name.isEmpty {
                let origName = entry.ext.isEmpty ? entry.name : "\(entry.name).\(entry.ext)"
                appendName(origName)
                if !entry.id.isEmpty {
                    appendName("\(entry.id)__\(origName)")
                }
            }

            var pickedPath: String? = nil
            for fname in candidateNames {
                if let candidates = byFilename[fname],
                   let picked = pickBestCandidate(from: candidates, entry: entry)
                {
                    pickedPath = picked
                    break
                }
            }

            if pickedPath == nil, !entry.id.isEmpty,
               let idCandidates = byAssetIdPrefix[entry.id.lowercased()],
               let picked = pickBestCandidate(from: idCandidates, entry: entry)
            {
                pickedPath = picked
            }

            if let pickedPath {
                resolved.append((entry.id, pickedPath))
            }
        }
        return resolved
    }

    func autoRelinkMissingItems(in directoryURL: URL) async -> (relinked: Int, remaining: Int) {
        guard let lib = libHandle else { return (0, 0) }
        guard libraryKind != .eagleLegacy else {
            showToast(TroveL10n.t("batchops.s2.relink.auto_eagle_unsupported", fallback: "Eagle 兼容库暂不支持缺失文件自动重定位（迁移为 .trovelib 后可用）"))
            return (0, missingCount)
        }
        guard guardWritableForLibraryMutation() else { return (0, missingCount) }

        let entries = await loadMissingItemsAsync()
        guard libHandle === lib else { return (0, 0) }
        guard !entries.isEmpty else {
            showToast(TroveL10n.t("batchops.s2.relink.no_missing", fallback: "当前没有缺失文件"))
            return (0, 0)
        }

        let scanRoot = directoryURL.standardizedFileURL
        let matches: [(itemId: String, newPath: String)] = await Task.detached(priority: .userInitiated) {
            Self.scanAutoRelinkMatches(in: scanRoot, entries: entries)
        }.value

        guard libHandle === lib else { return (0, entries.count) }
        guard !matches.isEmpty else {
            showToast(TroveL10n.t("batchops.s2.relink.no_matches_in_dir", fallback: "在所选目录中未匹配到缺失文件"))
            return (0, entries.count)
        }

        let jdir = journalDir
        let pathSnap = libraryPath
        let watcher = libraryWatcher
        let wq = writeQueue
        let isCloudManaged = (libraryKind == .troveManaged && isICloudLibrary && !pathSnap.isEmpty)
        let leaseMgr = cloudSoftLease

        watcher?.markSelfWrite()
        let batchRes: (relinkedIds: [String], summary: [String: Any]?) =
            await withCheckedContinuation { cont in
                wq.async {
                    watcher?.markSelfWrite()
                    var okIds: [String] = []
                    for (iid, newPath) in matches {
                        let r = lib.relinkMissingItem(id: iid, newPath: newPath, journalDir: jdir)
                        if (r?["status"] as? String) == "success" {
                            okIds.append(iid)
                        }
                    }
                    if !okIds.isEmpty && isCloudManaged {
                        leaseMgr.noteLocalMutation(libraryURL: URL(fileURLWithPath: pathSnap))
                    }
                    watcher?.markSelfWrite()
                    let sum = !okIds.isEmpty ? lib.summaryDict() : nil
                    cont.resume(returning: (okIds, sum))
                }
            }

        guard libHandle === lib else { return (batchRes.relinkedIds.count, max(0, entries.count - batchRes.relinkedIds.count)) }

        if !batchRes.relinkedIds.isEmpty {
            for iid in batchRes.relinkedIds {
                mediaPipeline?.invalidateItem(itemId: iid)
            }
            mediaPipeline?.rebindItemIndices(lib: lib)
            if let sum = batchRes.summary {
                applySummaryDict(sum, fallbackPath: pathSnap, itemCount: lib.itemCount)
            } else {
                refreshSummary()
            }
            pendingScrollAnchor = wallView?.captureScrollAnchor()
            runQueryAndLayout()
            loadPrimaryInspector()
        }

        let relinked = batchRes.relinkedIds.count
        let remaining = max(0, entries.count - relinked)
        showToast(TroveL10n.f("batchops.s2.relink.auto_done", fallback: "自动重定位完成：成功 %lld 项，仍缺失 %lld 项", relinked, remaining))
        return (relinked, remaining)
    }

    func createLibrarySnapshot(destinationURL: URL) async -> LibrarySnapshotResult? {
        guard let lib = libHandle else {
            showToast(TroveL10n.t("batchops.s2.err.no_library_open", fallback: "尚未打开资源库"))
            return nil
        }
        guard libraryKind != .eagleLegacy else {
            showToast(TroveL10n.t("batchops.s2.snapshot.eagle_unsupported", fallback: "Eagle 兼容库暂不支持 SQLite 热快照（迁移为 .trovelib 后可用）"))
            return nil
        }

        let stdDst = destinationURL.standardizedFileURL
        if !libraryPath.isEmpty && ImportPipelineController.isSameOrInsideLibrary(stdDst, libraryPath: libraryPath) {
            showToast(TroveL10n.t("batchops.s2.snapshot.inside_library", fallback: "快照文件不能保存在当前资源库目录内"))
            return nil
        }

        let wq = writeQueue
        let dstPath = stdDst.path
        let rawRes: [String: Any]? = await withCheckedContinuation { cont in
            wq.async {
                let res = lib.createSnapshot(destinationPath: dstPath, journalDir: nil)
                cont.resume(returning: res)
            }
        }

        guard libHandle === lib else { return nil }

        if (rawRes?["status"] as? String) == "success",
           let d = rawRes?["data"] as? [String: Any]
        {
            let snap = LibrarySnapshotResult(
                path: (d["path"] as? String) ?? dstPath,
                bytes: (d["bytes"] as? NSNumber)?.uint64Value ?? 0,
                libraryId: (d["libraryId"] as? String) ?? (d["library_id"] as? String) ?? "",
                mode: (d["mode"] as? String) ?? libraryKind.rawValue
            )
            showToast(TroveL10n.f("batchops.s2.snapshot.created", fallback: "已创建一致性快照（%@）", TroveFormat.bytesU64(snap.bytes)))
            return snap
        } else {
            let msg = (rawRes?["message"] as? String) ?? TroveL10n.t("batchops.s2.snapshot.create_failed", fallback: "创建资源库快照失败")
            showToast(msg)
            return nil
        }
    }

    struct ManagedSnapshotEntry: Identifiable, Hashable, Sendable {
        let path: String
        let name: String
        let bytes: UInt64
        let mtimeMs: Int64

        var id: String { path }
    }

    func createManagedLibrarySnapshot() async -> LibrarySnapshotResult? {
        guard let lib = libHandle else {
            showToast(TroveL10n.t("batchops.s2.err.no_library_open", fallback: "尚未打开资源库"))
            return nil
        }
        guard libraryKind != .eagleLegacy else {
            showToast(TroveL10n.t("batchops.s2.snapshot.eagle_unsupported", fallback: "Eagle 兼容库暂不支持 SQLite 热快照（迁移为 .trovelib 后可用）"))
            return nil
        }
        let wq = writeQueue
        let rawRes: [String: Any]? = await withCheckedContinuation { cont in
            wq.async {
                let res = lib.runAction(name: "snapshot.create", params: [:], dryRun: false, journalDir: nil)
                cont.resume(returning: res)
            }
        }
        guard libHandle === lib else { return nil }
        if (rawRes?["status"] as? String) == "success",
           let d = rawRes?["data"] as? [String: Any]
        {
            let snap = LibrarySnapshotResult(
                path: (d["path"] as? String) ?? "",
                bytes: (d["bytes"] as? NSNumber)?.uint64Value ?? 0,
                libraryId: (d["libraryId"] as? String) ?? (d["library_id"] as? String) ?? "",
                mode: (d["mode"] as? String) ?? libraryKind.rawValue
            )
            showToast(TroveL10n.f("batchops.s2.snapshot.created", fallback: "已创建一致性快照（%@）", TroveFormat.bytesU64(snap.bytes)))
            return snap
        } else {
            let msg = (rawRes?["message"] as? String) ?? TroveL10n.t("batchops.s2.snapshot.create_failed", fallback: "创建资源库快照失败")
            showToast(msg, severity: .warning)
            return nil
        }
    }

    func runLibraryHealthCheck() async -> LibraryHealthCheckResult? {
        guard let lib = libHandle else {
            showToast(TroveL10n.t("batchops.s2.err.no_library_open", fallback: "尚未打开资源库"))
            return nil
        }
        guard libraryKind != .eagleLegacy else {
            showToast(TroveL10n.t("batchops.s2.health.eagle_unsupported", fallback: "Eagle 兼容库暂不支持 SQLite 健康体检（迁移为 .trovelib 后可用）"))
            return nil
        }
        let rawRes: [String: Any]? = await Task.detached(priority: .userInitiated) {
            lib.runAction(name: "library.health_check", params: [:], dryRun: false, journalDir: nil)
        }.value
        guard libHandle === lib else { return nil }
        if (rawRes?["status"] as? String) == "success",
           let d = rawRes?["data"] as? [String: Any]
        {
            let res = LibraryHealthCheckResult(
                ok: (d["ok"] as? NSNumber)?.boolValue ?? false,
                schemaVersion: (d["schemaVersion"] as? NSNumber)?.intValue ?? 0,
                quickCheckOk: (d["quickCheckOk"] as? NSNumber)?.boolValue ?? false,
                quickCheckMessages: (d["quickCheckMessages"] as? [String]) ?? [],
                foreignKeyViolations: (d["foreignKeyViolations"] as? NSNumber)?.intValue ?? 0,
                assetCount: (d["assetCount"] as? NSNumber)?.intValue ?? 0,
                missingAssets: (d["missingAssets"] as? NSNumber)?.intValue ?? 0,
                orphanMediaCount: (d["orphanMediaCount"] as? NSNumber)?.intValue ?? 0,
                dbSizeBytes: (d["dbSizeBytes"] as? NSNumber)?.uint64Value ?? 0,
                freelistBytes: (d["freelistBytes"] as? NSNumber)?.uint64Value ?? 0,
                syncConflictFiles: (d["syncConflictFiles"] as? [String]) ?? []
            )
            if res.ok {
                showToast(
                    TroveL10n.f("batchops.s2.health.passed", fallback: "数据库体检通过：%lld 项资产，%@", res.assetCount, TroveFormat.bytesU64(res.dbSizeBytes)),
                    severity: .success
                )
            } else {
                showToast(
                    TroveL10n.f(
                        "batchops.s2.health.issues_found",
                        fallback: "数据库体检发现异常（缺失 %lld / 外键错误 %lld / 冲突 %lld）",
                        res.missingAssets,
                        res.foreignKeyViolations,
                        res.syncConflictFiles.count
                    ),
                    severity: .warning
                )
            }
            return res
        } else {
            let msg = (rawRes?["message"] as? String) ?? TroveL10n.t("batchops.s2.health.failed", fallback: "执行数据库健康体检失败")
            showToast(msg, severity: .warning)
            return nil
        }
    }

    func compactManagedLibrary() async -> LibraryCompactResult? {
        guard let lib = libHandle else {
            showToast(TroveL10n.t("batchops.s2.err.no_library_open", fallback: "尚未打开资源库"))
            return nil
        }
        guard libraryKind != .eagleLegacy else {
            showToast(TroveL10n.t("batchops.s2.compact.eagle_unsupported", fallback: "Eagle 兼容库暂不支持数据库紧缩（迁移为 .trovelib 后可用）"))
            return nil
        }
        guard guardWritableForLibraryMutation() else { return nil }
        let wq = writeQueue
        let watcher = libraryWatcher
        watcher?.markSelfWrite()
        let rawRes: [String: Any]? = await withCheckedContinuation { cont in
            wq.async {
                watcher?.markSelfWrite()
                let res = lib.runAction(name: "library.compact", params: ["force": true], dryRun: false, journalDir: nil)
                watcher?.markSelfWrite()
                cont.resume(returning: res)
            }
        }
        guard libHandle === lib else { return nil }
        if (rawRes?["status"] as? String) == "success",
           let d = rawRes?["data"] as? [String: Any]
        {
            let res = LibraryCompactResult(
                beforeBytes: (d["beforeBytes"] as? NSNumber)?.uint64Value ?? 0,
                afterBytes: (d["afterBytes"] as? NSNumber)?.uint64Value ?? 0,
                freedBytes: (d["freedBytes"] as? NSNumber)?.uint64Value ?? 0,
                prunedUndoEntries: (d["prunedUndoEntries"] as? NSNumber)?.intValue ?? 0
            )
            showToast(
                TroveL10n.f(
                    "batchops.s2.compact.done",
                    fallback: "数据库紧缩完成：释放 %@（当前 %@）",
                    TroveFormat.bytesU64(res.freedBytes),
                    TroveFormat.bytesU64(res.afterBytes)
                ),
                severity: .success
            )
            return res
        } else {
            let msg = (rawRes?["message"] as? String) ?? TroveL10n.t("batchops.s2.compact.failed", fallback: "数据库紧缩失败")
            showToast(msg, severity: .warning)
            return nil
        }
    }

    func syncInPlaceXmpSidecars(direction: String = "both", ids: [String]? = nil) async -> XmpSyncResult? {
        guard let lib = libHandle else {
            showToast(TroveL10n.t("batchops.s2.err.no_library_open", fallback: "尚未打开资源库"))
            return nil
        }
        guard libraryKind == .inPlaceFolder && !isApplePhotosLibrary else {
            showToast(TroveL10n.t("batchops.s2.xmp.inplace_only", fallback: "XMP Sidecar 批量同步仅支持本地原位文件夹库"), severity: .warning)
            return nil
        }
        guard guardWritableForLibraryMutation() else { return nil }
        var params: [String: Any] = [
            "direction": direction,
            "force": true,
        ]
        if let ids, !ids.isEmpty {
            params["ids"] = ids
        }
        let paramsCopy = params
        let wq = writeQueue
        let rawRes: [String: Any]? = await withCheckedContinuation { cont in
            wq.async {
                let res = lib.runAction(name: "xmp.sync", params: paramsCopy, dryRun: false, journalDir: nil)
                cont.resume(returning: res)
            }
        }
        guard libHandle === lib else { return nil }
        if (rawRes?["status"] as? String) == "success",
           let d = rawRes?["data"] as? [String: Any]
        {
            let res = XmpSyncResult(
                direction: (d["direction"] as? String) ?? direction,
                scanned: (d["scanned"] as? NSNumber)?.intValue ?? 0,
                imported: (d["imported"] as? NSNumber)?.intValue ?? 0,
                exported: (d["exported"] as? NSNumber)?.intValue ?? 0,
                errors: (d["errors"] as? [String]) ?? []
            )
            if res.imported > 0 {
                reloadLibrary()
            }
            if res.errors.isEmpty {
                showToast(
                    TroveL10n.f("batchops.s2.xmp.sync_done", fallback: "XMP 同步完成：扫描 %lld 项，导入 %lld 项，写出 %lld 项", res.scanned, res.imported, res.exported),
                    severity: .success
                )
            } else {
                showToast(
                    TroveL10n.f("batchops.s2.xmp.sync_done_warnings", fallback: "XMP 同步完成（导入 %lld / 写出 %lld，%lld 项警告）", res.imported, res.exported, res.errors.count),
                    severity: .warning
                )
            }
            return res
        } else {
            let msg = (rawRes?["message"] as? String) ?? TroveL10n.t("batchops.s2.xmp.sync_failed", fallback: "XMP Sidecar 同步失败")
            showToast(msg, severity: .warning)
            return nil
        }
    }

    func materializeVirtualAsset(itemId: String, outDir: URL) async -> VirtualMaterializeResult? {
        guard let lib = libHandle else {
            showToast(TroveL10n.t("batchops.s2.err.no_library_open", fallback: "尚未打开资源库"))
            return nil
        }
        guard !itemId.isEmpty else { return nil }
        guard !isItemHiddenInLockedVault(itemId: itemId) else {
            showLockedVaultBlockedToast()
            return nil
        }
        let stdOutDir = outDir.standardizedFileURL.path
        let rawRes: [String: Any]? = await Task.detached(priority: .userInitiated) {
            lib.runAction(
                name: "virtual.materialize",
                params: ["iid": itemId, "out_dir": stdOutDir],
                dryRun: false,
                journalDir: nil
            )
        }.value
        guard libHandle === lib else { return nil }
        if (rawRes?["status"] as? String) == "success",
           let d = rawRes?["data"] as? [String: Any]
        {
            let files = (d["files"] as? [String]) ?? []
            let res = VirtualMaterializeResult(
                id: (d["id"] as? String) ?? itemId,
                payloadKind: (d["payloadKind"] as? String) ?? "",
                files: files
            )
            if let firstFile = files.first {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: firstFile)])
            }
            showToast(TroveL10n.f("batchops.s2.virtual.materialized", fallback: "已物化虚拟资产为 %lld 个标准文件", files.count), severity: .success)
            return res
        } else {
            let msg = (rawRes?["message"] as? String) ?? TroveL10n.t("batchops.s2.virtual.materialize_failed", fallback: "物化虚拟资产失败")
            showToast(msg, severity: .warning)
            return nil
        }
    }

    func listLibrarySnapshots() async -> (dir: String, snapshots: [ManagedSnapshotEntry]) {
        guard let lib = libHandle, libraryKind != .eagleLegacy else {
            return ("", [])
        }
        let rawRes: [String: Any]? = await Task.detached(priority: .userInitiated) {
            lib.runAction(name: "snapshot.list", params: [:], dryRun: false, journalDir: nil)
        }.value
        guard libHandle === lib,
              (rawRes?["status"] as? String) == "success",
              let d = rawRes?["data"] as? [String: Any]
        else { return ("", []) }
        let dir = (d["dir"] as? String) ?? ""
        let rows = (d["snapshots"] as? [[String: Any]]) ?? []
        let parsed: [ManagedSnapshotEntry] = rows.compactMap { row in
            guard let path = row["path"] as? String, !path.isEmpty else { return nil }
            let name = (row["name"] as? String) ?? URL(fileURLWithPath: path).lastPathComponent
            let bytes = (row["bytes"] as? NSNumber)?.uint64Value ?? 0
            let mtimeMs = (row["mtimeMs"] as? NSNumber)?.int64Value ?? 0
            return ManagedSnapshotEntry(path: path, name: name, bytes: bytes, mtimeMs: mtimeMs)
        }
        return (dir, parsed)
    }

    func restoreLibrarySnapshot(path: String) async -> (ok: Bool, backupPath: String?, errorMessage: String?) {
        guard let lib = libHandle else {
            return (false, nil, TroveL10n.t("batchops.s2.err.no_library_open", fallback: "尚未打开资源库"))
        }
        guard libraryKind != .eagleLegacy else {
            return (false, nil, TroveL10n.t("batchops.s2.snapshot.restore_eagle_unsupported", fallback: "Eagle 兼容库暂不支持快照恢复"))
        }
        guard guardWritableForLibraryMutation() else {
            return (false, nil, readOnlyReasonMessage)
        }
        let stdPath = URL(fileURLWithPath: path).standardizedFileURL.path
        let wq = writeQueue
        let watcher = libraryWatcher
        watcher?.markSelfWrite()
        let rawRes: [String: Any]? = await withCheckedContinuation { cont in
            wq.async {
                watcher?.markSelfWrite()
                let res = lib.runAction(
                    name: "snapshot.restore",
                    params: ["path": stdPath, "force": true],
                    dryRun: false,
                    journalDir: nil
                )
                watcher?.markSelfWrite()
                cont.resume(returning: res)
            }
        }
        guard libHandle === lib else {
            return (false, nil, TroveL10n.t("batchops.s2.snapshot.restore_aborted_switched", fallback: "资源库已切换，恢复已中止"))
        }
        if (rawRes?["status"] as? String) == "success" {
            let d = rawRes?["data"] as? [String: Any]
            let backupPath = (d?["backupPath"] as? String) ?? (d?["backup_path"] as? String)
            reloadLibrary()
            showToast(TroveL10n.t("batchops.s2.snapshot.restored", fallback: "已从快照恢复数据库并重新加载资源库"), severity: .success)
            return (true, backupPath, nil)
        } else {
            let msg = (rawRes?["message"] as? String) ?? TroveL10n.t("batchops.s2.snapshot.restore_failed", fallback: "从快照恢复失败")
            showToast(msg, severity: .error)
            return (false, nil, msg)
        }
    }

    // MARK: - Async Undo / Redo Helpers (Deterministic for UI & Probes)

    @discardableResult
    func undoLastAsync() async -> Bool {
        let fallbackLabel = undoLabel
        guard let outcome = await runSerializedWriteAsync(
            rebindMediaIndices: true,
            reloadSQLiteWorkflow: true,
            operation: { handle, jdir in
                handle.undo(journalDir: jdir)
            }
        ) else { return false }

        let performed: Bool = {
            if let data = outcome.response?["data"] as? [String: Any],
               let p = data["performed"] as? Bool
            {
                return p
            }
            if let p = outcome.response?["performed"] as? Bool {
                return p
            }
            return outcome.ok
        }()

        if outcome.ok && performed {
            let lbl: String = {
                if let data = outcome.response?["data"] as? [String: Any],
                   let s = data["label"] as? String, !s.isEmpty
                {
                    return s
                }
                return fallbackLabel
            }()
            showToast(
                lbl.isEmpty
                    ? TroveL10n.t("batchops.s2.history.undone_last", fallback: "已撤销上一次修改")
                    : TroveL10n.f("batchops.s2.history.undone_label", fallback: "已撤销：%@", lbl)
            )
            return true
        } else {
            refreshHistoryState()
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.history.nothing_to_undo", fallback: "暂无可撤销操作"))
            return false
        }
    }

    @discardableResult
    func redoLastAsync() async -> Bool {
        if libraryKind == .eagleLegacy {
            showToast(TroveL10n.t("batchops.s2.history.redo_eagle_unsupported", fallback: "Eagle 兼容库暂不支持重做（迁移为 .trovelib 后可用）"))
            return false
        }
        let fallbackLabel = redoLabel
        guard let outcome = await runSerializedWriteAsync(
            rebindMediaIndices: true,
            reloadSQLiteWorkflow: true,
            operation: { handle, _ in
                handle.redo()
            }
        ) else { return false }

        let performed: Bool = {
            if let data = outcome.response?["data"] as? [String: Any],
               let p = data["performed"] as? Bool
            {
                return p
            }
            if let p = outcome.response?["performed"] as? Bool {
                return p
            }
            return outcome.ok
        }()

        if outcome.ok && performed {
            let lbl: String = {
                if let data = outcome.response?["data"] as? [String: Any],
                   let s = data["label"] as? String, !s.isEmpty
                {
                    return s
                }
                return fallbackLabel
            }()
            showToast(
                lbl.isEmpty
                    ? TroveL10n.t("batchops.s2.history.redone_last", fallback: "已重做上一次操作")
                    : TroveL10n.f("batchops.s2.history.redone_label", fallback: "已重做：%@", lbl)
            )
            return true
        } else {
            refreshHistoryState()
            showToast(outcome.errorMessage ?? TroveL10n.t("batchops.s2.history.nothing_to_redo", fallback: "暂无可重做操作"))
            return false
        }
    }

    // MARK: - Video Frame Capture Import (Batch B Lightbox Integration)

    @discardableResult
    func importCapturedVideoFrame(
        _ cgImage: CGImage,
        sourceItemIdx: Int,
        timestampSeconds: Double
    ) async -> String? {
        guard let lib = libHandle else {
            showToast(TroveL10n.t("batchops.s2.toast.open_library_first", fallback: "请先打开资源库"))
            return nil
        }
        guard guardWritableForLibraryMutation() else { return nil }

        let srcIdxU32 = UInt32(exactly: sourceItemIdx)
        let brief = srcIdxU32.flatMap { lib.itemBrief(itemIdx: $0) }
        let srcItemId = brief?.id ?? srcIdxU32.flatMap { lib.itemId(itemIdx: $0) }
        let srcOrigPath = srcIdxU32.flatMap { lib.originalPath(itemIdx: $0) }

        let rawSourceName = (brief?.name ?? "video")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let sanitizedStem: String = {
            let bad = CharacterSet(charactersIn: "/\\:*?\"<>|\0")
            let cleaned = rawSourceName
                .components(separatedBy: bad)
                .joined(separator: "_")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return cleaned.isEmpty ? "video" : cleaned
        }()

        let safeSeconds = timestampSeconds.isFinite ? max(0, Int(timestampSeconds.rounded(.down))) : 0
        let mm = safeSeconds / 60
        let ss = safeSeconds % 60
        let mmss = String(format: "%02d%02d", mm, ss)
        let frameStem = "\(sanitizedStem)_frame_\(mmss)"
        let fileName = "\(frameStem).png"

        let sourceTags = brief?.tags ?? []
        let sourceFolders = brief?.folders ?? []

        // Encode PNG off the main thread via Apple ImageIO into TrovePaths.clipboardStagingDir().
        let stagedResult: (stageDir: URL, fileURL: URL, pngData: Data)? =
            await Task.detached(priority: .userInitiated) {
                let outData = NSMutableData()
                guard let dst = CGImageDestinationCreateWithData(
                    outData,
                    UTType.png.identifier as CFString,
                    1,
                    nil
                ) else { return nil }
                CGImageDestinationAddImage(dst, cgImage, nil)
                guard CGImageDestinationFinalize(dst) else { return nil }
                let data = outData as Data
                guard !data.isEmpty else { return nil }

                let stageDir = TrovePaths.clipboardStagingDir()
                    .appendingPathComponent("frame-\(UUID().uuidString)", isDirectory: true)
                do {
                    try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
                    let fileURL = stageDir.appendingPathComponent(fileName)
                    try data.write(to: fileURL, options: .atomic)
                    return (stageDir, fileURL, data)
                } catch {
                    fputs("[VideoFrameCapture] stage PNG write failed: \(error.localizedDescription)\n", stderr)
                    return nil
                }
            }.value

        guard let staged = stagedResult else {
            showToast(TroveL10n.t("batchops.s2.frame.encode_failed", fallback: "视频截帧编码失败"))
            return nil
        }
        defer {
            try? FileManager.default.removeItem(at: staged.stageDir)
        }
        guard libHandle === lib else { return nil }

        // In-Place mode: write directly beside source video (if inside root) or resolved ingest dir, then reconcile.
        if libraryKind == .inPlaceFolder {
            let destDirPath: String? = await {
                if let srcOrigPath, !srcOrigPath.isEmpty {
                    let parentDir = URL(fileURLWithPath: srcOrigPath)
                        .deletingLastPathComponent()
                        .standardizedFileURL
                    var isDir: ObjCBool = false
                    if FileManager.default.fileExists(atPath: parentDir.path, isDirectory: &isDir),
                       isDir.boolValue,
                       Self.isPath(parentDir.path, insideInPlaceRoot: libraryPath)
                    {
                        return parentDir.path
                    }
                }
                return await resolveInPlaceIngestDirectory(
                    targetFolderId: sourceFolders.first,
                    reason: TroveL10n.t("batchops.s2.frame.save_reason", fallback: "保存视频截帧")
                )
            }()

            guard let destDirPath else {
                showToast(TroveL10n.t("batchops.s2.frame.import_cancelled", fallback: "已取消视频截帧入库"))
                return nil
            }

            let writtenPath: String? = await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                let dirURL = URL(fileURLWithPath: destDirPath, isDirectory: true).standardizedFileURL
                var candidate = dirURL.appendingPathComponent(fileName)
                if fm.fileExists(atPath: candidate.path) {
                    for i in 2...999 {
                        let next = dirURL.appendingPathComponent("\(frameStem) (\(i)).png")
                        if !fm.fileExists(atPath: next.path) {
                            candidate = next
                            break
                        }
                    }
                }
                do {
                    try staged.pngData.write(to: candidate, options: .atomic)
                    return candidate.path
                } catch {
                    fputs("[VideoFrameCapture] in-place write failed: \(error.localizedDescription)\n", stderr)
                    return nil
                }
            }.value

            guard let writtenPath, libHandle === lib else {
                showToast(TroveL10n.t("batchops.s2.frame.save_failed", fallback: "保存视频截帧文件失败"))
                return nil
            }

            _ = await reconcileInPlaceLibrary(changedPaths: [writtenPath], fullScan: false, silent: true)

            let targetCanon = ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: writtenPath))
            var matchedId: String? = nil
            if lib.itemCount > 0 {
                for i in stride(from: lib.itemCount - 1, through: 0, by: -1) {
                    let idx = UInt32(i)
                    if let orig = lib.originalPath(itemIdx: idx),
                       ImportPipelineController.canonicalNormalizedPath(URL(fileURLWithPath: orig)) == targetCanon,
                       let iid = lib.itemId(itemIdx: idx), !iid.isEmpty
                    {
                        matchedId = iid
                        break
                    }
                }
            }

            if let srcItemId, lightboxItemIdx != nil,
               let refreshedIdx = itemIndex(forItemId: srcItemId),
               refreshedIdx != lightboxItemIdx
            {
                lightboxItemIdx = refreshedIdx
            }

            if let newId = matchedId {
                let virtualFolderIds = sourceFolders.filter { fid in
                    flatFolders.first(where: { $0.id == fid })?.isVirtual == true
                }
                var spec: [String: Any] = [:]
                if !sourceTags.isEmpty { spec["addTags"] = sourceTags }
                if !virtualFolderIds.isEmpty { spec["addFolders"] = virtualFolderIds }
                if !spec.isEmpty {
                    _ = await updateItemsAsync(ids: [newId], spec: spec)
                }
                applyEnabledAutoRules(trigger: .ingest, itemIds: [newId])
                showToast(TroveL10n.f("batchops.s2.frame.imported", fallback: "已截帧入库「%@」", frameStem))
                return newId
            } else {
                showToast(TroveL10n.f("batchops.s2.frame.saved_file", fallback: "已保存截帧文件「%@」", fileName))
                return nil
            }
        }

        // Managed (.trovelib) & EagleLegacy: atomic `import.files` on `writeQueue` preserving folder & tags.
        let jdir = journalDir
        let pathSnap = libraryPath
        let watcher = libraryWatcher
        let wq = writeQueue
        let isCloudManaged = (libraryKind == .troveManaged && isICloudLibrary && !pathSnap.isEmpty)
        let leaseMgr = cloudSoftLease
        let primaryFolderId = sourceFolders.first
        let extraFolderIds = Array(sourceFolders.dropFirst())
        let stagedPath = staged.fileURL.path

        watcher?.markSelfWrite()
        let importRes: (newId: String?, errorMessage: String?) = await withCheckedContinuation { cont in
            wq.async {
                watcher?.markSelfWrite()
                var params: [String: Any] = [
                    "paths": [stagedPath],
                ]
                if let primaryFolderId, !primaryFolderId.isEmpty {
                    params["folder_id"] = primaryFolderId
                }
                if !sourceTags.isEmpty {
                    params["tags"] = sourceTags
                }
                let raw = lib.runAction(name: "import.files", params: params, dryRun: false, journalDir: jdir)
                let ok = (raw?["status"] as? String) == "success"
                let data = raw?["data"] as? [String: Any]
                let newId = (data?["ids"] as? [String])?.first
                if ok, let newId, !extraFolderIds.isEmpty {
                    _ = lib.updateItems(
                        ids: [newId],
                        spec: ["addFolders": extraFolderIds],
                        journalDir: jdir
                    )
                }
                if ok && isCloudManaged {
                    leaseMgr.noteLocalMutation(libraryURL: URL(fileURLWithPath: pathSnap))
                }
                watcher?.markSelfWrite()
                cont.resume(returning: (ok ? newId : nil, raw?["message"] as? String))
            }
        }

        guard libHandle === lib else { return importRes.newId }

        if let newId = importRes.newId {
            await applyPostImportRefresh(lib: lib, importedIds: [newId])
            applyEnabledAutoRules(trigger: .ingest, itemIds: [newId])
            if let srcItemId, lightboxItemIdx != nil,
               let refreshedIdx = itemIndex(forItemId: srcItemId),
               refreshedIdx != lightboxItemIdx
            {
                lightboxItemIdx = refreshedIdx
            }
            showToast(TroveL10n.f("batchops.s2.frame.imported", fallback: "已截帧入库「%@」", frameStem))
            return newId
        } else {
            refreshWritableStatus(silent: true)
            showToast(importRes.errorMessage ?? TroveL10n.t("batchops.s2.frame.import_failed", fallback: "视频截帧入库失败"))
            return nil
        }
    }

    // MARK: - Smart Rules Extension Expansion & Async Execution

    nonisolated static let commonRawExtensions: [String] = [
        "dng", "cr2", "cr3", "arw", "nef", "raf", "orf", "rw2", "srw", "pef", "iiq", "3fr", "raw",
    ]

    /// Parses comma / Chinese-comma / semicolon separated extension tokens, strips leading dots,
    /// and expands `"raw"` into common camera RAW extensions.
    nonisolated static func parseAutoRuleExtensions(_ raw: String) -> [String] {
        let seps = CharacterSet(charactersIn: ",，、;； ")
        var out: [String] = []
        var seen = Set<String>()
        for part in raw.components(separatedBy: seps) {
            let clean = part
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .lowercased()
            guard !clean.isEmpty else { continue }
            if clean == "raw" {
                for rawExt in commonRawExtensions where seen.insert(rawExt).inserted {
                    out.append(rawExt)
                }
            } else if seen.insert(clean).inserted {
                out.append(clean)
            }
        }
        return out
    }

    /// Evaluates a smart rule against the current view, supporting comma/Chinese-comma separated
    /// extensions and expanding the `"raw"` alias to common camera RAW formats.
    func matchingIndicesForSmartRule(_ rule: AutoTriageRule) -> [UInt32] {
        guard let lib = libHandle, let qh = queryHandle else { return [] }
        let exts = Self.parseAutoRuleExtensions(rule.extMatch)
        let extSet = Set(exts)
        let maxBytes = rule.maxSizeMB > 0 ? Int64(rule.maxSizeMB * 1024 * 1024) : Int64.max

        var groups: [[String: Any]] = []
        var condRules: [[String: Any]] = []
        if rule.minWidth > 0 {
            condRules.append(["property": "width", "method": ">=", "value": [rule.minWidth, 0]])
        }
        if rule.minStar > 0 {
            condRules.append(["property": "rating", "method": "contain", "value": "\(rule.minStar)"])
        }
        if rule.maxSizeMB > 0 {
            condRules.append(["property": "fileSize", "method": "<=", "value": [rule.maxSizeMB, 0], "unit": "mb"])
        }
        if !condRules.isEmpty {
            groups.append(["match": "AND", "rules": condRules])
        }

        let singleExtFilter: String?
        if exts.count == 1 {
            singleExtFilter = exts[0]
        } else {
            singleExtFilter = nil
            if exts.count > 1 {
                let extRules: [[String: Any]] = exts.map { ["property": "type", "method": "equal", "value": $0] }
                groups.append(["match": "OR", "rules": extRules])
            }
        }

        let condJSON: String? = groups.isEmpty ? nil : {
            guard let data = try? JSONSerialization.data(withJSONObject: groups) else { return nil }
            return String(data: data, encoding: .utf8)
        }()

        if let subQ = lib.runQueryV2(
            ext: singleExtFilter,
            sort: "btime_desc",
            conditionsJSON: condJSON,
            includeDeleted: scope == .trash,
            deletedOnly: scope == .trash
        ) {
            var matched: [UInt32] = []
            matched.reserveCapacity(min(qh.total, subQ.total))
            for p in 0..<subQ.total {
                guard let idx = subQ.itemIdx(at: p), qh.pos(for: idx) != nil else { continue }
                matched.append(idx)
            }
            return matched
        }

        var matched: [UInt32] = []
        for p in 0..<qh.total {
            guard let idx = qh.itemIdx(at: p),
                  let brief = lib.itemBrief(itemIdx: idx) else { continue }
            if !extSet.isEmpty && !extSet.contains(brief.ext.lowercased()) { continue }
            if rule.minWidth > 0 && Int(brief.width ?? 0) < rule.minWidth { continue }
            if rule.minStar > 0 && (brief.star ?? 0) < rule.minStar { continue }
            if let sz = brief.size, sz > maxBytes { continue }
            matched.append(idx)
        }
        return matched
    }

    /// Applies a smart rule asynchronously and returns the actual completion outcome so UI banners
    /// and toasts report accurately only after the serialized write finishes.
    func applySmartRuleAsync(_ rule: AutoTriageRule) async -> (matched: Int, succeeded: Bool, errorMessage: String?) {
        guard let lib = libHandle else {
            return (0, false, TroveL10n.t("batchops.s2.err.no_library_open", fallback: "尚未打开资源库"))
        }
        let matched = matchingIndicesForSmartRule(rule)
        let allIds = lib.allItemIds()
        let ids: [String] = matched.compactMap { idx in
            let i = Int(idx)
            return (i >= 0 && i < allIds.count && !allIds[i].isEmpty) ? allIds[i] : nil
        }
        guard !ids.isEmpty else {
            showToast(TroveL10n.t("batchops.s2.rule.no_match_view", fallback: "当前视图无匹配该规则的素材"))
            return (0, false, TroveL10n.f("batchops.s2.rule.no_match_named", fallback: "「%@」在当前视图无匹配素材", rule.name))
        }

        var spec: [String: Any] = [:]
        var mergedTags = rule.addTags.map { extendedMeta.canonicalTag($0) }.filter { !$0.isEmpty }
        var effectiveTriage = rule.setTriage

        if !rule.targetFolderId.isEmpty {
            if libraryKind == .inPlaceFolder,
               flatFolders.first(where: { $0.id == rule.targetFolderId })?.isPhysicalFS == true
            {
                let msg = TroveL10n.t("batchops.s2.rule.target_physical_readonly", fallback: "规则目标为只读原位物理目录，请改选虚拟合集")
                showToast(msg, severity: .warning)
                return (ids.count, false, msg)
            }
            spec["addFolders"] = [rule.targetFolderId]
            let exclusiveRemovals = extendedMeta.siblingFolderIdsToRemove(whenAdding: rule.targetFolderId)
            if !exclusiveRemovals.isEmpty {
                spec["removeFolders"] = exclusiveRemovals
            }
            if let bp = extendedMeta.blueprint(for: rule.targetFolderId) {
                if !bp.autoTags.isEmpty {
                    let bpTags = bp.autoTags.map { extendedMeta.canonicalTag($0) }.filter { !$0.isEmpty }
                    mergedTags.append(contentsOf: bpTags)
                }
                if let s = bp.autoStar {
                    spec["star"] = s
                }
                if effectiveTriage == nil, let t = bp.autoTriage {
                    effectiveTriage = t
                }
            }
        }
        if !mergedTags.isEmpty {
            var seen = Set<String>()
            spec["addTags"] = mergedTags.filter { seen.insert($0.lowercased()).inserted }
        }

        if spec.isEmpty && effectiveTriage == nil {
            return (ids.count, false, TroveL10n.t("batchops.s2.rule.no_actions", fallback: "该规则未配置任何可执行动作"))
        }

        if !spec.isEmpty {
            guard guardWritableForLibraryMutation() else {
                return (ids.count, false, readOnlyReasonMessage)
            }
            let toast = TroveL10n.f("batchops.s2.rule.processed", fallback: "规则「%@」已处理 %lld 项素材", rule.name, ids.count)
            let ok = await updateItemsAsync(ids: ids, spec: spec, successToast: toast)
            guard ok else {
                return (ids.count, false, TroveL10n.f("batchops.s2.rule.apply_failed", fallback: "应用规则「%@」写入失败", rule.name))
            }
            if let tr = effectiveTriage {
                _ = extendedMeta.setTriage(tr, for: ids)
                recomputeInboxCount()
                if scope == .inbox || scope == .triagePick || scope == .triageReject {
                    runQueryAndLayout()
                }
            }
            return (ids.count, true, nil)
        } else if let tr = effectiveTriage {
            if libraryKind != .eagleLegacy && !isWritable {
                _ = guardWritableForLibraryMutation()
                return (ids.count, false, readOnlyReasonMessage)
            }
            guard extendedMeta.setTriage(tr, for: ids) else {
                showToast(readOnlyReasonMessage, severity: .warning)
                return (ids.count, false, readOnlyReasonMessage)
            }
            recomputeInboxCount()
            if scope == .inbox || scope == .triagePick || scope == .triageReject {
                runQueryAndLayout()
            } else {
                recomputeLayoutOnly()
            }
            showToast(TroveL10n.f("batchops.s2.rule.processed", fallback: "规则「%@」已处理 %lld 项素材", rule.name, ids.count))
            return (ids.count, true, nil)
        }
        return (ids.count, false, TroveL10n.t("batchops.s2.rule.no_changes", fallback: "未执行任何更改"))
    }

    // MARK: - Private Utilities

    private static func dedupTrimmedTags(_ list: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        out.reserveCapacity(list.count)
        for item in list {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && seen.insert(trimmed.lowercased()).inserted {
                out.append(trimmed)
            }
        }
        return out
    }

    private static func dedupTrimmedIds(_ list: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        out.reserveCapacity(list.count)
        for item in list {
            let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && seen.insert(trimmed).inserted {
                out.append(trimmed)
            }
        }
        return out
    }
}
