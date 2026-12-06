#if TROVE_VERIFY
import AppKit
import Foundation
import UniformTypeIdentifiers

// MARK: - Suite: ingest (Embedded Loopback HTTP Server)

@MainActor
func runIngestProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [await runIngestHTTPEndpointsSecurityCollectDedup(tempRoot: tempRoot)]
}

@MainActor
private func runIngestHTTPEndpointsSecurityCollectDedup(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "ingest", name: "ingest_http_endpoints_security_collect_dedup") {
        let caseDir = tempRoot.appendingPathComponent("ingest_http", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("IngestHttp.library", isDirectory: true)
        try E2EProbeUtil.createEmptyEagleLibrary(at: libURL)

        let prevAllowPrivate = getenv("TROVE_ALLOW_PRIVATE_FETCH").map { String(cString: $0) }
        setenv("TROVE_ALLOW_PRIVATE_FETCH", "1", 1)
        defer {
            if let prevAllowPrivate { setenv("TROVE_ALLOW_PRIVATE_FETCH", prevAllowPrivate, 1) }
            else { unsetenv("TROVE_ALLOW_PRIVATE_FETCH") }
        }

        let mockServer = VerifyLoopbackHTTPServer()
        let mockPng = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 110, height: 80, r: 235, g: 95, b: 60, type: .png),
            "failed to encode mock PNG"
        )
        try E2EProbeUtil.expect(mockServer.start(), "failed to start local mock image server")
        mockServer.register(path: "/mock_card.png", contentType: "image/png", body: mockPng)
        defer { mockServer.stop() }

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, timeout: 5.0)
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        // Create a target folder so /api/folders and folderId routing are verified end-to-end
        let folderRes = lib.runAction(name: "folder.create", params: ["name": "Collected"], dryRun: false, journalDir: appState.journalDir)
        let targetFolderId = E2EProbeUtil.extractId(from: folderRes, keys: ["folder", "result"])
        appState.refreshSummary()

        // Start embedded loopback HTTP server on an OS-assigned random port (0)
        let started = appState.ingestManager.startHTTPServer(preferredPort: 0, fallbackSpan: 0, authToken: nil)
        let port = appState.ingestManager.activePort
        try E2EProbeUtil.expect(started && port > 0, "failed to start embedded HTTP server on random port (started=\(started) port=\(port))")

        // 1) GET /api/health, /api/library, /api/folders + zero CORS + Connection: close + forbidden legacy routes
        let healthResp = verifySendRawHTTP(port: port, method: "GET", path: "/api/health")
        let healthData = healthResp?.jsonDict?["data"] as? [String: Any]
        let healthOk = healthResp?.statusCode == 200
            && (healthData?["ok"] as? Bool) == true
            && (healthData?["engine"] as? String) == "trove-native"
            && healthResp?.headers["access-control-allow-origin"] == nil
            && healthResp?.headers["connection"]?.lowercased() == "close"

        let libResp = verifySendRawHTTP(port: port, method: "GET", path: "/api/library")
        let libOk = libResp?.statusCode == 200 && (libResp?.jsonDict?["status"] as? String) == "success"

        let foldersResp = verifySendRawHTTP(port: port, method: "GET", path: "/api/folders")
        let foldersOk = foldersResp?.statusCode == 200
            && (foldersResp?.jsonDict?["status"] as? String) == "success"
            && (foldersResp?.bodyString.contains("Collected") == true)

        let stats404 = verifySendRawHTTP(port: port, method: "GET", path: "/api/stats")?.statusCode == 404
        let shutdown404 = verifySendRawHTTP(port: port, method: "POST", path: "/api/shutdown", body: Data("{}".utf8))?.statusCode == 404

        // 2) Spoofed Host / Origin / Sec-Fetch-Site MUST return 403
        let badHostResp = verifySendRawHTTP(port: port, method: "GET", path: "/api/health", headers: [("Host", "evil.example.com:\(port)")])
        let badOriginResp = verifySendRawHTTP(port: port, method: "GET", path: "/api/health", headers: [("Origin", "https://evil.example.com")])
        let badSiteResp = verifySendRawHTTP(port: port, method: "GET", path: "/api/health", headers: [("Sec-Fetch-Site", "cross-site")])
        let security403Ok = badHostResp?.statusCode == 403 && badOriginResp?.statusCode == 403 && badSiteResp?.statusCode == 403

        // 3) POST /api/collect (local mock image) + incremental callback + deduplication
        var collectPayload: [String: Any] = [
            "items": [["url": "http://127.0.0.1:\(mockServer.port)/mock_card.png", "title": "MockWebCard"]],
            "tags": ["web-clip"],
        ]
        if !targetFolderId.isEmpty { collectPayload["folderId"] = targetFolderId }
        let collectBody = (try? JSONSerialization.data(withJSONObject: collectPayload)) ?? Data()
        let collectHeaders: [(String, String)] = [
            ("Content-Type", "application/json"),
            ("Origin", "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
            ("Sec-Fetch-Site", "none"),
        ]

        let collectResp1 = await Task.detached(priority: .userInitiated) {
            verifySendRawHTTP(port: port, method: "POST", path: "/api/collect", headers: collectHeaders, body: collectBody, timeoutSec: 10)
        }.value
        let c1Data = collectResp1?.jsonDict?["data"] as? [String: Any]
        let c1Imported = (c1Data?["imported"] as? NSNumber)?.intValue ?? 0
        let c1Ok = collectResp1?.statusCode == 200 && (collectResp1?.jsonDict?["status"] as? String) == "success" && c1Imported == 1

        let callbackRefreshed = await E2EProbeUtil.waitUntil(timeout: 3.0) {
            appState.ingestManager.sessionIngestedCount >= 1
                && appState.aliveCount >= 1
                && !appState.ingestManager.recentIngests.isEmpty
        }
        let taggedOk: Bool = {
            guard lib.itemCount >= 1, let brief = lib.itemBrief(itemIdx: 0) else { return false }
            return brief.tags.contains("web-clip")
        }()

        // Re-collect exact same image -> must deduplicate (imported == 0, itemCount stays 1)
        let collectResp2 = await Task.detached(priority: .userInitiated) {
            verifySendRawHTTP(port: port, method: "POST", path: "/api/collect", headers: collectHeaders, body: collectBody, timeoutSec: 10)
        }.value
        let c2Data = collectResp2?.jsonDict?["data"] as? [String: Any]
        let c2Imported = (c2Data?["imported"] as? NSNumber)?.intValue ?? -1
        let dedupOk = collectResp2?.statusCode == 200 && c2Imported == 0 && lib.itemCount == 1

        // 4) Optional X-Trove-Token toggle: missing token -> 401, valid token -> 200
        appState.ingestManager.setTokenRequired(true)
        let tok = appState.ingestManager.authToken
        let noTokCode = verifySendRawHTTP(port: port, method: "GET", path: "/api/library")?.statusCode ?? 0
        let withTokCode = verifySendRawHTTP(port: port, method: "GET", path: "/api/library", headers: [("X-Trove-Token", tok)])?.statusCode ?? 0
        let tokenAuthOk = !tok.isEmpty && noTokCode == 401 && withTokCode == 200
        appState.ingestManager.setTokenRequired(false)

        let passed = healthOk && libOk && foldersOk && stats404 && shutdown404
            && security403Ok && c1Ok && callbackRefreshed && taggedOk && dedupOk && tokenAuthOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "port=\(port): health/library/folders 200, stats/shutdown 404, bad Host/Origin/Sec-Fetch-Site 403, collect+callback+dedup+token auth ok"
                : "health=\(healthOk) lib=\(libOk) folders=\(foldersOk) stats404=\(stats404) shut404=\(shutdown404) sec403=\(security403Ok)(h=\(badHostResp?.statusCode ?? -1),o=\(badOriginResp?.statusCode ?? -1),s=\(badSiteResp?.statusCode ?? -1)) c1=\(c1Ok)(code=\(collectResp1?.statusCode ?? -1),imp=\(c1Imported)) cb=\(callbackRefreshed) tag=\(taggedOk) dedup=\(dedupOk)(c2Imp=\(c2Imported),cnt=\(lib.itemCount)) tok=\(tokenAuthOk)(\(noTokCode)/\(withTokCode))",
            metrics: ["bound_port": Int(port), "lib_items": lib.itemCount]
        )
    }
}

