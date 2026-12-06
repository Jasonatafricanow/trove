import AppKit
import Foundation

extension AppState {
    // MARK: - Selection & Inspector Loading

    private func clearInspectorStateIfNeeded() {
        if inspector.selectedItemIdx != nil { inspector.selectedItemIdx = nil }
        if inspector.selectedDetail != nil { inspector.selectedDetail = nil }
        if inspector.selectedOriginalPath != nil { inspector.selectedOriginalPath = nil }
        if inspector.selectedImage != nil { inspector.selectedImage = nil }
        inspector.previewLoadedForItemIdx = nil
        if !inspector.newTagText.isEmpty { inspector.newTagText = "" }
        if !inspector.annotationDraft.isEmpty { inspector.annotationDraft = "" }
        if !inspector.urlDraft.isEmpty { inspector.urlDraft = "" }
    }

    func clearSelection() {
        inspectorLoadTask?.cancel()
        inspectorLoadTask = nil
        inspectorPreviewTask?.cancel()
        inspectorPreviewTask = nil
        inspectorLoadGeneration &+= 1
        let hadSelection = !selectionState.selectedItemIndices.isEmpty || selectionState.primarySelectedIndex != nil
        if hadSelection {
            selectionState.selectionVersion &+= 1
            if !selectionState.selectedItemIndices.isEmpty {
                selectionState.selectedItemIndices.removeAll()
            }
            if selectionState.primarySelectedIndex != nil {
                selectionState.primarySelectedIndex = nil
            }
            syncHudState()
            wallView?.requestRender()
            listView?.syncState()
        }
        clearInspectorStateIfNeeded()
    }

    func selectAll() {
        guard let qh = queryHandle, qh.total > 0 else { return }
        var all = Set<UInt32>()
        all.reserveCapacity(qh.total)
        for p in 0..<qh.total {
            if let idx = qh.itemIdx(at: p) {
                all.insert(idx)
            }
        }
        setSelection(all, primary: qh.itemIdx(at: 0))
    }

    func setSelection(_ indices: Set<UInt32>, primary: UInt32?) {
        let nextPrimary = primary.flatMap { indices.contains($0) ? $0 : nil } ?? indices.first
        guard selectionState.selectedItemIndices != indices || selectionState.primarySelectedIndex != nextPrimary else {
            return
        }
        let prevPrimary = selectionState.primarySelectedIndex
        selectionState.selectionVersion &+= 1
        if selectionState.selectedItemIndices != indices {
            selectionState.selectedItemIndices = indices
        }
        if selectionState.primarySelectedIndex != nextPrimary {
            selectionState.primarySelectedIndex = nextPrimary
        }
        syncHudState()
        wallView?.requestRender()
        listView?.syncState()

        if indices.isEmpty {
            inspectorLoadTask?.cancel()
            inspectorLoadTask = nil
            inspectorPreviewTask?.cancel()
            inspectorPreviewTask = nil
            inspectorLoadGeneration &+= 1
            clearInspectorStateIfNeeded()
        } else if indices.count > 1 {
            // Batch Inspector renders aggregated metrics directly; skip single-item detail & 800px decode.
            inspectorLoadTask?.cancel()
            inspectorLoadTask = nil
            inspectorPreviewTask?.cancel()
            inspectorPreviewTask = nil
            inspectorLoadGeneration &+= 1
        } else if nextPrimary != prevPrimary || inspector.selectedItemIdx != nextPrimary || inspector.selectedDetail == nil {
            loadPrimaryInspector()
        }
    }

    func handleItemClick(itemIdx: UInt32, command: Bool, shift: Bool) {
        if shift, let anchor = selectionState.primarySelectedIndex,
           let qh = queryHandle,
           let aPos = qh.pos(for: anchor),
           let bPos = qh.pos(for: itemIdx)
        {
            let lo = min(aPos, bPos)
            let hi = max(aPos, bPos)
            var nextSet = selectionState.selectedItemIndices
            nextSet.reserveCapacity(nextSet.count + (hi - lo + 1))
            for p in lo...hi {
                if let idx = qh.itemIdx(at: p) {
                    nextSet.insert(idx)
                }
            }
            setSelection(nextSet, primary: itemIdx)
        } else if command {
            var nextSet = selectionState.selectedItemIndices
            let nextPrimary: UInt32?
            if nextSet.contains(itemIdx) {
                nextSet.remove(itemIdx)
                nextPrimary = (selectionState.primarySelectedIndex == itemIdx)
                    ? nextSet.first
                    : selectionState.primarySelectedIndex
            } else {
                nextSet.insert(itemIdx)
                nextPrimary = itemIdx
            }
            setSelection(nextSet, primary: nextPrimary)
        } else {
            // Fast no-op when re-clicking an already-solely-selected item.
            if selectionState.selectedItemIndices.count == 1,
               selectionState.primarySelectedIndex == itemIdx,
               selectionState.selectedItemIndices.contains(itemIdx)
            {
                if inspector.selectedItemIdx != itemIdx || inspector.selectedDetail == nil {
                    loadPrimaryInspector(immediate: true)
                }
                return
            }
            setSelection([itemIdx], primary: itemIdx)
        }
    }

    func loadPrimaryInspector() {
        loadPrimaryInspector(immediate: false)
    }

