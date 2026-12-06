#if TROVE_VERIFY
import AppKit
import Foundation
import SwiftUI
import UniformTypeIdentifiers

@MainActor
func runP01RegressionSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runP01CrossProcessFlock(tempRoot: tempRoot),
        await runP01ExifOrientation6AndOklab(tempRoot: tempRoot),
        await runP01NegationQueryTagAndExt(tempRoot: tempRoot),
        await runP01MoodboardSelectionPreservation(tempRoot: tempRoot),
        await runP01SearchableFolderPickerNoBlank(tempRoot: tempRoot),
    ]
}

// MARK: - 1. Cross-process flock mutual exclusion & zero library pollution

@MainActor
private func runP01CrossProcessFlock(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p01", name: "p01_cross_process_flock") {
        let caseDir = tempRoot.appendingPathComponent("p01_flock", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("FlockTest.library", isDirectory: true)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)
        let journalDir = try E2EProbeUtil.makeTempDir("journal", under: caseDir)
        let seedPNG = caseDir.appendingPathComponent("seed.png")
        let fm = FileManager.default
        try E2EProbeUtil.createEmptyEagleLibrary(at: libURL)

        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: seedPNG, width: 64, height: 64, r: 90, g: 140, b: 220, type: .png),
            "failed to create seed PNG"
        )
        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path),
            "failed to open library"
        )

        let impRes = lib.runAction(name: "import.files", params: ["paths": [seedPNG.path]], dryRun: false, journalDir: journalDir.path)
        try E2EProbeUtil.expect((impRes?["status"] as? String) == "success", "seed import failed")
        let firstId = try E2EProbeUtil.unwrap(lib.itemId(itemIdx: 0), "seed import missing itemId")
        let libKey = try E2EProbeUtil.unwrap(
            (lib.summaryDict()?["library_key"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            "library_key lookup failed"
        )

        let locksDir = TrovePaths.stateRoot().appendingPathComponent("locks", isDirectory: true)
        try? fm.createDirectory(at: locksDir, withIntermediateDirectories: true)
        let lockFile = locksDir.appendingPathComponent("\(libKey).lock")

        // Spawn a separate process holding an exclusive POSIX flock on the exact library lock file for 0.85s.
        // Uses universal `/usr/bin/perl` (native `x86_64` + `arm64e`, zero CLT/xcrun shim dependency under Rosetta 2).
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        let perlScript = """
        use Fcntl qw(:flock);
        use Time::HiRes qw(sleep);
        my $p = $ARGV[0];
        open(my $fh, "+>>", $p) or die "open failed: $!";
        flock($fh, LOCK_EX) or die "flock failed: $!";
        $| = 1;
        print "LOCKED\\n";
        sleep(0.85);
        flock($fh, LOCK_UN);
        close($fh);
        """
        proc.arguments = ["-e", perlScript, lockFile.path]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()
        try proc.run()

        let readyText = String(data: outPipe.fileHandleForReading.availableData, encoding: .utf8) ?? ""
        guard readyText.contains("LOCKED") else {
            proc.terminate()
            proc.waitUntilExit()
            throw ProbeFailure("child flock helper did not signal LOCKED (got: \(readyText))")
        }

        // Attempt a write while child holds the exclusive lock: Rust must block until child releases, then succeed.
        let writeStart = CFAbsoluteTimeGetCurrent()
        let writeResult: [String: Any]? = await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                cont.resume(returning: lib.updateItems(ids: [firstId], spec: ["star": 4], journalDir: journalDir.path))
            }
        }
        let writeWaitSec = CFAbsoluteTimeGetCurrent() - writeStart
        proc.waitUntilExit()

        let statusOk = (writeResult?["status"] as? String) == "success"
        let starAfter = lib.itemBrief(itemIdx: 0)?.star ?? 0
        let libEntries = (try? fm.contentsOfDirectory(atPath: libURL.path)) ?? []
        let hasLockInLib = libEntries.contains { $0.hasSuffix(".lock") || $0 == "locks" }
        let waitedForFlock = writeWaitSec >= 0.50

        let passed = statusOk && starAfter == 4 && waitedForFlock && !hasLockInLib
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? String(format: "blocked %.2fs on cross-process flock, then succeeded cleanly (star=4, 0 lock files in .library)", writeWaitSec)
                : "statusOk=\(statusOk) star=\(starAfter) waitSec=\(String(format: "%.3f", writeWaitSec)) hasLockInLib=\(hasLockInLib)",
            metrics: ["wait_ms": (writeWaitSec * 1000.0).rounded()]
        )
    }
}