// MARK: - Suite: watch (Watch Folder StabilityGate & Anti-Loop Guard)

@MainActor
func runWatchProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [await runWatchFolderCrdownloadRenameAndSelfGuard(tempRoot: tempRoot)]
}

@MainActor
private func runWatchFolderCrdownloadRenameAndSelfGuard(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "watch", name: "watch_folder_crdownload_rename_self_guard") {
        let caseDir = tempRoot.appendingPathComponent("watch_folder", isDirectory: true)
        let libURL = caseDir.appendingPathComponent("WatchLib.library", isDirectory: true)
        let watchDir = try E2EProbeUtil.makeTempDir("WatchDrop", under: caseDir)
        try E2EProbeUtil.createEmptyEagleLibrary(at: libURL)

        let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, timeout: 5.0)
        defer {
            appState.ingestManager.setWatchEnabled(false)
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }

        // 1) Anti-loop guard: refuse watching library itself, inside library, or ancestor containing library
        let selfRes = appState.ingestManager.addWatchRule(dir: libURL.path)
        let insideRes = appState.ingestManager.addWatchRule(dir: libURL.appendingPathComponent("images").path)
        let ancestorRes = appState.ingestManager.addWatchRule(dir: caseDir.path)

        let selfRejected: Bool = { if case .failure(.insideCurrentLibrary) = selfRes { return true }; return false }()
        let insideRejected: Bool = { if case .failure(.insideCurrentLibrary) = insideRes { return true }; return false }()
        let ancestorRejected: Bool = { if case .failure(.containsCurrentLibrary) = ancestorRes { return true }; return false }()

        // 2) Add legitimate watch folder with autoTags=["auto-watch"], importExisting=false, then enable watch
        let addRes = appState.ingestManager.addWatchRule(
            dir: watchDir.path, mode: .copy, folderId: nil, preserveSubdirs: true, autoTags: ["auto-watch"], importExisting: false
        )
        guard case .success = addRes else {
            throw ProbeFailure("failed to add valid watch rule: \(addRes)")
        }
        appState.ingestManager.setWatchEnabled(true)
        await E2EProbeUtil.pumpMainRunLoop(seconds: 0.35)

        // 3) Write temporary `.crdownload` file -> MUST NOT trigger import
        let pngData = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 96, height: 96, r: 65, g: 195, b: 120, type: .png),
            "failed to encode test PNG"
        )
        let crFile = watchDir.appendingPathComponent("pending_download.crdownload")
        let finalFile = watchDir.appendingPathComponent("final_artwork.png")
        try? pngData.write(to: crFile, options: .atomic)
        _ = appState.ingestManager.scanWatchFoldersNow()
        await E2EProbeUtil.pumpMainRunLoop(seconds: 1.1)
        let ignoredCrdownload = (lib.itemCount == 0)

        // 4) Atomically rename `.crdownload` -> `.png` -> StabilityGate debounce -> auto-import & auto-tag
        try FileManager.default.moveItem(at: crFile, to: finalFile)

        var nudgedScan = false
        let renameStart = CFAbsoluteTimeGetCurrent()
        let importedAfterRename = await E2EProbeUtil.waitUntil(timeout: 7.0, pollInterval: 0.05) {
            if !nudgedScan && (CFAbsoluteTimeGetCurrent() - renameStart) > 1.8 && lib.itemCount == 0 {
                nudgedScan = true
                _ = appState.ingestManager.scanWatchFoldersNow()
            }
            return lib.itemCount == 1 && appState.aliveCount == 1
        }

        let brief = lib.itemCount >= 1 ? lib.itemBrief(itemIdx: 0) : nil
        let nameAndTagOk = brief?.name == "final_artwork"
            && brief?.ext.lowercased() == "png"
            && (brief?.tags.contains("auto-watch") == true)

        let passed = selfRejected && insideRejected && ancestorRejected
            && ignoredCrdownload && importedAfterRename && nameAndTagOk
        return ProbeCaseOutcome(
            passed: passed,
            detail: passed
                ? "self/inside/ancestor watch blocked; .crdownload ignored; atomic rename -> final_artwork.png auto-imported with #auto-watch"
                : "selfRej=\(selfRejected) insideRej=\(insideRejected) ancRej=\(ancestorRejected) ignoredCr=\(ignoredCrdownload) imported=\(importedAfterRename)(libCnt=\(lib.itemCount),alive=\(appState.aliveCount)) brief=\(brief?.name ?? "nil").\(brief?.ext ?? "") tags=\(brief?.tags ?? [])",
            metrics: ["lib_items": lib.itemCount]
        )
    }
}
#endif