    func loadPrimaryInspector(immediate: Bool) {
        inspectorLoadTask?.cancel()
        inspectorLoadTask = nil
        inspectorPreviewTask?.cancel()
        inspectorPreviewTask = nil
        inspectorLoadGeneration &+= 1
        let gen = inspectorLoadGeneration

        guard let lib = libHandle,
              let idx = selectionState.primarySelectedIndex,
              selectionState.selectedItemIndices.count <= 1
        else {
            if selectionState.selectedItemIndices.isEmpty || selectionState.primarySelectedIndex == nil {
                clearInspectorStateIfNeeded()
            }
            return
        }

        // Fail-closed Privacy Vault guard: locked vault items can NEVER load into Inspector.
        guard !isItemHiddenInLockedVault(itemIdx: idx) else {
            clearInspectorStateIfNeeded()
            return
        }

        let shouldDebounce = !immediate && inspector.selectedDetail != nil && inspector.selectedItemIdx != idx
        let libPathSnap = (libraryKind == .troveManaged) ? libraryPath : ""

        inspectorLoadTask = Task.detached(priority: .userInitiated) { [weak self] in
            if shouldDebounce {
                try? await Task.sleep(nanoseconds: 50_000_000)
                guard !Task.isCancelled else { return }
            }
            let detail = lib.itemDetailDict(itemIdx: idx)
            let origPath = lib.originalPath(itemIdx: idx)
            let thumbPath = lib.thumbPath(itemIdx: idx)
            let itemIdSnap = (detail?["id"] as? String) ?? lib.itemId(itemIdx: idx) ?? ""
            guard !Task.isCancelled else { return }

            let needsPreview: Bool = await MainActor.run { [weak self] in
                guard let self,
                      self.inspectorLoadGeneration == gen,
                      self.libHandle === lib,
                      self.selectionState.primarySelectedIndex == idx,
                      self.selectionState.selectedItemIndices.count <= 1
                else { return false }

                guard !self.isItemHiddenInLockedVault(itemIdx: idx) else {
                    self.clearInspectorStateIfNeeded()
                    return false
                }

                self.inspector.selectedItemIdx = idx
                self.inspector.selectedDetail = detail
                self.inspector.selectedOriginalPath = origPath
                // Atomically clear any previous item's image before B's preview finishes decoding
                // so A's image can never leak under B's metadata, drag preview, or Lightbox Loupe.
                if self.inspector.previewLoadedForItemIdx != idx {
                    self.inspector.previewLoadedForItemIdx = nil
                    if self.inspector.selectedImage != nil {
                        self.inspector.selectedImage = nil
                    }
                }
                let nextAnn = (detail?["annotation"] as? String) ?? ""
                if self.inspector.annotationDraft != nextAnn {
                    self.inspector.annotationDraft = nextAnn
                }
                let nextURL = (detail?["url"] as? String) ?? ""
                if self.inspector.urlDraft != nextURL {
                    self.inspector.urlDraft = nextURL
                }
                if !self.inspector.isPresented {
                    self.inspector.previewLoadedForItemIdx = nil
                    if self.inspector.selectedImage != nil {
                        self.inspector.selectedImage = nil
                    }
                    return false
                }
                return true
            }

            guard needsPreview, !Task.isCancelled else { return }

            let img = Self.decodeInspectorPreview(
                thumbPath: thumbPath,
                origPath: origPath,
                libraryPath: libPathSnap,
                itemId: itemIdSnap
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.inspectorLoadGeneration == gen,
                      self.libHandle === lib,
                      self.selectionState.primarySelectedIndex == idx,
                      self.selectionState.selectedItemIndices.count <= 1,
                      self.inspector.isPresented,
                      !self.isItemHiddenInLockedVault(itemIdx: idx)
                else { return }
                self.inspector.selectedImage = img
                self.inspector.previewLoadedForItemIdx = idx
            }
        }
    }