// MARK: - 2. EXIF Orientation 6 rotated dimensions + OKLab palette similarity

@MainActor
private func runP01ExifOrientation6AndOklab(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p01", name: "p01_exif_orientation6_oklab") {
        let caseDir = tempRoot.appendingPathComponent("p01_exif_oklab", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("ExifOklab.library", isDirectory: true)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)
        let journalDir = try E2EProbeUtil.makeTempDir("journal", under: caseDir)
        try E2EProbeUtil.createEmptyEagleLibrary(at: libURL)

        let orient6Jpg = caseDir.appendingPathComponent("orient6_red.jpg")
        let redPng = caseDir.appendingPathComponent("solid_red.png")
        let bluePng = caseDir.appendingPathComponent("solid_blue.png")

        // Raw 240x120 landscape pixels with EXIF Orientation=6 (90 deg CW -> displayed 120x240 portrait).
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: orient6Jpg, width: 240, height: 120, r: 220, g: 32, b: 32, type: .jpeg, orientation: 6)
                && E2EProbeUtil.writeSyntheticImage(to: redPng, width: 120, height: 120, r: 215, g: 38, b: 38, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: bluePng, width: 120, height: 120, r: 26, g: 72, b: 224, type: .png),
            "failed to write synthetic test images"
        )
        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path),
            "failed to open library"
        )

        let imp = lib.runAction(
            name: "import.files",
            params: ["paths": [orient6Jpg.path, redPng.path, bluePng.path]],
            dryRun: false,
            journalDir: journalDir.path
        )
        try E2EProbeUtil.expect((imp?["status"] as? String) == "success" && lib.itemCount == 3, "import failed: \(String(describing: imp))")

        var orient6Idx: UInt32?
        var redId: String?
        var blueId: String?
        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            if let b = lib.itemBrief(itemIdx: idx) {
                if b.name == "orient6_red" { orient6Idx = idx }
                if b.name == "solid_red" { redId = b.id }
                if b.name == "solid_blue" { blueId = b.id }
            }
        }

        let oIdx = try E2EProbeUtil.unwrap(orient6Idx, "could not locate imported items by name")
        let rId = try E2EProbeUtil.unwrap(redId, "could not locate imported items by name")
        let bId = try E2EProbeUtil.unwrap(blueId, "could not locate imported items by name")
        let oBrief = try E2EProbeUtil.unwrap(lib.itemBrief(itemIdx: oIdx), "missing orient6 brief")
        let oDetail = try E2EProbeUtil.unwrap(lib.itemDetailDict(itemIdx: oIdx), "missing orient6 detail")

        let dimsRotated = Int(oBrief.width ?? 0) == 120 && Int(oBrief.height ?? 0) == 240
        let palettes = (oDetail["palettes"] as? [[String: Any]]) ?? []
        let hasRedPalette: Bool = {
            guard let first = palettes.first, let rgb = first["color"] as? [NSNumber], rgb.count >= 3 else { return false }
            return rgb[0].intValue > 150 && rgb[1].intValue < 90 && rgb[2].intValue < 90
        }()

        let simHits = lib.oklabSimilar(itemIdx: oIdx, limit: 10)
        let redHit = simHits.first(where: { $0.id == rId })
        let blueHit = simHits.first(where: { $0.id == bId })
        let redFirst = simHits.first?.id == rId
        let distOrdered: Bool = {
            guard let rh = redHit else { return false }
            if let bh = blueHit { return rh.distSq < bh.distSq * 0.25 }
            return rh.distSq < 0.02
        }()

        let passed = dimsRotated && hasRedPalette && redFirst && distOrdered
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "Orientation 6 rotated 240x120 -> 120x240, red palette extracted (\(palettes.count) colors), OKLab ranked red first (distSq=\(String(format: "%.5f", redHit?.distSq ?? -1)))"
                : "dims=\(Int(oBrief.width ?? 0))x\(Int(oBrief.height ?? 0)) (expect 120x240), hasRedPalette=\(hasRedPalette), redFirst=\(redFirst), distOrdered=\(distOrdered)",
            metrics: [
                "width": Int(oBrief.width ?? 0),
                "height": Int(oBrief.height ?? 0),
                "palette_count": palettes.count,
            ]
        )
    }
}

