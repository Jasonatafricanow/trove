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

    func canStepLightbox(_ delta: Int, from currentIdx: UInt32) -> Bool {
        guard !scope.isNonWallScope,
              let qh = queryHandle,
              let pos = qh.pos(for: currentIdx) else { return false }
        let next = pos + delta
        return next >= 0 && next < qh.total
    }

    func steppedLightboxItemIndex(_ delta: Int, from currentIdx: UInt32) -> UInt32? {
        guard !scope.isNonWallScope,
              let qh = queryHandle,
              let pos = qh.pos(for: currentIdx) else { return nil }
        let nextPos = pos + delta
        guard nextPos >= 0 && nextPos < qh.total else { return nil }
        return qh.itemIdx(at: nextPos)
    }

    func lightboxPositionText(for currentIdx: UInt32) -> String {
        guard !scope.isNonWallScope,
              let qh = queryHandle,
              let pos = qh.pos(for: currentIdx) else { return "" }
        return "\(pos + 1) / \(qh.total)"
    }

    func canStepLightbox(_ delta: Int) -> Bool {
        guard let cur = lightboxItemIdx else { return false }
        return canStepLightbox(delta, from: cur)
    }

    func stepLightbox(_ delta: Int) {
        guard let cur = lightboxItemIdx,
              let nextIdx = steppedLightboxItemIndex(delta, from: cur) else { return }
        if lightboxHighlightPersonId != nil {
            lightboxHighlightPersonId = nil
        }
        lightboxItemIdx = nextIdx
        handleItemClick(itemIdx: nextIdx, command: false, shift: false)
    }

    func lightboxPositionText() -> String {
        guard let cur = lightboxItemIdx else { return "" }
        return lightboxPositionText(for: cur)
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
        var pendingCloud: [(idx: UInt32, id: String, path: String)] = []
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
                pendingCloud.append((idx, iid, path))
            } else {
                ExternalEditWatcher.shared.watchOpenedAsset(appState: self, itemIdx: idx, lib: lib)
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
                        let resolvedIdx = self.itemIndex(forItemId: item.id) ?? item.idx
                        ExternalEditWatcher.shared.watchOpenedAsset(appState: self, itemIdx: resolvedIdx, lib: lib)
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

    /// Moves explicit item IDs (e.g. dropped onto the Sidebar Trash row) to Trash / Hidden,
    /// strictly honoring the In-Place confirmation dialog iron law (`pendingInPlaceDeleteItems`).
    func moveItemIdsToTrash(_ itemIds: [String]) {
        guard let lib = libHandle else { return }
        var uniqueIds: [String] = []
        var seen = Set<String>()
        for iid in itemIds where !iid.isEmpty && seen.insert(iid).inserted {
            uniqueIds.append(iid)
        }
        guard !uniqueIds.isEmpty else { return }
        guard guardWritableForLibraryMutation() else { return }

        if libraryKind == .inPlaceFolder {
            let targets: [InPlaceDeleteItem] = uniqueIds.compactMap { iid in
                guard let idx = itemIndex(forItemId: iid) else { return nil }
                let name = lib.itemBrief(itemIdx: idx)?.name ?? iid
                let diskPath = lib.originalPath(itemIdx: idx)
                return InPlaceDeleteItem(id: iid, itemIdx: idx, name: name, diskPath: diskPath)
            }
            guard !targets.isEmpty else { return }
            inPlaceDeleteErrorMessage = nil
            pendingInPlaceDeleteOnConfirmed = nil
            pendingInPlaceDeleteItems = targets
            return
        }

        updateItems(
            ids: uniqueIds,
            spec: ["isDeleted": true],
            successToast: TroveL10n.f("sidebar.drop.trashed_fmt", fallback: "已移入废纸篓（%lld 项）", uniqueIds.count)
        )
        clearSelection()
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

    // MARK: - v0.9.5 Action-First QuickJump, Selection Folder Move, Shelf 2.0 & Workspace Scene Presets

    func openQuickJump(mode: QuickJumpLaunchMode = .standard) {
        guard !privacyVault.isPrivacyShieldActive, libHandle != nil else { return }
        switch mode {
        case .standard:
            quickJumpLaunchMode = .standard
            showQuickJump = true
        case .quickFileFolder:
            guard !selectedItemIndices.isEmpty else {
                showToast(TroveL10n.t("quickjump.v095.toast.select_before_file", fallback: "请先选中素材，再按 M 快捷归档"))
                return
            }
            guard isWritable else {
                showToast(readOnlyReasonMessage, severity: .warning)
                return
            }
            quickJumpLaunchMode = .quickFileFolder
            showQuickJump = true
        case .quickTag:
            guard !selectedItemIndices.isEmpty else {
                showToast(TroveL10n.t("quickjump.v095.toast.select_before_tag", fallback: "请先选中素材，再按 T 快捷打标"))
                return
            }
            guard isWritable else {
                showToast(readOnlyReasonMessage, severity: .warning)
                return
            }
            quickJumpLaunchMode = .quickTag
            showQuickJump = true
        }
    }

    /// Moves selected items into `folderId` (`⌥⏎` in Quick Jump): removes the active writable scope folder
    /// (or any existing writable folders on the selected items) while adding `folderId`.
    func moveSelectedToFolder(folderId: String) {
        guard let lib = libHandle else { return }
        guard guardWritableForLibraryMutation() else { return }
        if libraryKind == .inPlaceFolder,
           flatFolders.first(where: { $0.id == folderId })?.isPhysicalFS == true
        {
            showToast(
                TroveL10n.t("libio.s2.toast.inplace_physical_readonly_move", fallback: "原位模式下磁盘物理目录为只读镜像，请归档至虚拟合集或在 Finder 中移动文件"),
                severity: .warning
            )
            return
        }
        let ordered = orderedSelectedIndices()
        let ids = ordered.compactMap { lib.itemId(itemIdx: $0) }.filter { !$0.isEmpty }
        guard !ids.isEmpty else { return }

        var removeFolderIds = Set<String>()
        if let activeF = activeWritableScopeFolderId, activeF != folderId {
            removeFolderIds.insert(activeF)
        } else {
            for idx in ordered {
                guard let brief = lib.itemBrief(itemIdx: idx) else { continue }
                for existingFid in brief.folders where existingFid != folderId {
                    if libraryKind == .inPlaceFolder,
                       summary.folderById[existingFid]?.isPhysicalFS == true
                    {
                        continue
                    }
                    removeFolderIds.insert(existingFid)
                }
            }
        }
        for sib in extendedMeta.siblingFolderIdsToRemove(whenAdding: folderId) where sib != folderId {
            removeFolderIds.insert(sib)
        }

        var spec: [String: Any] = ["addFolders": [folderId]]
        if !removeFolderIds.isEmpty {
            spec["removeFolders"] = Array(removeFolderIds)
        }
        if let bp = extendedMeta.blueprint(for: folderId) {
            if !bp.autoTags.isEmpty {
                spec["addTags"] = bp.autoTags.map { extendedMeta.canonicalTag($0) }.filter { !$0.isEmpty }
            }
            if let s = bp.autoStar { spec["star"] = s }
            if let t = bp.autoTriage {
                extendedMeta.setTriage(t, for: ids)
                recomputeInboxCount()
            }
        }
        let targetName = summary.folderById[folderId]?.name ?? folderId
        updateItems(
            ids: ids,
            spec: spec,
            successToast: TroveL10n.f("quickjump.v095.toast.moved_to_folder", fallback: "已移动 %lld 项到「%@」", ids.count, targetName)
        )
    }

    func removeTags(_ tags: [String], fromItemIds ids: [String]) {
        guard guardWritableForLibraryMutation() else { return }
        let cleaned = tags.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !cleaned.isEmpty, !ids.isEmpty else { return }
        updateItems(
            ids: ids,
            spec: ["removeTags": cleaned],
            successToast: TroveL10n.f("quickjump.v095.toast.tags_removed", fallback: "已移除标签 #%@", cleaned.joined(separator: ", #"))
        )
    }

    func reorderShelfItem(id sourceId: String, before targetId: String) {
        guard sourceId != targetId,
              let fromIdx = shelfItemIds.firstIndex(of: sourceId),
              let toIdx = shelfItemIds.firstIndex(of: targetId)
        else { return }
        var next = shelfItemIds
        let item = next.remove(at: fromIdx)
        let dest = fromIdx < toIdx ? toIdx : toIdx
        let clampedDest = max(0, min(next.count, dest))
        next.insert(item, at: clampedDest)
        if next != shelfItemIds {
            shelfItemIds = next
            persistShelfItemIds()
        }
    }

    func moveShelfItem(id itemId: String, offset: Int) {
        guard let idx = shelfItemIds.firstIndex(of: itemId) else { return }
        let dest = max(0, min(shelfItemIds.count - 1, idx + offset))
        guard dest != idx else { return }
        var next = shelfItemIds
        let moved = next.remove(at: idx)
        next.insert(moved, at: dest)
        shelfItemIds = next
        persistShelfItemIds()
    }

    /// Creates a new Moodboard laid out in exact item order (used by Drop-Shelf 2.0).
    @discardableResult
    func createMoodboardFromOrderedItemIds(_ itemIds: [String], suggestedName: String? = nil) -> MoodboardDoc? {
        guard guardWritableForLibraryMutation() else { return nil }
        var ordered: [String] = []
        var seen = Set<String>()
        for iid in itemIds where !iid.isEmpty && !isItemHiddenInLockedVault(itemId: iid) && seen.insert(iid).inserted {
            ordered.append(iid)
        }
        guard !ordered.isEmpty else { return nil }

        let baseName = suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String = (baseName?.isEmpty == false)
            ? baseName!
            : TroveL10n.f("shelf.v095.new_board_name", fallback: "暂存画板 %lld", extendedMeta.doc.moodboards.count + 1)

        let cols = max(1, min(4, Int(ceil(sqrt(Double(ordered.count))))))
        let cardW = 220.0
        let gap = 24.0
        var nodes: [MoodboardNode] = []
        nodes.reserveCapacity(ordered.count)
        var colBottomY = [Double](repeating: 48.0, count: cols)

        for (i, iid) in ordered.enumerated() {
            let col = i % cols
            var cardH = 180.0
            if let idx = itemIndex(forItemId: iid), let brief = libHandle?.itemBrief(itemIdx: idx),
               let bw = brief.width, let bh = brief.height, bw > 1, bh > 1
            {
                let ratio = max(0.45, min(2.2, bw / bh))
                cardH = max(110.0, min(320.0, cardW / ratio))
            }
            let x = 48.0 + Double(col) * (cardW + gap)
            let y = colBottomY[col]
            colBottomY[col] = y + cardH + gap
            nodes.append(MoodboardNode(
                id: "n_\(UUID().uuidString.prefix(8))",
                itemId: iid,
                x: x,
                y: y,
                w: cardW,
                h: cardH,
                zIndex: i + 1,
                kind: .image
            ))
        }

        let board = MoodboardDoc(
            id: "mb_\(UUID().uuidString.prefix(8))",
            name: resolvedName,
            items: nodes
        )
        guard commitExtendedMeta({ extendedMeta.upsertMoodboard(board) }) else { return nil }
        activeMoodboardId = board.id
        setScope(.moodboards)
        showToast(TroveL10n.f("shelf.v095.toast.board_created", fallback: "已按暂存架顺序创建情绪板「%@」（%lld 项）", resolvedName, nodes.count), severity: .success)
        return board
    }

    // MARK: - v0.9.5 Asset Link Helper (Lineage / LUT Reference)

    func createAssetLink(
        srcId: String,
        dstId: String,
        linkKind: String,
        completion: (@MainActor (Bool) -> Void)? = nil
    ) {
        guard !srcId.isEmpty, !dstId.isEmpty, srcId != dstId else {
            completion?(false)
            return
        }
        guard guardWritableForLibraryMutation() else {
            completion?(false)
            return
        }
        guard libraryKind != .eagleLegacy else {
            showToast(TroveL10n.t("inspector.v095.links.legacy_unsupported", fallback: "Eagle 经典库不支持双向血缘关联，请迁移至 .trovelib 资源库"), severity: .warning)
            completion?(false)
            return
        }
        guard let lib = libHandle else {
            completion?(false)
            return
        }
        let jdir = journalDir
        let wq = writeQueue
        wq.async { [weak self] in
            let res = lib.runAction(
                name: "asset.link",
                params: [
                    "src_id": srcId,
                    "dst_id": dstId,
                    "link_kind": linkKind,
                ],
                dryRun: false,
                journalDir: jdir
            )
            let ok = FFIJSON.isSuccess(res)
            DispatchQueue.main.async {
                guard let self, self.libHandle === lib else {
                    completion?(false)
                    return
                }
                if ok {
                    self.loadPrimaryInspector(immediate: true)
                }
                completion?(ok)
            }
        }
    }

    // MARK: - v0.9.5 Workspace Scene Presets (`workflow_kv` + Eagle Legacy UserDefaults Fallback)

    static var builtInWorkspacePresets: [WorkspaceScenePreset] {
        [
            WorkspaceScenePreset(
                id: "builtin.darkroom_culling",
                name: TroveL10n.t("preset.v095.darkroom_culling", fallback: "暗房挑片"),
                icon: "camera.aperture",
                lens: WorkspaceLens.mixedWall.rawValue,
                layoutMode: "masonry",
                sort: "btime_desc",
                groupBy: GroupByMode.none.rawValue,
                showSidebar: false,
                showInspector: true,
                cardMetaMode: "minimal",
                builtIn: true,
                updatedAtMs: 5
            ),
            WorkspaceScenePreset(
                id: "builtin.video_rough_cut",
                name: TroveL10n.t("preset.v095.video_rough_cut", fallback: "视频粗剪"),
                icon: "film.stack",
                lens: WorkspaceLens.videoWall.rawValue,
                layoutMode: "masonry",
                sort: "duration_desc",
                groupBy: GroupByMode.none.rawValue,
                showSidebar: true,
                showInspector: true,
                cardMetaMode: "detailed",
                builtIn: true,
                updatedAtMs: 4
            ),
            WorkspaceScenePreset(
                id: "builtin.font_selection",
                name: TroveL10n.t("preset.v095.font_selection", fallback: "字体选型"),
                icon: "textformat.size",
                lens: WorkspaceLens.fontTryoutWall.rawValue,
                layoutMode: "grid",
                sort: "name_asc",
                groupBy: GroupByMode.none.rawValue,
                showSidebar: true,
                showInspector: true,
                cardMetaMode: "standard",
                builtIn: true,
                updatedAtMs: 3
            ),
            WorkspaceScenePreset(
                id: "builtin.sfx_audition",
                name: TroveL10n.t("preset.v095.sfx_audition", fallback: "音效听审"),
                icon: "waveform.path.ecg",
                lens: WorkspaceLens.audioStrip.rawValue,
                layoutMode: "list",
                sort: "duration_asc",
                groupBy: GroupByMode.none.rawValue,
                showSidebar: true,
                showInspector: true,
                cardMetaMode: "standard",
                builtIn: true,
                updatedAtMs: 2
            ),
            WorkspaceScenePreset(
                id: "builtin.minimal_gallery",
                name: TroveL10n.t("preset.v095.minimal_gallery", fallback: "极简画廊"),
                icon: "rectangle.inset.filled",
                lens: WorkspaceLens.mixedWall.rawValue,
                layoutMode: "justified",
                sort: "btime_desc",
                groupBy: GroupByMode.none.rawValue,
                showSidebar: false,
                showInspector: false,
                cardMetaMode: "minimal",
                builtIn: true,
                updatedAtMs: 1
            ),
        ]
    }

    private var workspacePresetsDefaultsKey: String {
        let key: String
        if !extendedMeta.currentLibraryKey.isEmpty {
            key = extendedMeta.currentLibraryKey
        } else if !libraryPath.isEmpty {
            key = TrovePaths.libraryKey(for: URL(fileURLWithPath: libraryPath))
        } else {
            key = "global"
        }
        return "trove.v095.workspacePresets.\(key)"
    }

    private func loadLegacyUserDefaultsPresets() -> [WorkspaceScenePreset] {
        guard let data = UserDefaults.standard.data(forKey: workspacePresetsDefaultsKey),
              let decoded = try? JSONDecoder().decode([WorkspaceScenePreset].self, from: data)
        else { return [] }
        return decoded.filter { !$0.builtIn }
    }

    private func saveLegacyUserDefaultsPresets(_ customPresets: [WorkspaceScenePreset]) {
        guard shouldPersistUserPreferences else { return }
        if let data = try? JSONEncoder().encode(customPresets.filter { !$0.builtIn }) {
            UserDefaults.standard.set(data, forKey: workspacePresetsDefaultsKey)
        }
    }

    func loadWorkspacePresetsForCurrentLibrary() {
        let builtIns = Self.builtInWorkspacePresets
        var customById: [String: WorkspaceScenePreset] = [:]
        if let lib = libHandle, libraryKind != .eagleLegacy,
           let fetched = lib.getWorkspacePresets()
        {
            for p in fetched where !p.builtIn {
                customById[p.id] = p
            }
            if !canMutateManagedStore {
                for p in loadLegacyUserDefaultsPresets() where !p.builtIn && customById[p.id] == nil {
                    customById[p.id] = p
                }
            }
        } else {
            for p in loadLegacyUserDefaultsPresets() where !p.builtIn {
                customById[p.id] = p
            }
        }
        let sortedCustom = customById.values.sorted { lhs, rhs in
            if lhs.updatedAtMs != rhs.updatedAtMs { return lhs.updatedAtMs > rhs.updatedAtMs }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
        let merged = builtIns + sortedCustom
        if workspacePresets != merged {
            workspacePresets = merged
        }
    }

    private static func layoutModeWireString(_ mode: WallLayoutMode) -> String {
        switch mode {
        case .masonry: return "masonry"
        case .grid: return "grid"
        case .justified: return "justified"
        case .list: return "list"
        }
    }

    private static func parseLayoutModeWireString(_ raw: String) -> WallLayoutMode {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "grid", "1": return .grid
        case "justified", "2": return .justified
        case "list", "3": return .list
        default: return .masonry
        }
    }

    var currentCardMetaModeWireString: String {
        if !displayOptions.showName && !displayOptions.showDimensions && !displayOptions.showFileSize {
            return "minimal"
        }
        if displayOptions.showDimensions || displayOptions.showFileSize {
            return "detailed"
        }
        return "standard"
    }

    func applyWorkspacePreset(_ preset: WorkspaceScenePreset) {
        let targetLayout = Self.parseLayoutModeWireString(preset.layoutMode)
        let targetLens = WorkspaceLens(rawValue: preset.lens) ?? .autoAdaptive
        let targetGroupBy = GroupByMode(rawValue: preset.groupBy) ?? .none

        var nextOpts = displayOptions
        nextOpts.layoutMode = targetLayout
        nextOpts.groupBy = targetGroupBy
        switch preset.cardMetaMode.lowercased() {
        case "minimal":
            nextOpts.showName = false
            nextOpts.showDimensions = false
            nextOpts.showFileSize = false
        case "detailed":
            nextOpts.showName = true
            nextOpts.showDimensions = true
            nextOpts.showFileSize = true
        default:
            nextOpts.showName = true
            nextOpts.showDimensions = false
            nextOpts.showFileSize = false
        }
        displayOptions = nextOpts
        saveDisplayOptionsIfAllowed()

        // Parse sort string (`<field>_<asc|desc>`)
        let sortParts = preset.sort.split(separator: "_").map(String.init)
        if sortParts.count >= 2,
           let dir = SortDirection(rawValue: sortParts.last ?? ""),
           let field = SortField(rawValue: sortParts.dropLast().joined(separator: "_"))
        {
            videoShuffleSeed = nil
            watchSortOverride = nil
            sortField = field
            sortDirection = dir
        }

        if scope.isNonWallScope {
            setScope(.all, pushHistory: true)
        }

        let prevResolved = lensState.resolvedLens
        lensState.setLens(targetLens, for: scope, fallbackLayoutMode: targetLayout, persist: shouldPersistUserPreferences)
        releaseLensCachesIfExited(from: prevResolved, to: lensState.resolvedLens)

        preferredSidebarVisible = preset.showSidebar
        inspector.isPresented = preset.showInspector
        activeWorkspacePresetId = preset.id

        recordNavigationStateSnapshot(captureScrollAnchor: true)
        runQueryAndLayout()
        showToast(TroveL10n.f("preset.v095.toast.applied", fallback: "已切换至工作台场景「%@」", preset.name))
    }

    @discardableResult
    func saveCurrentWorkspaceAsPreset(name: String, icon: String, showSidebar: Bool) -> WorkspaceScenePreset? {
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanName.isEmpty else { return nil }
        let preset = WorkspaceScenePreset(
            id: "custom.\(UUID().uuidString.prefix(8).lowercased())",
            name: cleanName,
            icon: icon.isEmpty ? "square.grid.2x2" : icon,
            lens: lensState.resolvedLens.rawValue,
            layoutMode: Self.layoutModeWireString(layoutMode),
            sort: "\(sortField.rawValue)_\(sortDirection.rawValue)",
            groupBy: displayOptions.groupBy.rawValue,
            showSidebar: showSidebar,
            showInspector: showInspector,
            cardMetaMode: currentCardMetaModeWireString,
            builtIn: false,
            updatedAtMs: Int64(Date().timeIntervalSince1970 * 1000)
        )

        let builtIns = Self.builtInWorkspacePresets
        var nextCustom = workspacePresets.filter { !$0.builtIn && $0.id != preset.id }
        nextCustom.insert(preset, at: 0)
        workspacePresets = builtIns + nextCustom
        activeWorkspacePresetId = preset.id

        if let lib = libHandle, libraryKind != .eagleLegacy, canMutateManagedStore {
            writeQueue.async { [weak self] in
                let ok = lib.setWorkspacePreset(preset)
                if !ok {
                    DispatchQueue.main.async {
                        guard let self else { return }
                        var existing = self.loadLegacyUserDefaultsPresets().filter { $0.id != preset.id }
                        existing.insert(preset, at: 0)
                        self.saveLegacyUserDefaultsPresets(existing)
                    }
                }
            }
        } else {
            var existing = loadLegacyUserDefaultsPresets().filter { $0.id != preset.id }
            existing.insert(preset, at: 0)
            saveLegacyUserDefaultsPresets(existing)
        }
        showToast(TroveL10n.f("preset.v095.toast.saved", fallback: "已保存工作台场景「%@」", cleanName), severity: .success)
        return preset
    }

    @discardableResult
    func deleteWorkspacePreset(id: String) -> Bool {
        guard let target = workspacePresets.first(where: { $0.id == id }), !target.builtIn else {
            return false
        }
        workspacePresets.removeAll { $0.id == id }
        if activeWorkspacePresetId == id {
            activeWorkspacePresetId = nil
        }

        // Also purge any local UserDefaults fallback entry with the same ID.
        let remainingLocal = loadLegacyUserDefaultsPresets().filter { $0.id != id }
        saveLegacyUserDefaultsPresets(remainingLocal)

        if let lib = libHandle, libraryKind != .eagleLegacy, canMutateManagedStore {
            writeQueue.async {
                _ = lib.deleteWorkspacePreset(id: id)
            }
        }
        showToast(TroveL10n.f("preset.v095.toast.deleted", fallback: "已删除自定义场景「%@」", target.name))
        return true
    }
}