    /// Lazily decodes the 800px Inspector preview when the Inspector panel opens for an item
    /// that was selected while the Inspector was collapsed.
    func ensureInspectorPreviewLoadedIfNeeded() {
        guard inspector.isPresented,
              let lib = libHandle,
              let idx = selectionState.primarySelectedIndex,
              selectionState.selectedItemIndices.count <= 1
        else { return }

        guard !isItemHiddenInLockedVault(itemIdx: idx) else {
            clearInspectorStateIfNeeded()
            return
        }

        if inspector.selectedItemIdx != idx || inspector.selectedDetail == nil {
            loadPrimaryInspector(immediate: true)
            return
        }
        guard inspector.previewLoadedForItemIdx != idx || inspector.selectedImage == nil else {
            return
        }
        if inspector.previewLoadedForItemIdx != idx {
            inspector.previewLoadedForItemIdx = nil
            if inspector.selectedImage != nil {
                inspector.selectedImage = nil
            }
        }

        inspectorPreviewTask?.cancel()
        let gen = inspectorLoadGeneration
        let libPathSnap = (libraryKind == .troveManaged) ? libraryPath : ""
        let itemIdSnap = (inspector.selectedDetail?["id"] as? String) ?? ""
        let origPathSnap = inspector.selectedOriginalPath

        inspectorPreviewTask = Task.detached(priority: .userInitiated) { [weak self] in
            let thumbPath = lib.thumbPath(itemIdx: idx)
            let origPath = origPathSnap ?? lib.originalPath(itemIdx: idx)
            let itemId = itemIdSnap.isEmpty ? (lib.itemId(itemIdx: idx) ?? "") : itemIdSnap
            let img = Self.decodeInspectorPreview(
                thumbPath: thumbPath,
                origPath: origPath,
                libraryPath: libPathSnap,
                itemId: itemId
            )
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self,
                      self.inspectorLoadGeneration == gen,
                      self.libHandle === lib,
                      self.selectionState.primarySelectedIndex == idx,
                      self.inspector.isPresented
                else { return }
                self.inspector.selectedImage = img
                self.inspector.previewLoadedForItemIdx = idx
            }
        }
    }

    nonisolated private static func decodeInspectorPreview(
        thumbPath: String?,
        origPath: String?,
        libraryPath: String,
        itemId: String
    ) -> NSImage? {
        // Download-storm Gate 2: NEVER open SF_DATALESS / .icloud files passively on item selection.
        var candidates: [String] = []
        if let tp = thumbPath, !tp.isEmpty, !ICloudPlatformService.isDataless(path: tp) {
            candidates.append(tp)
        }
        if let op = origPath, !op.isEmpty, !ICloudPlatformService.isDataless(path: op) {
            candidates.append(op)
        }
        if candidates.isEmpty, !libraryPath.isEmpty, !itemId.isEmpty,
           let preview = ICloudPlatformService.existingLightweightPreviewPath(libraryPath: libraryPath, itemId: itemId)
        {
            candidates.append(preview)
        }
        for path in candidates {
            if let cg = MediaImageDecoder.loadCGImage(atPath: path, maxPixelSize: 800) {
                return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
            if let img = NSImage(contentsOfFile: path) {
                return img
            }
        }
        if let op = origPath, !op.isEmpty, ICloudPlatformService.isDataless(path: op),
           let ql = ICloudPlatformService.nonMaterializingQuickLookThumbnail(atPath: op, maxPixelSize: 512)
        {
            return NSImage(cgImage: ql, size: NSSize(width: ql.width, height: ql.height))
        }
        return nil
    }

    // MARK: - Lightbox Control

    func openLightbox(itemIdx: UInt32, highlightPersonId: String? = nil) {
        if isItemHiddenInLockedVault(itemIdx: itemIdx) {
            showLockedVaultBlockedToast()
            return
        }
        if !selectionState.selectedItemIndices.contains(itemIdx) {
            handleItemClick(itemIdx: itemIdx, command: false, shift: false)
        } else if selectionState.primarySelectedIndex != itemIdx {
            setSelection(selectionState.selectedItemIndices, primary: itemIdx)
        } else if inspector.selectedItemIdx != itemIdx || inspector.selectedDetail == nil {
            loadPrimaryInspector(immediate: true)
        }
        if lightboxHighlightPersonId != highlightPersonId {
            lightboxHighlightPersonId = highlightPersonId
        }
        let wasAlreadyOpen = (lightboxItemIdx == itemIdx)
        if lightboxItemIdx != itemIdx {
            lightboxItemIdx = itemIdx
        }
        if let itemId = libHandle?.itemId(itemIdx: itemIdx),
           let matchedSec = semanticMatchedTimestamp(for: itemId),
           matchedSec.isFinite, matchedSec > 0.05
        {
            let info: [String: Any] = ["itemId": itemId, "seconds": matchedSec]
            NotificationCenter.default.post(name: Notification.Name("trove.lightboxSeekVideo"), object: nil, userInfo: info)
            if !wasAlreadyOpen {
                let targetIdx = itemIdx
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                    guard self?.lightboxItemIdx == targetIdx else { return }
                    NotificationCenter.default.post(name: Notification.Name("trove.lightboxSeekVideo"), object: nil, userInfo: info)
                }
            }
        }
    }

    func closeLightbox() {
        let closingIdx = lightboxItemIdx
        if lightboxItemIdx != nil {
            lightboxItemIdx = nil
        }
        if lightboxHighlightPersonId != nil {
            lightboxHighlightPersonId = nil
        }
        if let closingIdx {
            wallView?.ensureItemVisible(closingIdx, smooth: true)
        }
    }

    /// Opens an asset directly in the Lightbox from People / Face Management sheets without
    /// clobbering `.people` or `.person(...)` scope or forcing a jump back to `.all`.
    func openItemInLightboxFromPeople(
        itemId: String,
        highlightPersonId: String? = nil
    ) {
        guard let idx = itemIndex(forItemId: itemId) else {
            showToast(TroveL10n.t("toast.item_not_found", fallback: "未在当前资源库中找到该素材"))
            return
        }
        if isItemHiddenInLockedVault(itemIdx: idx) {
            showLockedVaultBlockedToast()
            return
        }
        if !scope.isNonWallScope, queryHandle?.pos(for: idx) != nil {
            setSelection([idx], primary: idx)
            wallView?.ensureItemVisible(idx, smooth: true)
            listView?.syncState()
        }
        openLightbox(itemIdx: idx, highlightPersonId: highlightPersonId)
    }

    func canStepLightbox(_ delta: Int) -> Bool {
        guard !scope.isNonWallScope,
              let cur = lightboxItemIdx,
              let qh = queryHandle,
              let pos = qh.pos(for: cur) else { return false }
        let next = pos + delta
        return next >= 0 && next < qh.total
    }

    func stepLightbox(_ delta: Int) {
        guard !scope.isNonWallScope,
              let cur = lightboxItemIdx,
              let qh = queryHandle,
              let pos = qh.pos(for: cur) else { return }
        let nextPos = pos + delta
        guard nextPos >= 0 && nextPos < qh.total,
              let nextIdx = qh.itemIdx(at: nextPos) else { return }
        if lightboxHighlightPersonId != nil {
            lightboxHighlightPersonId = nil
        }
        lightboxItemIdx = nextIdx
        handleItemClick(itemIdx: nextIdx, command: false, shift: false)
    }

    func lightboxPositionText() -> String {
        guard !scope.isNonWallScope,
              let cur = lightboxItemIdx,
              let qh = queryHandle,
              let pos = qh.pos(for: cur) else { return "" }
        return "\(pos + 1) / \(qh.total)"
    }

    func neighborItemIndices(around itemIdx: UInt32) -> [UInt32] {
        guard let qh = queryHandle, let pos = qh.pos(for: itemIdx) else { return [] }
        var out: [UInt32] = []
        if pos + 1 < qh.total, let nxt = qh.itemIdx(at: pos + 1) {
            out.append(nxt)
        }
        if pos > 0, let prv = qh.itemIdx(at: pos - 1) {
            out.append(prv)
        }
        return out
    }

    // MARK: - Asset Open / Preview Trigger Dispatch

    func openAction(for trigger: AssetOpenTrigger) -> AssetOpenAction {
        switch trigger {
        case .space: return spaceOpenAction
        case .enter: return enterOpenAction
        case .doubleClick: return doubleClickOpenAction
        }
    }

    private func orderedQuickLookIndices(explicitIndices: [UInt32]?) -> [UInt32] {
        if let explicitIndices, !explicitIndices.isEmpty {
            return explicitIndices
        }
        var targets: [UInt32] = []
        if let primary = primarySelectedIndex, selectedItemIndices.contains(primary) {
            targets.append(primary)
            for idx in selectedItemIndices where idx != primary {
                targets.append(idx)
            }
        } else if !selectedItemIndices.isEmpty {
            targets = Array(selectedItemIndices)
        } else if let primary = primarySelectedIndex {
            targets = [primary]
        } else if let first = layoutHandle?.firstItemIdx ?? queryHandle?.itemIdx(at: 0) {
            targets = [first]
        }
        return targets
    }

    func toggleQuickLook(owner: AnyObject? = nil, itemIndices explicitIndices: [UInt32]? = nil) {
        guard !privacyVault.isPrivacyShieldActive else { return }
        guard let lib = libHandle else { return }
        let rawTargets = orderedQuickLookIndices(explicitIndices: explicitIndices)
        let targets = rawTargets.filter { !isItemHiddenInLockedVault(itemIdx: $0) }
        guard !targets.isEmpty else {
            if !rawTargets.isEmpty {
                showLockedVaultBlockedToast()
            }
            return
        }
        let resolvedOwner: AnyObject = owner ?? (wallView as AnyObject?) ?? (listView as AnyObject?) ?? self
        QuickLookPresenter.shared.toggle(owner: resolvedOwner, itemIndices: targets, lib: lib)
    }

    @discardableResult
    func performAssetOpenTrigger(
        _ trigger: AssetOpenTrigger,
        targetItemIdx: UInt32? = nil,
        quickLookOwner: AnyObject? = nil
    ) -> Bool {
        let action = openAction(for: trigger)
        switch action {
        case .none:
            return trigger != .doubleClick

        case .lightbox:
            if trigger == .space && lightboxItemIdx != nil && targetItemIdx == nil {
                closeLightbox()
                return true
            }
            let target: UInt32? = targetItemIdx
                ?? primarySelectedIndex
                ?? selectedItemIndices.first
                ?? (trigger == .space ? (layoutHandle?.firstItemIdx ?? queryHandle?.itemIdx(at: 0)) : nil)
            guard let target else { return false }
            openLightbox(itemIdx: target)
            return true

        case .quickLook:
            guard libHandle != nil else { return false }
            if let explicit = targetItemIdx {
                toggleQuickLook(owner: quickLookOwner, itemIndices: [explicit])
            } else {
                toggleQuickLook(owner: quickLookOwner)
            }
            return true

        case .defaultApp:
            if let explicit = targetItemIdx {
                openItemsInDefaultApp([explicit])
                return true
            }
            let targets = selectedItemIndices.isEmpty
                ? (primarySelectedIndex.map { [$0] } ?? [])
                : Array(selectedItemIndices.prefix(8))
            guard !targets.isEmpty else { return false }
            openItemsInDefaultApp(targets)
            return true

        case .revealInFinder:
            guard !privacyVault.isPrivacyShieldActive else { return false }
            guard let lib = libHandle else { return false }
            let target = targetItemIdx ?? primarySelectedIndex ?? selectedItemIndices.first
            guard let target else { return false }
            if isItemHiddenInLockedVault(itemIdx: target) {
                showLockedVaultBlockedToast()
                return false
            }
            if let orig = lib.originalPath(itemIdx: target), ApplePhotosURI.isApplePhotosPath(orig) {
                ApplePhotosBridge.shared.openApplePhotosApp()
                showToast(
                    TroveL10n.t("apple_photos.reveal.opened_photos", fallback: "已打开系统「照片」App（原位只读模式不直接暴露图库内部目录）")
                )
                return true
            }
            if !lib.revealItem(itemIdx: target) {
                showToast(TroveL10n.t("toast.no_local_file_for_action", fallback: "当前素材没有对应的本地文件"))
            }
            return true
        }
    }

    // MARK: - OS Integration Helpers

    func openSelectedInDefaultApp() {
        let targets = selectedItemIndices.isEmpty
            ? (primarySelectedIndex.map { [$0] } ?? [])
            : Array(selectedItemIndices.prefix(8))
        openItemsInDefaultApp(targets)
    }

    func openItemsInDefaultApp(_ targets: [UInt32]) {
        guard !privacyVault.isPrivacyShieldActive else { return }
        guard let lib = libHandle, !targets.isEmpty else { return }
        let visibleTargets = targets.filter { !isItemHiddenInLockedVault(itemIdx: $0) }
        guard !visibleTargets.isEmpty else {
            showLockedVaultBlockedToast()
            return
        }
        var pendingCloud: [(id: String, path: String)] = []
        var openedCount = 0
        for idx in visibleTargets {
            guard let path = lib.originalPath(itemIdx: idx) ?? lib.thumbPath(itemIdx: idx), !path.isEmpty else {
                continue
            }
            if ApplePhotosURI.isApplePhotosPath(path) {
                ApplePhotosBridge.shared.openApplePhotosApp()
                openedCount += 1
                break
            }
            if cloudProvider.isDataless(path: path), let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                pendingCloud.append((iid, path))
            } else {
                NSWorkspace.shared.open(URL(fileURLWithPath: path))
                openedCount += 1
            }
        }
        if !pendingCloud.isEmpty {
            showToast("正在从 iCloud 下载 \(pendingCloud.count) 项素材以便在默认应用中打开…")
            Task { @MainActor [weak self, weak lib] in
                guard let self, let lib, self.libHandle === lib else { return }
                for item in pendingCloud {
                    let ok = await self.hydrateItem(id: item.id)
                    if ok && self.libHandle === lib {
                        NSWorkspace.shared.open(URL(fileURLWithPath: item.path))
                    }
                }
            }
        } else if openedCount == 0 {
            showToast(TroveL10n.t("toast.no_local_file_for_action", fallback: "当前素材没有对应的本地文件"))
        }
    }

    func copySelectedFilePaths() {
        guard let lib = libHandle, !selectedItemIndices.isEmpty else { return }
        let paths = selectedItemIndices.compactMap { lib.originalPath(itemIdx: $0) ?? lib.thumbPath(itemIdx: $0) }
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
        showToast("已复制 \(paths.count) 个文件路径")
    }

    func copyFilePaths(forItemIds ids: [String]) {
        guard let lib = libHandle, !ids.isEmpty else { return }
        let paths = ids.compactMap { iid -> String? in
            guard let idx = itemIndex(forItemId: iid) else { return nil }
            return lib.originalPath(itemIdx: idx) ?? lib.thumbPath(itemIdx: idx)
        }
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
        showToast("已复制 \(paths.count) 个路径")
    }

    @discardableResult
    func copySelectedItems(pasteboard: NSPasteboard = .general) -> ClipboardCopyResult {
        ClipboardService.copySelection(from: self, pasteboard: pasteboard, showToast: true)
    }

    @discardableResult
    func pasteFromClipboard(
        pasteboard: NSPasteboard = .general,
        targetFolderId: String? = nil,
        allowSelfDuplicate: Bool = false
    ) async -> ClipboardPasteResult {
        await ClipboardService.paste(
            into: self,
            pasteboard: pasteboard,
            targetFolderId: targetFolderId,
            allowSelfDuplicate: allowSelfDuplicate,
            showToast: true
        )
    }

    func triggerPasteFromClipboard(allowSelfDuplicate: Bool = false) {
        ClipboardService.triggerPaste(into: self, allowSelfDuplicate: allowSelfDuplicate)
    }

    func revealAndSelectItem(itemId: String) {
        guard let idx = itemIndex(forItemId: itemId) else {
            showToast(TroveL10n.t("toast.item_not_found", fallback: "未在当前资源库中找到该素材"))
            return
        }
        if isItemHiddenInLockedVault(itemIdx: idx) {
            showLockedVaultBlockedToast()
            return
        }
        if scope.isNonWallScope || queryHandle?.pos(for: idx) == nil {
            if scope != .all || filters.isActive || !searchText.isEmpty {
                filters.clear()
                searchText = ""
                activeWhitelistIds = nil
                activeSimilarityBanner = nil
                setScope(.all)
            } else {
                runQueryAndLayout()
            }
        }
        setSelection([idx], primary: idx)
        wallView?.ensureItemVisible(idx, smooth: true)
        listView?.syncState()
    }

    // MARK: - Workflows (Bulk ID Lookup, Triage, Shelf, Compare, Stacks, Painter, Similarity, Rules)

    func itemIndex(forItemId id: String) -> UInt32? {
        guard let lib = libHandle else { return nil }
        if itemIdToIndexRev != lib.rev {
            itemIdToIndexRev = lib.rev
            let allIds = lib.allItemIds()
            itemIdToIndexCache.removeAll(keepingCapacity: true)
            itemIdToIndexCache.reserveCapacity(allIds.count)
            for (i, iid) in allIds.enumerated() where !iid.isEmpty {
                itemIdToIndexCache[iid] = UInt32(i)
            }
        }
        return itemIdToIndexCache[id]
    }

    func selectedItemIds() -> [String] {
        guard let lib = libHandle else { return [] }
        return orderedSelectedIndices().compactMap { lib.itemId(itemIdx: $0) }
    }

    // MARK: - Moodboard Selection Preservation & Insertion

    func orderedSelectedIndices() -> [UInt32] {
        guard !selectedItemIndices.isEmpty else { return [] }
        if let qh = queryHandle {
            return selectedItemIndices.sorted { a, b in
                let pa = qh.pos(for: a) ?? Int.max
                let pb = qh.pos(for: b) ?? Int.max
                if pa != pb { return pa < pb }
                return a < b
            }
        }
        return selectedItemIndices.sorted()
    }

    func capturePreservedLibrarySelection() {
        guard let lib = libHandle, !selectedItemIndices.isEmpty else {
            preservedLibrarySelection = []
            preservedLibrarySelectionIds = []
            return
        }
        let ordered = orderedSelectedIndices()
        var indices: [Int] = []
        var ids: [String] = []
        indices.reserveCapacity(ordered.count)
        ids.reserveCapacity(ordered.count)
        for idx in ordered {
            if let iid = lib.itemId(itemIdx: idx), !iid.isEmpty {
                indices.append(Int(idx))
                ids.append(iid)
            }
        }
        preservedLibrarySelection = indices
        preservedLibrarySelectionIds = ids
    }

    func clearPreservedLibrarySelection() {
        if !preservedLibrarySelection.isEmpty {
            preservedLibrarySelection = []
        }
        if !preservedLibrarySelectionIds.isEmpty {
            preservedLibrarySelectionIds = []
        }
    }

    var moodboardCandidateSelectionCount: Int {
        if scope == .moodboards {
            if !preservedLibrarySelectionIds.isEmpty {
                return preservedLibrarySelectionIds.count
            }
            if !preservedLibrarySelection.isEmpty {
                return preservedLibrarySelection.count
            }
        }
        return selectedItemIndices.count
    }

    var canAddSelectionToMoodboard: Bool {
        moodboardCandidateSelectionCount > 0
    }

    @discardableResult
    func addSelectedToMoodboard(boardId: String? = nil) -> Int {
        let candidateIds: [String]
        if scope == .moodboards {
            if !preservedLibrarySelectionIds.isEmpty {
                candidateIds = preservedLibrarySelectionIds
            } else if !preservedLibrarySelection.isEmpty {
                candidateIds = itemIds(forIndices: preservedLibrarySelection)
            } else {
                candidateIds = selectedItemIds()
            }
        } else {
            candidateIds = selectedItemIds()
        }
        return addItemIdsToMoodboard(candidateIds, boardId: boardId)
    }

    private func notifyReadOnlyIfExtendedMetaBlocked() {
        if !isWritable || activeReadOnlyReason != nil {
            showToast(readOnlyReasonMessage, severity: .warning)
        }
    }

    private func commitExtendedMeta(_ op: () -> Bool) -> Bool {
        guard op() else {
            notifyReadOnlyIfExtendedMetaBlocked()
            return false
        }
        return true
    }

    private func mutateMoodboardNode(
        boardId: String,
        nodeId: String,
        mutate: (inout MoodboardDoc, Int) -> Void
    ) -> Bool {
        guard var board = extendedMeta.doc.moodboards.first(where: { $0.id == boardId }),
              let idx = board.items.firstIndex(where: { $0.id == nodeId })
        else { return false }
        mutate(&board, idx)
        return commitExtendedMeta { extendedMeta.upsertMoodboard(board) }
    }

    @discardableResult
    func addItemsToMoodboard(_ itemIndices: [Int], boardId: String? = nil) -> Int {
        addItemIdsToMoodboard(itemIds(forIndices: itemIndices), boardId: boardId)
    }

    @discardableResult
    func addItemIdsToMoodboard(_ itemIds: [String], boardId: String? = nil) -> Int {
        var uniqueIds: [String] = []
        var seen = Set<String>()
        uniqueIds.reserveCapacity(itemIds.count)
        for iid in itemIds where !iid.isEmpty && seen.insert(iid).inserted {
            uniqueIds.append(iid)
        }
        guard !uniqueIds.isEmpty else {
            showToast("先在图库视图选中素材，再加入情绪板")
            return 0
        }

        let targetBoardId = boardId ?? activeMoodboardId
        let existingBoard = targetBoardId.flatMap { bid in
            extendedMeta.doc.moodboards.first { $0.id == bid }
        } ?? extendedMeta.doc.moodboards.first
        let beforeCount = existingBoard?.items.count ?? 0

        let resolvedId = extendedMeta.addItemsToMoodboard(uniqueIds, boardId: targetBoardId)
        guard !resolvedId.isEmpty else {
            notifyReadOnlyIfExtendedMetaBlocked()
            return 0
        }
        activeMoodboardId = resolvedId

        let updatedBoard = extendedMeta.doc.moodboards.first { $0.id == resolvedId }
        let afterCount = updatedBoard?.items.count ?? beforeCount
        let added = max(0, afterCount - beforeCount)
        let boardName = updatedBoard?.name ?? "默认情绪板"

        if added > 0 {
            let skipped = uniqueIds.count - added
            if skipped > 0 {
                showToast("已添加 \(added) 项到情绪板「\(boardName)」（跳过 \(skipped) 项重复）")
            } else {
                showToast("已添加 \(added) 项到情绪板「\(boardName)」")
            }
        } else {
            showToast("所选 \(uniqueIds.count) 项已在情绪板「\(boardName)」中")
        }
        return added
    }

    @discardableResult
    func addMoodboardItem(_ itemId: String, boardId: String? = nil, at point: CGPoint? = nil) -> Bool {
        guard !itemId.isEmpty else { return false }
        let targetBoardId = boardId ?? activeMoodboardId
        var board = targetBoardId.flatMap { bid in extendedMeta.doc.moodboards.first { $0.id == bid } }
            ?? extendedMeta.doc.moodboards.first
            ?? MoodboardDoc(id: "mb_\(UUID().uuidString.prefix(8))", name: "默认情绪板", items: [])

        if let existingIdx = board.items.firstIndex(where: { $0.itemId == itemId && $0.kind == .image }) {
            let maxZ = (board.items.map(\.zIndex).max() ?? 0) + 1
            if let point {
                board.items[existingIdx].x = Double(point.x)
                board.items[existingIdx].y = Double(point.y)
            }
            board.items[existingIdx].zIndex = maxZ
            guard commitExtendedMeta({ extendedMeta.upsertMoodboard(board) }) else { return false }
            activeMoodboardId = board.id
            return false
        }

        let col = board.items.count
        let defaultX = Double(col % 5) * 230.0 + 40.0
        let defaultY = Double(col / 5) * 230.0 + 40.0
        let px = point.map { Double($0.x) } ?? defaultX
        let py = point.map { Double($0.y) } ?? defaultY
        let maxZ = (board.items.map(\.zIndex).max() ?? 0) + 1
        board.items.append(MoodboardNode(
            id: "n_\(UUID().uuidString.prefix(8))",
            itemId: itemId,
            x: px,
            y: py,
            w: 200,
            h: 200,
            zIndex: maxZ,
            kind: .image
        ))
        guard commitExtendedMeta({ extendedMeta.upsertMoodboard(board) }) else { return false }
        activeMoodboardId = board.id
        return true
    }

    @discardableResult
    func resizeMoodboardNode(boardId: String, nodeId: String, width: Double, height: Double) -> Bool {
        mutateMoodboardNode(boardId: boardId, nodeId: nodeId) { board, idx in
            board.items[idx].w = min(1600.0, max(80.0, width))
            board.items[idx].h = min(1600.0, max(80.0, height))
        }
    }

    @discardableResult
    func setMoodboardNodeNote(boardId: String, nodeId: String, note: String) -> Bool {
        mutateMoodboardNode(boardId: boardId, nodeId: nodeId) { board, idx in
            board.items[idx].note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    @discardableResult
    func bringMoodboardNodeToFront(boardId: String, nodeId: String) -> Bool {
        mutateMoodboardNode(boardId: boardId, nodeId: nodeId) { board, idx in
            board.items[idx].zIndex = (board.items.map(\.zIndex).max() ?? 0) + 1
        }
    }

    @discardableResult
    func renameMoodboard(boardId: String, newName: String) -> Bool {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var board = extendedMeta.doc.moodboards.first(where: { $0.id == boardId })
        else { return false }
        board.name = trimmed
        return commitExtendedMeta { extendedMeta.upsertMoodboard(board) }
    }

    @discardableResult
    func deleteMoodboard(boardId: String) -> Bool {
        guard extendedMeta.doc.moodboards.contains(where: { $0.id == boardId }) else { return false }
        guard commitExtendedMeta({ extendedMeta.deleteMoodboard(id: boardId) }) else { return false }
        if activeMoodboardId == boardId {
            if let next = extendedMeta.doc.moodboards.first {
                activeMoodboardId = next.id
            } else {
                let fallback = extendedMeta.ensureDefaultMoodboard()
                activeMoodboardId = fallback.id
            }
        }
        return true
    }

    private func itemIds(forIndices indices: [Int]) -> [String] {
        guard let lib = libHandle else { return [] }
        return indices.compactMap { rawIdx in
            guard let idx = UInt32(exactly: rawIdx),
                  let iid = lib.itemId(itemIdx: idx),
                  !iid.isEmpty
            else { return nil }
            return iid
        }
    }

    func setTriage(_ flag: TriageFlag, forItemIds ids: [String]) {
        guard !ids.isEmpty else { return }
        guard commitExtendedMeta({ extendedMeta.setTriage(flag, for: ids) }) else { return }
        recomputeInboxCount()
        switch scope {
        case .inbox, .triagePick, .triageReject:
            runQueryAndLayout()
        default:
            recomputeLayoutOnly()
        }
        let toast: String
        switch flag {
        case .none: toast = "已清除审片标记"
        case .pick: toast = "已标记为精选"
        case .reject: toast = "已标记为淘汰"
        }
        showToast(toast)
    }

    func setTriageForSelection(_ flag: TriageFlag) {
        let ids = selectedItemIds()
        guard !ids.isEmpty else { return }
        setTriage(flag, forItemIds: ids)
    }

    func toggleShelf(itemIdx: UInt32) {
        guard let iid = libHandle?.itemId(itemIdx: itemIdx) else { return }
        if shelfItemIds.contains(iid) {
            shelfItemIds.removeAll { $0 == iid }
            persistShelfItemIds()
            showToast("已移出暂存架")
        } else {
            shelfItemIds.append(iid)
            persistShelfItemIds()
            showShelf = true
            showToast("已加入暂存架 (\(shelfItemIds.count))")
        }
    }

    func toggleShelfForSelection() {
        let ids = selectedItemIds()
        guard !ids.isEmpty else { return }
        let existing = Set(shelfItemIds)
        let missing = ids.filter { !existing.contains($0) }
        if !missing.isEmpty {
            shelfItemIds.append(contentsOf: missing)
            persistShelfItemIds()
            showShelf = true
            showToast("已加入暂存架 (当前 \(shelfItemIds.count) 项)")
        } else {
            let removeSet = Set(ids)
            shelfItemIds.removeAll { removeSet.contains($0) }
            persistShelfItemIds()
            showToast("已从暂存架移出")
        }
    }

    func addIdsToShelf(_ ids: [String]) {
        var added = 0
        for id in ids where !id.isEmpty {
            if !shelfItemIds.contains(id) {
                shelfItemIds.append(id)
                added += 1
            }
        }
        guard added > 0 else { return }
        persistShelfItemIds()
        showShelf = true
        showToast("已加入暂存架 (+\(added) · 共 \(shelfItemIds.count) 项)")
    }

    func removeIdFromShelf(_ id: String) {
        shelfItemIds.removeAll { $0 == id }
        persistShelfItemIds()
    }

    func clearShelf() {
        shelfItemIds.removeAll()
        persistShelfItemIds()
    }

    func openCompare(itemIds: [String]? = nil) {
        if let itemIds {
            let idxs = itemIds.compactMap { itemIndex(forItemId: $0) }
            if !idxs.isEmpty { compareItemIndices = Array(idxs.prefix(4)) }
            return
        }
        let ordered = orderedSelectedIndices()
        if ordered.count >= 2 {
            compareItemIndices = Array(ordered.prefix(4))
        } else if let p = primarySelectedIndex {
            var list = [p]
            if let nxt = neighborItemIndices(around: p).first { list.append(nxt) }
            compareItemIndices = list
        }
    }

    func openSurvey(itemIds: [String]? = nil) {
        if let itemIds {
            let idxs = itemIds.compactMap { itemIndex(forItemId: $0) }
            if !idxs.isEmpty { surveyItemIndices = Array(idxs.prefix(9)) }
            return
        }
        let ordered = orderedSelectedIndices()
        if ordered.count >= 2 {
            surveyItemIndices = Array(ordered.prefix(9))
        } else if let p = primarySelectedIndex, let qh = queryHandle {
            var list = [p]
            let curPos = qh.pos(for: p) ?? 0
            for delta in 1..<6 {
                if let idx = qh.itemIdx(at: curPos + delta) {
                    list.append(idx)
                }
            }
            surveyItemIndices = list
        }
    }

    func createStackFromSelection() {
        let ids = selectedItemIds()
        guard ids.count >= 2 else {
            showToast("请至少选中 2 项以创建叠放组")
            return
        }
        let lead = primarySelectedIndex.flatMap { libHandle?.itemId(itemIdx: $0) }
        guard let stk = extendedMeta.createStack(memberIds: ids, leadItemId: lead) else {
            if !isWritable || activeReadOnlyReason != nil {
                showToast(readOnlyReasonMessage, severity: .warning)
            }
            return
        }
        recomputeLayoutOnly()
        showToast("已创建叠放「\(stk.name)」")
    }

    func dissolveStackContainingSelection() {
        guard let p = primarySelectedIndex,
              let iid = libHandle?.itemId(itemIdx: p),
              let stk = extendedMeta.stack(containing: iid) else { return }
        guard extendedMeta.dissolveStack(id: stk.id) else {
            if !isWritable || activeReadOnlyReason != nil {
                showToast(readOnlyReasonMessage, severity: .warning)
            }
            return
        }
        recomputeLayoutOnly()
        showToast("已拆散叠放组")
    }

    func togglePainterSource(itemIdx: UInt32?) {
        if let itemIdx {
            painterSourceItemIdx = (painterSourceItemIdx == itemIdx) ? nil : itemIdx
            if painterSourceItemIdx != nil {
                showToast("格式刷已启用 · 点击其他卡片应用评分与标签")
            } else {
                showToast("已关闭格式刷")
            }
        } else if painterSourceItemIdx != nil {
            painterSourceItemIdx = nil
            showToast("已关闭格式刷")
        } else if let p = primarySelectedIndex {
            painterSourceItemIdx = p
            showToast("已吸取当前选中项作为格式刷源")
        } else {
            showToast("先选中一张素材作为格式刷源")
        }
    }

    func applyPainter(to targetIdx: UInt32) {
        guard guardWritableForLibraryMutation() else { return }
        guard let srcIdx = painterSourceItemIdx,
              srcIdx != targetIdx,
              let lib = libHandle,
              let srcDetail = lib.itemDetailDict(itemIdx: srcIdx),
              let targetId = lib.itemId(itemIdx: targetIdx),
              let srcId = lib.itemId(itemIdx: srcIdx) else { return }
        let tags = (srcDetail["tags"] as? [String]) ?? []
        let star = (srcDetail["star"] as? Int) ?? 0
        var spec: [String: Any] = ["star": star]
        if !tags.isEmpty { spec["addTags"] = tags }
        let tri = extendedMeta.triageFlag(for: srcId)
        if tri != .none {
            extendedMeta.setTriage(tri, for: [targetId])
            recomputeInboxCount()
        }
        updateItems(ids: [targetId], spec: spec, successToast: "格式刷已应用（★\(star), \(tags.count) 标签）")
    }

    func findColorSimilar(itemIdx: UInt32) {
        guard let lib = libHandle else { return }
        let hits = lib.oklabSimilar(itemIdx: itemIdx, limit: 48)
        guard !hits.isEmpty else {
            showToast("该素材缺少可用调色板信息")
            return
        }
        let targetId = lib.itemId(itemIdx: itemIdx)
        activeWhitelistIds = (targetId.map { [$0] } ?? []) + hits.map(\.id)
        activeSimilarityBanner = "相近色调（共 \(hits.count) 项）"
        activateRelevanceSort()
        runQueryAndLayout()
    }

    func findVisualSimilar(itemIdx: UInt32) {
        guard let lib = libHandle else { return }
        let name = lib.itemBrief(itemIdx: itemIdx)?.name ?? "所选素材"
        showToast("正在查找相似画面…")
        Task { [weak self] in
            guard let self else { return }
            let hits = await self.vision.findVisuallySimilar(itemIdx: itemIdx, appState: self, limit: 48)
            guard self.libHandle === lib else { return }
            let targetId = lib.itemId(itemIdx: itemIdx)
            if hits.isEmpty {
                self.showToast("未找到更多相似画面")
                return
            }
            self.activeWhitelistIds = (targetId.map { [$0] } ?? []) + hits.map(\.id)
            self.activeSimilarityBanner = "与「\(name)」相似（共 \(hits.count) 项）"
            self.activateRelevanceSort()
            self.runQueryAndLayout()
        }
    }

    func clearSimilarityMode() {
        activeWhitelistIds = nil
        activeSimilarityBanner = nil
        restorePreSimilaritySortIfNeeded()
        runQueryAndLayout()
    }

    enum AutoRuleTriggerKind {
        case ingest
        case watch
    }

    /// Evaluates enabled rules configured to auto-trigger on Ingest or Watch against newly added item IDs.
    /// Uses `parseAutoRuleExtensions` (supporting comma-separated extensions & `"raw"` expansion)
    /// and applies Folder Blueprint actions (`autoTags`, `autoStar`, `autoTriage`) matching `applySmartRuleAsync` 1:1.
    func applyEnabledAutoRules(trigger: AutoRuleTriggerKind, itemIds: [String]) {
        guard isWritable, !isSafeModeActive, let lib = libHandle, !itemIds.isEmpty else { return }
        let rules = extendedMeta.doc.autoTriageRules.filter { rule in
            guard rule.enabled else { return false }
            switch trigger {
            case .ingest: return rule.autoOnIngest
            case .watch: return rule.autoOnWatch
            }
        }
        guard !rules.isEmpty else { return }

        for rule in rules {
            let exts = Self.parseAutoRuleExtensions(rule.extMatch)
            let extSet = Set(exts)
            let maxBytes = rule.maxSizeMB > 0 ? Int64(rule.maxSizeMB * 1024 * 1024) : Int64.max
            var matchedIds: [String] = []
            for iid in itemIds {
                guard let idx = itemIndex(forItemId: iid),
                      let brief = lib.itemBrief(itemIdx: idx) else { continue }
                if !extSet.isEmpty && !extSet.contains(brief.ext.lowercased()) { continue }
                if rule.minWidth > 0 && Int(brief.width ?? 0) < rule.minWidth { continue }
                if rule.minStar > 0 && (brief.star ?? 0) < rule.minStar { continue }
                if let sz = brief.size, sz > maxBytes { continue }
                matchedIds.append(iid)
            }
            guard !matchedIds.isEmpty else { continue }

            var spec: [String: Any] = [:]
            var mergedTags = rule.addTags.map { extendedMeta.canonicalTag($0) }.filter { !$0.isEmpty }
            var effectiveTriage = rule.setTriage

            if !rule.targetFolderId.isEmpty,
               !(libraryKind == .inPlaceFolder && flatFolders.first(where: { $0.id == rule.targetFolderId })?.isPhysicalFS == true)
            {
                spec["addFolders"] = [rule.targetFolderId]
                let ex = extendedMeta.siblingFolderIdsToRemove(whenAdding: rule.targetFolderId)
                if !ex.isEmpty { spec["removeFolders"] = ex }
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
            if let tr = effectiveTriage {
                if extendedMeta.setTriage(tr, for: matchedIds) {
                    recomputeInboxCount()
                }
            }
            let toast = "自动规则「\(rule.name)」已处理 \(matchedIds.count) 项新素材"
            if !spec.isEmpty {
                updateItems(ids: matchedIds, spec: spec, successToast: toast)
            } else if effectiveTriage != nil {
                if scope == .inbox || scope == .triagePick || scope == .triageReject {
                    runQueryAndLayout()
                } else {
                    recomputeLayoutOnly()
                }
                showToast(toast)
            }
        }
    }
}