// MARK: - 3. `-tag:` / `-ext:` negation query (+ tag ontology negation)

@MainActor
private func runP01NegationQueryTagAndExt(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p01", name: "p01_negation_query_tag_ext") {
        let caseDir = tempRoot.appendingPathComponent("p01_negation", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("Negation.library", isDirectory: true)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)
        let journalDir = try E2EProbeUtil.makeTempDir("journal", under: caseDir)
        try E2EProbeUtil.createEmptyEagleLibrary(at: libURL)

        let aPath = caseDir.appendingPathComponent("alpha.png")
        let bPath = caseDir.appendingPathComponent("beta.png")
        let cPath = caseDir.appendingPathComponent("gamma.jpg")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: aPath, width: 64, height: 64, r: 200, g: 50, b: 50, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: bPath, width: 64, height: 64, r: 50, g: 200, b: 50, type: .png)
                && E2EProbeUtil.writeSyntheticImage(to: cPath, width: 64, height: 64, r: 50, g: 50, b: 200, type: .jpeg),
            "failed to create test assets"
        )
        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path),
            "failed to open library"
        )

        _ = lib.runAction(name: "import.files", params: ["paths": [aPath.path, bPath.path, cPath.path]], dryRun: false, journalDir: journalDir.path)

        var idByName: [String: String] = [:]
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)) { idByName[b.name] = b.id }
        }
        let aId = try E2EProbeUtil.unwrap(idByName["alpha"], "missing imported items")
        let bId = try E2EProbeUtil.unwrap(idByName["beta"], "missing imported items")
        let cId = try E2EProbeUtil.unwrap(idByName["gamma"], "missing imported items")

        _ = lib.updateItems(ids: [aId], spec: ["tags": ["hero", "ui"]], journalDir: journalDir.path)
        _ = lib.updateItems(ids: [bId], spec: ["tags": ["photo"]], journalDir: journalDir.path)
        _ = lib.updateItems(ids: [cId], spec: ["tags": ["hero"]], journalDir: journalDir.path)

        func queryNames(_ q: String) -> Set<String> {
            guard let qh = lib.runQueryV2(q: q, sort: "name_asc") else { return [] }
            var names = Set<String>()
            for p in 0..<qh.total {
                if let idx = qh.itemIdx(at: p), let b = lib.itemBrief(itemIdx: idx) { names.insert(b.name) }
            }
            return names
        }

        let negTag = queryNames("-tag:hero")
        let negExt = queryNames("-ext:png")
        let combo = queryNames("tag:hero -ext:jpg")

        // Also verify AppState ontology negation: visual -> hero, searching "-tag:visual" excludes alpha & gamma.
        let appState = AppState()
        appState.isLiveUITestMode = true
        appState.openLibrary(path: libURL.path)
        let opened = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            appState.libHandle != nil && !appState.isLoadingLibrary && appState.matchedTotal == 3
        }
        var ontologyNegNames = Set<String>()
        if opened {
            appState.extendedMeta.addTagParent(child: "hero", parent: "visual")
            appState.searchText = "-tag:visual"
            appState.runQueryAndLayout()
            if let qh = appState.queryHandle, let h = appState.libHandle {
                for p in 0..<qh.total {
                    if let idx = qh.itemIdx(at: p), let b = h.itemBrief(itemIdx: idx) { ontologyNegNames.insert(b.name) }
                }
            }
            appState.libraryWatcher?.stop()
        }

        let passed = (negTag == ["beta"]) && (negExt == ["gamma"]) && (combo == ["alpha"]) && (opened && ontologyNegNames == ["beta"])
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "-tag:hero -> {beta}, -ext:png -> {gamma}, tag:hero -ext:jpg -> {alpha}, ontology -tag:visual -> {beta}"
                : "negTag=\(negTag) negExt=\(negExt) combo=\(combo) ontologyNeg=\(ontologyNegNames) opened=\(opened)"
        )
    }
}

// MARK: - 4. Moodboard selection preservation across scope switch

@MainActor
private func runP01MoodboardSelectionPreservation(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p01", name: "p01_moodboard_selection_preservation") {
        let caseDir = tempRoot.appendingPathComponent("p01_moodboard_sel", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("MoodboardSel.library", isDirectory: true)
        let journalDir = try E2EProbeUtil.makeTempDir("journal", under: caseDir)
        try E2EProbeUtil.createEmptyEagleLibrary(at: libURL)

        var paths: [String] = []
        for i in 0..<3 {
            let p = caseDir.appendingPathComponent("card_\(i).png")
            _ = E2EProbeUtil.writeSyntheticImage(to: p, width: 80, height: 80, r: UInt8(60 + i * 60), g: 120, b: 180, type: .png)
            paths.append(p.path)
        }
        if let seedLib = TroveLibraryHandle(path: libURL.path, cacheDir: caseDir.appendingPathComponent("cache").path) {
            _ = seedLib.runAction(name: "import.files", params: ["paths": paths], dryRun: false, journalDir: journalDir.path)
        }

        let appState = AppState()
        appState.isLiveUITestMode = true
        appState.openLibrary(path: libURL.path)
        defer { appState.libraryWatcher?.stop() }

        let opened = await E2EProbeUtil.waitUntil(timeout: 5.0) {
            appState.libHandle != nil && !appState.isLoadingLibrary && appState.matchedTotal == 3
        }
        try E2EProbeUtil.expect(opened, "failed to open library in AppState")
        let qh = try E2EProbeUtil.unwrap(appState.queryHandle, "missing queryHandle")
        let idx0 = try E2EProbeUtil.unwrap(qh.itemIdx(at: 0), "missing item 0")
        let idx1 = try E2EProbeUtil.unwrap(qh.itemIdx(at: 1), "missing item 1")

        appState.setSelection([idx0, idx1], primary: idx0)
        let beforeCount = appState.selectedItemIndices.count

        appState.setScope(.moodboards)
        let preservedCount = appState.preservedLibrarySelection.count
        let candCount = appState.moodboardCandidateSelectionCount
        let canAdd = appState.canAddSelectionToMoodboard
        let added = appState.addSelectedToMoodboard()
        let boardItems = appState.extendedMeta.doc.moodboards.first?.items.count ?? 0

        appState.setScope(.all)
        let clearedAfterReturn = appState.preservedLibrarySelection.isEmpty

        let passed = beforeCount == 2 && preservedCount == 2 && candCount == 2 && canAdd && added == 2 && boardItems == 2 && clearedAfterReturn
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "selected 2 items -> .moodboards preserved 2 -> addSelectedToMoodboard added 2 -> cleared on return to .all"
                : "before=\(beforeCount) preserved=\(preservedCount) cand=\(candCount) canAdd=\(canAdd) added=\(added) boardItems=\(boardItems) cleared=\(clearedAfterReturn)"
        )
    }
}

// MARK: - 5. SearchableFolderPicker empty-match compact state (zero blank scroll area, zero 40-item truncation)

@MainActor
private func runP01SearchableFolderPickerNoBlank(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p01", name: "p01_searchable_folder_picker_no_blank") {
        E2EProbeUtil.ensureHeadlessAppKit()

        let folders: [FlatFolderItem] = (0..<65).map { i in
            FlatFolderItem(
                id: String(format: "f-%02d", i),
                name: String(format: "Design-%02d", i),
                depth: i % 3 == 0 ? 0 : 1,
                count: i + 1,
                own: i + 1
            )
        }

        var pickedFolder: FlatFolderItem? = nil
        let picker = SearchableFolderPicker(
            folders: folders,
            noneOptionTitle: "无默认文件夹",
            isNoneSelected: true,
            onSelectNone: {},
            onSelect: { pickedFolder = $0 }
        ) {
            Text("选择文件夹")
        }
        .padding(20)
        .frame(width: 240, height: 80)

        let win = E2EProbeUtil.makeOffscreenWindow(width: 320, height: 140)
        let host = NSHostingView(rootView: picker)
        host.frame = NSRect(x: 0, y: 0, width: 320, height: 140)
        win.contentView = host
        win.orderBack(nil)
        win.displayIfNeeded()
        host.layoutSubtreeIfNeeded()
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.12)
        defer {
            for cw in win.childWindows ?? [] { cw.orderOut(nil) }
            win.orderOut(nil)
        }

        @MainActor func findPopoverWindow(existing: Set<ObjectIdentifier>) -> NSWindow? {
            if let child = (win.childWindows ?? []).first(where: { $0.contentView != nil }) { return child }
            return NSApp.windows.first { w in w !== win && !existing.contains(ObjectIdentifier(w)) && w.contentView != nil }
        }

        @MainActor func visibleScrollViewCount(in root: NSView) -> Int {
            E2EProbeUtil.findSubviews(ofType: NSScrollView.self, in: root)
                .filter { !$0.isHiddenOrHasHiddenAncestor && $0.frame.height > 8.0 }
                .count
        }

        // Trigger SwiftUI Button via synthetic left-click at host center (macOS 15 SwiftUI display-list Button).
        let beforeWins = Set(NSApp.windows.map(ObjectIdentifier.init))
        let pt = host.convert(NSPoint(x: host.bounds.midX, y: host.bounds.midY), to: nil)
        let nowTs = ProcessInfo.processInfo.systemUptime
        if let downEv = NSEvent.mouseEvent(
            with: .leftMouseDown, location: pt, modifierFlags: [], timestamp: nowTs,
            windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1.0
        ),
        let upEv = NSEvent.mouseEvent(
            with: .leftMouseUp, location: pt, modifierFlags: [], timestamp: nowTs + 0.01,
            windowNumber: win.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0.0
        ) {
            win.sendEvent(downEv)
            win.sendEvent(upEv)
        }

        var popWin: NSWindow? = nil
        _ = await E2EProbeUtil.waitUntil(timeout: 2.0) {
            popWin = findPopoverWindow(existing: beforeWins)
            return popWin != nil
        }
        let popoverWindow = try E2EProbeUtil.unwrap(popWin, "popover window failed to present after synthetic click in offscreen host")
        let popContent = try E2EProbeUtil.unwrap(popoverWindow.contentView, "popover contentView missing")
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.18)
        popContent.layoutSubtreeIfNeeded()

        // Initial state (65 folders): must present scrollable list with full height.
        let initialScrollViews = visibleScrollViewCount(in: popContent)
        let initialHeight = popContent.frame.height
        let initialStateOk = initialScrollViews >= 1 && initialHeight >= 220.0

        let searchField = try E2EProbeUtil.unwrap(
            E2EProbeUtil.findSubviews(ofType: NSTextField.self, in: popContent).first(where: { $0.isEditable }),
            "could not locate editable search NSTextField inside popover"
        )

        @MainActor func setSearch(_ text: String) async {
            if searchField.currentEditor() == nil { _ = popoverWindow.makeFirstResponder(searchField) }
            if let editor = searchField.currentEditor() as? NSTextView {
                editor.string = text
                editor.didChangeText()
            } else {
                searchField.stringValue = text
                NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: searchField)
                searchField.delegate?.controlTextDidChange?(Notification(name: NSControl.textDidChangeNotification, object: searchField))
            }
            await E2EProbeUtil.pumpMainRunLoop(seconds: 0.20)
            popContent.layoutSubtreeIfNeeded()
        }

        // Step A: Non-matching query while noneOptionTitle != nil -> ScrollView must disappear & popover must shrink compactly (no blank list).
        await setSearch("__zzzz_nonexistent_folder__")
        let scrollViewsOnMiss = visibleScrollViewCount(in: popContent)
        let unmatchedHeight = popContent.frame.height
        let compactWhenUnmatched = scrollViewsOnMiss == 0
            && unmatchedHeight <= 180.0
            && unmatchedHeight < initialHeight - 60.0

        // Step B: Search for 65th folder ("Design-64") -> ScrollView returns (zero 40-item truncation), Return submits selection.
        await setSearch("Design-64")
        let visibleScrollViewsOn64 = E2EProbeUtil.findSubviews(ofType: NSScrollView.self, in: popContent)
            .filter { !$0.isHiddenOrHasHiddenAncestor && $0.frame.height > 8.0 }
        let scrollViewsOn64 = visibleScrollViewsOn64.count
        let found64 = scrollViewsOn64 >= 1

        if let editor = searchField.currentEditor() as? NSTextView {
            editor.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        } else if let act = searchField.action {
            searchField.sendAction(act, to: searchField.target)
        }
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.15)

        if pickedFolder == nil, let sv = visibleScrollViewsOn64.first {
            let rowY: CGFloat = sv.isFlipped ? 20.0 : (sv.bounds.maxY - 20.0)
            let clickPt = sv.convert(NSPoint(x: sv.bounds.midX, y: rowY), to: nil)
            let ts = ProcessInfo.processInfo.systemUptime
            if let downEv = NSEvent.mouseEvent(
                with: .leftMouseDown, location: clickPt, modifierFlags: [], timestamp: ts,
                windowNumber: popoverWindow.windowNumber, context: nil, eventNumber: 11, clickCount: 1, pressure: 1.0
            ),
            let upEv = NSEvent.mouseEvent(
                with: .leftMouseUp, location: clickPt, modifierFlags: [], timestamp: ts + 0.01,
                windowNumber: popoverWindow.windowNumber, context: nil, eventNumber: 12, clickCount: 1, pressure: 0.0
            ) {
                popoverWindow.sendEvent(downEv)
                popoverWindow.sendEvent(upEv)
                await E2EProbeUtil.pumpMainRunLoop(seconds: 0.15)
            }
        }

        let passed = initialStateOk && compactWhenUnmatched && found64 && pickedFolder?.id == "f-64"
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? String(format: "initial 65 folders (sv=%d, h=%.0fpt) -> unmatched shrunk to compact empty notice (sv=0, h=%.0fpt) -> Design-64 matched (sv=%d) & submitted", initialScrollViews, initialHeight, unmatchedHeight, scrollViewsOn64)
                : "initial=(sv=\(initialScrollViews),h=\(String(format: "%.1f", initialHeight))) unmatched=(sv=\(scrollViewsOnMiss),h=\(String(format: "%.1f", unmatchedHeight))) found64=(sv=\(scrollViewsOn64)) picked=\(pickedFolder?.id ?? "nil")",
            metrics: [
                "initial_height_pt": Double(initialHeight.rounded()),
                "unmatched_height_pt": Double(unmatchedHeight.rounded()),
                "folder_count": folders.count,
            ]
        )
    }
}
#endif
