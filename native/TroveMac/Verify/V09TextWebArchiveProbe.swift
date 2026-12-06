#if TROVE_VERIFY
import AppKit
import Compression
import CoreGraphics
import CTroveFFI
import Foundation
import ImageIO
import UniformTypeIdentifiers

// MARK: - Suite: p4_text_web_archive (Phase 4 D7 Prompt/Books/Code + D8 Archives/Web + Loopback v3 + MCP 2.0)

@MainActor
func runV09TextWebArchiveProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    [
        await runP4PromptRenderBidirectionalLinksAndMcpNoMcp(tempRoot: tempRoot),
        await runP4CbzEpubXxeSafetyAndMoodboardPageExcerpt(tempRoot: tempRoot),
        await runP4ZipCbzSecurityGuardsExtractAndMcpBlock(tempRoot: tempRoot),
        await runP4LoopbackCollectV3AndWebArchiveSanitization(tempRoot: tempRoot),
    ]
}

// MARK: - Case 1: Prompt Template {{var}} Rendering, Bidirectional asset_links(prompt_output), MCP trove://prompts & NO_MCP

@MainActor
private func runP4PromptRenderBidirectionalLinksAndMcpNoMcp(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p4_text_web_archive", name: "p4_prompt_render_bidirectional_links_and_mcp_nomcp") {
        let caseDir = try E2EProbeUtil.makeTempDir("p4_prompt_mcp", under: tempRoot)
        let cacheDir = try E2EProbeUtil.makeTempDir("cache", under: caseDir)
        let mcpStateDir = try E2EProbeUtil.makeTempDir("mcp_state", under: caseDir)
        let seedsDir = try E2EProbeUtil.makeTempDir("seeds", under: caseDir)

        // 1) Swift PromptTemplateEngine verification ({{subject}} + {{style:cinematic}} default fallback)
        let templateBody = "Render {{subject}} in {{style:cinematic}} lighting, volumetric dusk"
        let slots = PromptTemplateEngine.extractSlots(from: templateBody)
        let renderedDefault = PromptTemplateEngine.render(template: templateBody, values: ["subject": "Cyber Samurai"])
        let renderedCustom = PromptTemplateEngine.render(template: templateBody, values: ["subject": "Cyber Samurai", "style": "sumi-e"])
        let swiftEngineOk = (slots.count == 2)
            && (slots[0].name == "subject" && slots[0].defaultValue.isEmpty)
            && (slots[1].name == "style" && slots[1].defaultValue == "cinematic")
            && (renderedDefault == "Render Cyber Samurai in cinematic lighting, volumetric dusk")
            && (renderedCustom == "Render Cyber Samurai in sumi-e lighting, volumetric dusk")

        // 2) Seed managed vault with public prompt + linked real PNG + NO_MCP secret prompt
        let heroPngURL = seedsDir.appendingPathComponent("hero_output.png")
        let libURL = try E2EProbeUtil.makeTempManagedLib(under: caseDir, name: "PromptMcpVault")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: heroPngURL, width: 96, height: 96, r: 65, g: 135, b: 225, type: .png),
            "failed creating PromptMcpVault.trovelib or hero_output.png"
        )
        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle(path: libURL.path, cacheDir: cacheDir.path),
            "failed creating PromptMcpVault.trovelib or hero_output.png"
        )

        let pubFolderId = E2EProbeUtil.extractId(from: lib.runAction(name: "folder.create", params: ["name": "PublicPrompts"], dryRun: false, journalDir: nil))
        let secFolderId = E2EProbeUtil.extractId(from: lib.runAction(name: "folder.create", params: ["name": "SecretPromptsNDA"], dryRun: false, journalDir: nil))
        _ = lib.runAction(
            name: "folder.set_privacy",
            params: ["fid": secFolderId, "ai_indexing_allowed": false, "mcp_visible": false, "cloud_ai_allowed": false],
            dryRun: false,
            journalDir: nil
        )

        let impRes = lib.runAction(
            name: "import.files",
            params: ["paths": [heroPngURL.path], "folder_id": pubFolderId],
            dryRun: false,
            journalDir: nil
        )
        let heroImgId = try E2EProbeUtil.unwrap(
            E2EProbeUtil.extractImportedIds(from: impRes).first,
            "failed importing hero_output.png"
        )

        let pubPromptId = E2EProbeUtil.extractId(from: lib.createVirtualAsset(
            kind: .promptTemplate, name: "CinematicHeroPrompt", bodyText: templateBody, folders: [pubFolderId], journalDir: nil
        ))
        let secPromptId = E2EProbeUtil.extractId(from: lib.createVirtualAsset(
            kind: .promptTemplate, name: "SecretNDAPrompt",
            bodyText: "Confidential {{codename}} NDA_PROMPT_LEAK_GUARD_9911", folders: [secFolderId], journalDir: nil
        ))
        let linkRes = lib.runAction(
            name: "asset.link",
            params: ["src_id": pubPromptId, "dst_id": heroImgId, "link_kind": "prompt_output"],
            dryRun: false,
            journalDir: nil
        )
        _ = lib.checkpoint(truncate: true)

        // Verify bidirectional `asset_links` visible from BOTH prompt & output image
        var promptLinks: [AssetLinkRecord] = []
        var imgLinks: [AssetLinkRecord] = []
        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            guard let b = lib.itemBrief(itemIdx: idx) else { continue }
            if b.id == pubPromptId {
                promptLinks = TroveLibraryHandle.parseLinks(from: lib.itemDetailDict(itemIdx: idx))
            } else if b.id == heroImgId {
                imgLinks = TroveLibraryHandle.parseLinks(from: lib.itemDetailDict(itemIdx: idx))
            }
        }
        let bidirectionalLinkOk = ((linkRes?["status"] as? String) == "success")
            && promptLinks.contains(where: { $0.srcAssetId == pubPromptId && $0.dstAssetId == heroImgId && $0.linkKind == "prompt_output" })
            && imgLinks.contains(where: { $0.srcAssetId == pubPromptId && $0.dstAssetId == heroImgId && $0.linkKind == "prompt_output" })

        // 3) Run in-place `--mcp` verifying `prompt_render`, `resources/read` (`trove://prompts`), and NO_MCP zero-oracle isolation
        let mcpRequests: [[String: Any]] = [
            [
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": "2025-03-26", "capabilities": [:], "clientInfo": ["name": "P4Probe", "version": "1.0"]],
            ],
            ["jsonrpc": "2.0", "method": "notifications/initialized", "params": [:]],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/call", "params": [
                "name": "prompt_render",
                "arguments": ["id": pubPromptId, "vars": ["subject": "Cyber Samurai", "style": "sumi-e"]],
            ]],
            ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": [
                "name": "prompt_render",
                "arguments": ["id": pubPromptId, "vars": ["subject": "Cyber Samurai"]],
            ]],
            ["jsonrpc": "2.0", "id": 4, "method": "resources/read", "params": [
                "uri": "trove://prompts",
            ]],
            ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": [
                "name": "prompt_render",
                "arguments": ["id": secPromptId, "vars": ["codename": "OMEGA"]],
            ]],
            ["jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": [
                "name": "prompt_render",
                "arguments": ["id": "NONEXISTENT_PROMPT_ID_999", "vars": ["codename": "OMEGA"]],
            ]],
        ]

        let mcpExec = await Task.detached(priority: .userInitiated) {
            E2EProbeUtil.runInPlaceMCP(
                libraryPath: libURL.path,
                requests: mcpRequests,
                allowWrite: true,
                stateDir: mcpStateDir.path
            )
        }.value

        let pubRenderCustom = E2EProbeUtil.parseMCPToolResult(mcpExec.responses[2])
        let pubRenderDefault = E2EProbeUtil.parseMCPToolResult(mcpExec.responses[3])
        let pubRenderedCustomText = (pubRenderCustom.obj?["rendered"] as? String) ?? ""
        let pubRenderedDefaultText = (pubRenderDefault.obj?["rendered"] as? String) ?? ""
        let mcpRenderOk = !pubRenderCustom.isError
            && pubRenderedCustomText.contains("Cyber Samurai")
            && pubRenderedCustomText.contains("sumi-e")
            && !pubRenderedCustomText.contains("{{")
            && !pubRenderDefault.isError
            && pubRenderedDefaultText.contains("Cyber Samurai")
            && pubRenderedDefaultText.contains("cinematic")
            && !pubRenderedDefaultText.contains("{{")

        let promptsRes = mcpExec.responses[4]?["result"] as? [String: Any]
        let promptsContents = (promptsRes?["contents"] as? [[String: Any]]) ?? []
        let promptsText = (promptsContents.first?["text"] as? String) ?? ""
        let promptsResourceOk = promptsText.contains(pubPromptId)
            && promptsText.contains("CinematicHeroPrompt")
            && !promptsText.contains(secPromptId)
            && !promptsText.contains("SecretNDAPrompt")
            && !promptsText.contains("NDA_PROMPT_LEAK_GUARD_9911")

        let secRender = E2EProbeUtil.parseMCPToolResult(mcpExec.responses[5])
        let nonExistRender = E2EProbeUtil.parseMCPToolResult(mcpExec.responses[6])
        let zeroOracleOk = secRender.isError
            && nonExistRender.isError
            && secRender.text.replacingOccurrences(of: secPromptId, with: "<ID>")
                == nonExistRender.text.replacingOccurrences(of: "NONEXISTENT_PROMPT_ID_999", with: "<ID>")
            && !mcpExec.rawStdout.contains("NDA_PROMPT_LEAK_GUARD_9911")
            && !mcpExec.rawStdout.contains("SecretNDAPrompt")

        let passed = swiftEngineOk && bidirectionalLinkOk && mcpExec.exitCode == 0
            && mcpRenderOk && promptsResourceOk && zeroOracleOk
        let detail = passed
            ? "PromptTemplateEngine {{subject}}/{{style:cinematic}} OK, bidirectional asset_links(prompt_output) OK, MCP prompt_render + trove://prompts + NO_MCP zero-oracle 0-leak PASS"
            : "swiftEng=\(swiftEngineOk) biLink=\(bidirectionalLinkOk)(p=\(promptLinks.count),i=\(imgLinks.count)) rc=\(mcpExec.exitCode) mcpRen=\(mcpRenderOk)(custom='\(pubRenderedCustomText)',def='\(pubRenderedDefaultText)') resPrompts=\(promptsResourceOk) oracle=\(zeroOracleOk)"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "prompt_slots": slots.count,
                "prompt_links": promptLinks.count,
                "image_links": imgLinks.count,
            ]
        )
    }
}

// MARK: - Case 2: CBZ (3 Pages) & EPUB + XXE Safety + MoodboardPageExcerptService & Display P3 PNG Export

@MainActor
private func runP4CbzEpubXxeSafetyAndMoodboardPageExcerpt(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p4_text_web_archive", name: "p4_cbz_epub_xxe_safety_and_moodboard_page_excerpt") {
        let caseDir = try E2EProbeUtil.makeTempDir("p4_cbz_epub_excerpt", under: tempRoot)
        let bookRoot = try E2EProbeUtil.makeTempDir("BookShelfInPlace", under: caseDir)
        let exportDir = try E2EProbeUtil.makeTempDir("moodboard_exports", under: caseDir)
        let fm = FileManager.default

        let png1 = try E2EProbeUtil.unwrap(E2EProbeUtil.encodeImageData(width: 120, height: 160, r: 215, g: 90, b: 60, type: .png), "failed synthesizing page PNGs")
        let png2 = try E2EProbeUtil.unwrap(E2EProbeUtil.encodeImageData(width: 120, height: 160, r: 55, g: 165, b: 220, type: .png), "failed synthesizing page PNGs")
        let png3 = try E2EProbeUtil.unwrap(E2EProbeUtil.encodeImageData(width: 120, height: 160, r: 85, g: 195, b: 120, type: .png), "failed synthesizing page PNGs")
        let coverPng = try E2EProbeUtil.unwrap(E2EProbeUtil.encodeImageData(width: 100, height: 140, r: 150, g: 90, b: 210, type: .png), "failed synthesizing page PNGs")

        // 1) Synthesize 3-page CBZ, valid EPUB, and malicious XXE EPUB
        let cbzURL = bookRoot.appendingPathComponent("artbook_3pages.cbz")
        let epubURL = bookRoot.appendingPathComponent("clean_handbook.epub")
        let xxeEpubURL = bookRoot.appendingPathComponent("xxe_attack.epub")

        let containerXML = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="OEBPS/content.opf" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        let cleanOPF = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>Trove Design Manual</dc:title>
            <dc:creator>Trove Press</dc:creator>
            <meta name="cover" content="cover-img"/>
          </metadata>
          <manifest>
            <item id="cover-img" href="cover.png" media-type="image/png" properties="cover-image"/>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="ch1"/>
          </spine>
        </package>
        """
        let cleanChapter = """
        <?xml version="1.0" encoding="UTF-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <body>
            <h1>Chapter 1</h1>
            <p>EPUB_CLEAN_PROSE_NEEDLE_7741 grid typography and visual rhythm.</p>
          </body>
        </html>
        """
        let xxeOPF = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE package [
          <!ENTITY xxe SYSTEM "file:///etc/passwd">
          <!ENTITY bomb "XXE_FORBIDDEN_EXPANSION_9922">
        ]>
        <package xmlns="http://www.idpf.org/2007/opf" version="3.0">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>&xxe; &bomb; SafeTitle</dc:title>
          </metadata>
          <manifest>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="ch1"/></spine>
        </package>
        """
        let xxeChapter = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE html [
          <!ENTITY xxe SYSTEM "file:///etc/passwd">
          <!ENTITY bomb "XXE_FORBIDDEN_EXPANSION_9922">
        ]>
        <html xmlns="http://www.w3.org/1999/xhtml">
          <body><p>&xxe; &bomb; SafeFallbackText</p></body>
        </html>
        """

        try p4WriteZipArchive(to: cbzURL, entries: [
            P4ZipEntrySpec(name: "page_01.png", data: png1),
            P4ZipEntrySpec(name: "page_02.png", data: png2),
            P4ZipEntrySpec(name: "page_03.png", data: png3),
        ])
        try p4WriteZipArchive(to: epubURL, entries: [
            P4ZipEntrySpec(name: "mimetype", data: Data("application/epub+zip".utf8)),
            P4ZipEntrySpec(name: "META-INF/container.xml", data: Data(containerXML.utf8)),
            P4ZipEntrySpec(name: "OEBPS/content.opf", data: Data(cleanOPF.utf8)),
            P4ZipEntrySpec(name: "OEBPS/cover.png", data: coverPng),
            P4ZipEntrySpec(name: "OEBPS/ch1.xhtml", data: Data(cleanChapter.utf8)),
        ])
        try p4WriteZipArchive(to: xxeEpubURL, entries: [
            P4ZipEntrySpec(name: "mimetype", data: Data("application/epub+zip".utf8)),
            P4ZipEntrySpec(name: "META-INF/container.xml", data: Data(containerXML.utf8)),
            P4ZipEntrySpec(name: "OEBPS/content.opf", data: Data(xxeOPF.utf8)),
            P4ZipEntrySpec(name: "OEBPS/ch1.xhtml", data: Data(xxeChapter.utf8)),
        ])

        let filesBefore = E2EProbeUtil.snapshotDirectoryTree(root: bookRoot)

        // 2) Verify Swift ZipEmbeddedDecoder CBZ page listing & cover extraction
        let cbzPages = ZipEmbeddedDecoder.listCBZImageEntries(atPath: cbzURL.path)
        let page2Data = ZipEmbeddedDecoder.extractCBZPageData(atPath: cbzURL.path, pageIndex: 1)
        let epubCoverData = ZipEmbeddedDecoder.extractPreferredCoverData(atPath: epubURL.path, ext: "epub")
        let page2CG: CGImage? = page2Data.flatMap { d in
            CGImageSourceCreateWithData(d as CFData, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) }
        }
        let swiftZipBooksOk = (cbzPages == ["page_01.png", "page_02.png", "page_03.png"])
            && (page2CG?.width == 120 && page2CG?.height == 160)
            && (epubCoverData == coverPng)

        // 3) Mount BookShelfInPlace via AppState (In-Place) to validate Rust CBZ/EPUB probes, XXE fail-safe & Moodboard excerpt
        let appState = AppState()
        appState.isLiveUITestMode = true
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }
        let mountRes = await appState.mountInPlaceFolder(path: bookRoot.path, name: "BookShelfInPlace")
        let mountedOk: Bool
        switch mountRes {
        case .success: mountedOk = true
        case .failure: mountedOk = false
        }
        try E2EProbeUtil.expect(mountedOk, "failed mounting BookShelfInPlace via AppState.mountInPlaceFolder")
        let lib = try E2EProbeUtil.unwrap(appState.libHandle, "failed mounting BookShelfInPlace via AppState.mountInPlaceFolder")
        _ = lib.reconcilePaths(fullScan: true)
        _ = lib.checkpoint(truncate: true)

        let summary = lib.summaryDict()
        let libId = (summary?["library_id"] as? String) ?? (summary?["library_key"] as? String) ?? ""
        let catalogPath = TrovePaths.stateRoot()
            .appendingPathComponent("inplace", isDirectory: true)
            .appendingPathComponent(libId, isDirectory: true)
            .appendingPathComponent("catalog.sqlite")
            .path

        var cbzItemId = ""
        var cbzPageCount = 0
        var epubItemId = ""
        var xxeItemId = ""
        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            guard let b = lib.itemBrief(itemIdx: idx) else { continue }
            let dm = TroveLibraryHandle.parseDomainMeta(from: lib.itemDetailDict(itemIdx: idx))
            if b.name.lowercased().contains("artbook_3pages") {
                cbzItemId = b.id
                cbzPageCount = dm?.pageCount ?? 0
            } else if b.name.lowercased().contains("clean_handbook") {
                epubItemId = b.id
            } else if b.name.lowercased().contains("xxe_attack") {
                xxeItemId = b.id
            }
        }

        let qPages = lib.runQueryV2(q: "pages>=3")?.total ?? -1
        let epubExtractedText = epubItemId.isEmpty
            ? ""
            : (E2EProbeUtil.sqliteScalarString(
                dbPath: catalogPath,
                sql: "SELECT GROUP_CONCAT(text, ' ') FROM asset_text_content WHERE asset_id = ?;",
                bindText: epubItemId
            ) ?? "")
        let xxeExtractedText = xxeItemId.isEmpty
            ? ""
            : (E2EProbeUtil.sqliteScalarString(
                dbPath: catalogPath,
                sql: "SELECT GROUP_CONCAT(text, ' ') FROM asset_text_content WHERE asset_id = ?;",
                bindText: xxeItemId
            ) ?? "")

        let rustCbzEpubOk = !cbzItemId.isEmpty
            && (cbzPageCount == 3)
            && (qPages >= 1)
            && epubExtractedText.contains("EPUB_CLEAN_PROSE_NEEDLE_7741")
            && !xxeExtractedText.contains("root:")
            && !xxeExtractedText.contains("XXE_FORBIDDEN_EXPANSION_9922")

        // 4) MoodboardPageExcerptService -> STATE_DIR/moodboard_excerpts/ (In-Place 0 pollution) + Display P3 PNG export
        var excerptOk = false
        var exportedPngOk = false
        var exportedIsDisplayP3 = false
        if let cg = page2CG, !cbzItemId.isEmpty,
           let node = MoodboardPageExcerptService.addPageExcerpt(
               cgImage: cg, bookItemId: cbzItemId, bookTitle: "Artbook", pageNumber: 2, appState: appState
           )
        {
            let excerptPath = node.excerptImagePath ?? ""
            let canonExcerpt = URL(fileURLWithPath: excerptPath).resolvingSymlinksInPath().standardizedFileURL.path
            let canonState = TrovePaths.stateRoot().resolvingSymlinksInPath().standardizedFileURL.path
            let canonBookRoot = bookRoot.resolvingSymlinksInPath().standardizedFileURL.path

            excerptOk = (node.kind == .pageExcerpt)
                && (node.sourcePageNumber == 2)
                && fm.fileExists(atPath: excerptPath)
                && canonExcerpt.hasPrefix(canonState)
                && canonExcerpt.contains("moodboard_excerpts")
                && !canonExcerpt.hasPrefix(canonBookRoot)

            if let board = appState.extendedMeta.doc.moodboards.first {
                let outPng = exportDir.appendingPathComponent("moodboard_excerpt_p3.png")
                let wrote = MoodboardCanvasExporter.exportPNG(
                    board: board, appState: appState, to: outPng, scale: 2.0, isDark: true
                )
                if wrote,
                   let src = CGImageSourceCreateWithURL(outPng as CFURL, nil),
                   let outCG = CGImageSourceCreateImageAtIndex(src, 0, nil)
                {
                    exportedIsDisplayP3 = (outCG.colorSpace?.name == CGColorSpace.displayP3)
                    exportedPngOk = (outCG.width > 0 && outCG.height > 0) && exportedIsDisplayP3
                }
            }
        }

        // Give fire-and-forget asset.link task a brief beat to settle
        try? await Task.sleep(nanoseconds: 120_000_000)
        let filesAfter = E2EProbeUtil.snapshotDirectoryTree(root: bookRoot)
        let zeroPollutionOk = (filesBefore == filesAfter) && (filesAfter.count == 3)

        let passed = swiftZipBooksOk && rustCbzEpubOk && excerptOk && exportedPngOk && zeroPollutionOk
        let detail = passed
            ? "CBZ(3p)/EPUB verified (XXE fail-safe, prose extracted, pages>=3), MoodboardPageExcerptService wrote to STATE_DIR/moodboard_excerpts/, MoodboardCanvasExporter exported Display P3 PNG, In-Place 0-byte pollution"
            : "swiftZip=\(swiftZipBooksOk)(pages=\(cbzPages)) rustBook=\(rustCbzEpubOk)(cbzP=\(cbzPageCount),qP=\(qPages),epubLen=\(epubExtractedText.count),xxeLen=\(xxeExtractedText.count)) excerpt=\(excerptOk) exportPng=\(exportedPngOk)(p3=\(exportedIsDisplayP3)) zeroPol=\(zeroPollutionOk)"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "cbz_page_count": cbzPageCount,
                "epub_text_len": epubExtractedText.count,
            ]
        )
    }
}

// MARK: - Case 3: Malicious ZIP/CBZ Fail-Closed (Zip-Slip / Symlink / Decompression Bomb), Safe Extract & MCP Block

@MainActor
private func runP4ZipCbzSecurityGuardsExtractAndMcpBlock(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p4_text_web_archive", name: "p4_zip_cbz_security_guards_extract_and_mcp_block") {
        let caseDir = try E2EProbeUtil.makeTempDir("p4_zip_security", under: tempRoot)
        let archiveRoot = try E2EProbeUtil.makeTempDir("ArchiveSecInPlace", under: caseDir)
        let externalOutDir = try E2EProbeUtil.makeTempDir("external_extract_out", under: caseDir)
        _ = try E2EProbeUtil.makeTempDir("mcp_state", under: caseDir)
        let fm = FileManager.default

        let previewPng = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 64, height: 64, r: 90, g: 150, b: 230, type: .png),
            "failed encoding preview PNG"
        )

        // 1) Synthesize 1 clean ZIP + 3 malicious ZIP/CBZ samples (zip-slip, Unix symlink, >100x 6 MiB zero bomb)
        let cleanZipURL = archiveRoot.appendingPathComponent("clean_pack.zip")
        let zipSlipURL = archiveRoot.appendingPathComponent("malicious_zipslip.zip")
        let symlinkZipURL = archiveRoot.appendingPathComponent("malicious_symlink.zip")
        let bombCbzURL = archiveRoot.appendingPathComponent("malicious_bomb.cbz")

        // 6 MiB of zero bytes compressed with raw RFC-1951 DEFLATE -> ~6 KiB (~1000x ratio >> 100x & > 4 MiB)
        let bombRaw = Data(count: 6 * 1024 * 1024)
        let bombDeflated = try E2EProbeUtil.unwrap(p4DeflateRaw(bombRaw), "failed compressing 6 MiB decompression bomb fixture")

        try p4WriteZipArchive(to: cleanZipURL, entries: [
            P4ZipEntrySpec(name: "readme.txt", data: Data("Hello Trove Archive".utf8)),
            P4ZipEntrySpec(name: "preview.png", data: previewPng),
        ])
        try p4WriteZipArchive(to: zipSlipURL, entries: [
            P4ZipEntrySpec(name: "../escape.txt", data: Data("ESCAPED".utf8)),
        ])
        try p4WriteZipArchive(to: symlinkZipURL, entries: [
            P4ZipEntrySpec(name: "link_passwd", data: Data("/etc/passwd".utf8), versionMadeBy: 0x031E, externalAttrs: UInt32(0o120777) << 16),
        ])
        try p4WriteZipArchive(to: bombCbzURL, entries: [
            P4ZipEntrySpec(name: "page_01.bin", data: bombRaw, method: 8, precompressedData: bombDeflated),
        ])

        let filesBefore = E2EProbeUtil.snapshotDirectoryTree(root: archiveRoot)

        // 2) Verify Swift ZipEmbeddedDecoder fail-closed on all 3 malicious archives + clean read
        let swiftCleanList = ZipEmbeddedDecoder.listEntries(atPath: cleanZipURL.path)
        let swiftCleanReadme = ZipEmbeddedDecoder.extractEntryData(atPath: cleanZipURL.path, entryName: "readme.txt")
        let swiftZipSlipBlocked = ZipEmbeddedDecoder.listEntries(atPath: zipSlipURL.path).isEmpty
            && (ZipEmbeddedDecoder.extractEntryData(atPath: zipSlipURL.path, entryName: "../escape.txt") == nil)
        let swiftSymlinkBlocked = ZipEmbeddedDecoder.listEntries(atPath: symlinkZipURL.path).isEmpty
            && (ZipEmbeddedDecoder.extractEntryData(atPath: symlinkZipURL.path, entryName: "link_passwd") == nil)
        let swiftBombBlocked = (ZipEmbeddedDecoder.extractEntryData(atPath: bombCbzURL.path, entryName: "page_01.bin") == nil)

        let swiftGuardOk = (swiftCleanList.count == 2)
            && (swiftCleanReadme == Data("Hello Trove Archive".utf8))
            && swiftZipSlipBlocked && swiftSymlinkBlocked && swiftBombBlocked

        // 3) Open In-Place & test Rust archive.list + archive.extract_entry (blocking In-Place root + malicious ZIPs)
        let lib = try E2EProbeUtil.unwrap(
            TroveLibraryHandle.openInPlace(rootDir: archiveRoot.path),
            "openInPlace failed on ArchiveSecInPlace"
        )
        _ = lib.reconcilePaths(fullScan: true)
        _ = lib.checkpoint(truncate: true)

        var idByName: [String: String] = [:]
        for i in 0..<lib.itemCount {
            if let b = lib.itemBrief(itemIdx: UInt32(i)) { idByName[b.name.lowercased()] = b.id }
        }
        let cleanId = idByName["clean_pack"] ?? ""
        let slipId = idByName["malicious_zipslip"] ?? ""
        let symId = idByName["malicious_symlink"] ?? ""
        let bombId = idByName["malicious_bomb"] ?? ""

        let listCleanRes = lib.runAction(name: "archive.list", params: ["id": cleanId], dryRun: false, journalDir: nil)
        let listCleanText = listCleanRes.flatMap { try? JSONSerialization.data(withJSONObject: $0) }.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let rustListCleanOk = !cleanId.isEmpty
            && ((listCleanRes?["status"] as? String) == "success")
            && listCleanText.contains("readme.txt")
            && listCleanText.contains("preview.png")

        // MUST reject extracting into In-Place root!
        let extractInPlaceRes = lib.runAction(
            name: "archive.extract_entry",
            params: ["id": cleanId, "entry_path": "readme.txt", "dest_dir": archiveRoot.path],
            dryRun: false, journalDir: nil
        )
        let inPlaceExtractBlockedOk = ((extractInPlaceRes?["status"] as? String) != "success")
            && !fm.fileExists(atPath: archiveRoot.appendingPathComponent("readme.txt").path)

        // MUST succeed extracting into external directory outside In-Place root!
        let extractExtRes = lib.runAction(
            name: "archive.extract_entry",
            params: ["id": cleanId, "entry_path": "readme.txt", "dest_dir": externalOutDir.path],
            dryRun: false, journalDir: nil
        )
        let extractedBytes = (try? Data(contentsOf: externalOutDir.appendingPathComponent("readme.txt"))) ?? Data()
        let extExtractOk = ((extractExtRes?["status"] as? String) == "success")
            && (extractedBytes == Data("Hello Trove Archive".utf8))

        // Malicious archives MUST fail-closed on Rust archive.extract_entry
        let rustSlipBlocked = slipId.isEmpty || ((lib.runAction(
            name: "archive.extract_entry",
            params: ["id": slipId, "entry_path": "../escape.txt", "dest_dir": externalOutDir.path],
            dryRun: false, journalDir: nil
        )?["status"] as? String) != "success")
            && !fm.fileExists(atPath: caseDir.appendingPathComponent("escape.txt").path)

        let rustSymBlocked = symId.isEmpty || ((lib.runAction(
            name: "archive.extract_entry",
            params: ["id": symId, "entry_path": "link_passwd", "dest_dir": externalOutDir.path],
            dryRun: false, journalDir: nil
        )?["status"] as? String) != "success")

        let rustBombBlocked = bombId.isEmpty || ((lib.runAction(
            name: "archive.extract_entry",
            params: ["id": bombId, "entry_path": "page_01.bin", "dest_dir": externalOutDir.path],
            dryRun: false, journalDir: nil
        )?["status"] as? String) != "success")
            && !fm.fileExists(atPath: externalOutDir.appendingPathComponent("page_01.bin").path)

        let rustArchiveOk = rustListCleanOk && inPlaceExtractBlockedOk && extExtractOk
            && rustSlipBlocked && rustSymBlocked && rustBombBlocked

        // 4) MCP archive_inspect succeeds on clean_pack while archive.extract_entry is strictly blocked
        let mcpRequests: [[String: Any]] = [
            [
                "jsonrpc": "2.0", "id": 1, "method": "initialize",
                "params": ["protocolVersion": "2025-03-26", "capabilities": [:], "clientInfo": ["name": "P4ArchiveProbe", "version": "1.0"]],
            ],
            ["jsonrpc": "2.0", "method": "notifications/initialized", "params": [:]],
            ["jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": [:]],
            ["jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": [
                "name": "archive_inspect",
                "arguments": ["id": cleanId],
            ]],
            ["jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": [
                "name": "archive.extract_entry",
                "arguments": ["id": cleanId, "entry_path": "readme.txt", "dest_dir": externalOutDir.path],
            ]],
            ["jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": [
                "name": "action_run",
                "arguments": [
                    "action": "archive.extract_entry",
                    "params": ["id": cleanId, "entry_path": "readme.txt", "dest_dir": externalOutDir.path],
                ],
            ]],
        ]
        let selfBin = CommandLine.arguments[0]
        let sharedStateDir = TrovePaths.stateRoot().path
        let mcpExec = await Task.detached(priority: .userInitiated) {
            E2EProbeUtil.runMCPProcess(
                executablePath: selfBin,
                arguments: ["--mcp", "--lib", archiveRoot.path, "--inplace", "--allow-write", "--state-dir", sharedStateDir],
                requests: mcpRequests
            )
        }.value

        let toolNames: Set<String> = {
            let res = mcpExec.responses[2]?["result"] as? [String: Any]
            let tools = (res?["tools"] as? [[String: Any]]) ?? []
            return Set(tools.compactMap { $0["name"] as? String })
        }()
        let mcpInspect = E2EProbeUtil.parseMCPToolResult(mcpExec.responses[3])
        let mcpDirectExtract = E2EProbeUtil.parseMCPToolResult(mcpExec.responses[4])
        let mcpActionExtract = E2EProbeUtil.parseMCPToolResult(mcpExec.responses[5])
        let mcpArchiveOk = (mcpExec.exitCode == 0)
            && !toolNames.contains("archive.extract_entry")
            && !mcpInspect.isError
            && mcpInspect.text.contains("readme.txt")
            && mcpDirectExtract.isError
            && mcpActionExtract.isError

        let filesAfter = E2EProbeUtil.snapshotDirectoryTree(root: archiveRoot)
        let zeroPollutionOk = (filesBefore == filesAfter) && (filesAfter.count == 4)

        let passed = swiftGuardOk && rustArchiveOk && mcpArchiveOk && zeroPollutionOk
        let detail = passed
            ? "ZIP/CBZ security verified: Swift ZipEmbeddedDecoder & Rust archive.* blocked zip-slip/symlink/6MiB-deflate-bomb(\(bombDeflated.count)B), refused In-Place root extract, safely extracted to external dir, MCP archive_inspect OK & archive.extract_entry blocked"
            : "swift=\(swiftGuardOk)(slip=\(swiftZipSlipBlocked),sym=\(swiftSymlinkBlocked),bomb=\(swiftBombBlocked)) rust=\(rustArchiveOk)(list=\(rustListCleanOk),inPlBlk=\(inPlaceExtractBlockedOk),ext=\(extExtractOk),slip=\(rustSlipBlocked),sym=\(rustSymBlocked),bomb=\(rustBombBlocked)) mcp=\(mcpArchiveOk)(rc=\(mcpExec.exitCode),insp=\(!mcpInspect.isError),blk=\(mcpDirectExtract.isError && mcpActionExtract.isError)) zeroPol=\(zeroPollutionOk)"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "bomb_compressed_bytes": bombDeflated.count,
                "bomb_uncompressed_bytes": bombRaw.count,
            ]
        )
    }
}

// MARK: - Case 4: Loopback Collect v3 (/api/health capabilities, /api/collect/asset, /api/collect/upload web_archive sanitization)

@MainActor
private func runP4LoopbackCollectV3AndWebArchiveSanitization(tempRoot: URL) async -> E2ECaseResult {
    await E2EProbeUtil.runCase(suite: "p4_text_web_archive", name: "p4_loopback_collect_v3_and_web_archive_sanitization") {
        let caseDir = try E2EProbeUtil.makeTempDir("p4_loopback_v3", under: tempRoot)
        let inPlaceRoot = try E2EProbeUtil.makeTempDir("LoopbackV3InPlace", under: caseDir)

        let seedPngURL = inPlaceRoot.appendingPathComponent("seed_anchor.png")
        try E2EProbeUtil.expect(
            E2EProbeUtil.writeSyntheticImage(to: seedPngURL, width: 64, height: 64, r: 80, g: 120, b: 200, type: .png),
            "failed creating seed/cover PNGs"
        )
        let coverPngData = try E2EProbeUtil.unwrap(
            E2EProbeUtil.encodeImageData(width: 96, height: 64, r: 230, g: 110, b: 60, type: .png),
            "failed creating seed/cover PNGs"
        )
        let coverB64 = coverPngData.base64EncodedString()
        let filesBefore = E2EProbeUtil.snapshotDirectoryTree(root: inPlaceRoot)

        let appState = AppState()
        appState.isLiveUITestMode = true
        defer {
            appState.ingestManager.shutdown()
            appState.libraryWatcher?.stop()
        }
        let mountRes = await appState.mountInPlaceFolder(path: inPlaceRoot.path, name: "LoopbackV3InPlace")
        let mountedOk: Bool
        switch mountRes {
        case .success: mountedOk = true
        case .failure: mountedOk = false
        }
        try E2EProbeUtil.expect(mountedOk, "failed mounting LoopbackV3InPlace via AppState.mountInPlaceFolder")
        let lib = try E2EProbeUtil.unwrap(appState.libHandle, "failed mounting LoopbackV3InPlace via AppState.mountInPlaceFolder")

        let started = appState.ingestManager.startHTTPServer(preferredPort: 0, fallbackSpan: 0, authToken: nil)
        let port = appState.ingestManager.activePort
        try E2EProbeUtil.expect(started && port > 0, "failed starting loopback HTTP server (started=\(started), port=\(port))")

        let extHeaders: [(String, String)] = [
            ("Content-Type", "application/json"),
            ("Origin", "chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"),
            ("Sec-Fetch-Site", "none"),
        ]

        func postJSON(_ path: String, _ obj: [String: Any]) async -> VerifyRawHTTPResponse? {
            let body = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data()
            return await Task.detached(priority: .userInitiated) {
                verifySendRawHTTP(port: port, method: "POST", path: path, headers: extHeaders, body: body, timeoutSec: 10)
            }.value
        }

        // 1) GET /api/health -> assert 4 new v3 capabilities
        let healthResp = await Task.detached(priority: .userInitiated) {
            verifySendRawHTTP(port: port, method: "GET", path: "/api/health")
        }.value
        let healthData = healthResp?.jsonDict?["data"] as? [String: Any]
        let caps = Set((healthData?["capabilities"] as? [String]) ?? [])
        let requiredCaps: Set<String> = ["collect_bookmark", "collect_snippet", "collect_palette", "collect_archive"]
        let healthCapsOk = (healthResp?.statusCode == 200) && requiredCaps.isSubset(of: caps)

        // 2) POST /api/collect/asset (bookmark with coverBase64 -> In-Place state_attachments/ 0 pollution)
        let bookmarkResp = await postJSON("/api/collect/asset", [
            "kind": "bookmark",
            "title": "Trove Loopback Bookmark",
            "url": "https://design.example.com/system",
            "coverBase64": coverB64,
            "tags": ["ref-bm"],
        ])
        let bookmarkOk = (bookmarkResp?.statusCode == 200) && ((bookmarkResp?.jsonDict?["status"] as? String) == "success")

        // 3) POST /api/collect/asset (snippet with {{var}} & codeLang -> searchable via FTS5/query)
        let snippetResp = await postJSON("/api/collect/asset", [
            "kind": "snippet",
            "title": "Rust Shader Snippet",
            "bodyText": "fn render_{{pass}}() { /* UNIQUE_LOOPBACK_SNIPPET_8821 */ }",
            "codeLang": "rust",
        ])
        let snippetOk = (snippetResp?.statusCode == 200) && ((snippetResp?.jsonDict?["status"] as? String) == "success")

        // 4) POST /api/collect/asset (palette -> Virtual palette with OKLab colors)
        let paletteResp = await postJSON("/api/collect/asset", [
            "kind": "palette",
            "title": "Studio Neon Palette",
            "colors": ["#1D4ED8", "#F97316", "#10B981", "#F43F5E"],
            "bodyJson": ["colors": ["#1D4ED8", "#F97316", "#10B981", "#F43F5E"]],
        ])
        let paletteOk = (paletteResp?.statusCode == 200) && ((paletteResp?.jsonDict?["status"] as? String) == "success")

        // 5) POST /api/collect/upload: regular upload channel MUST reject text/html with 4xx!
        let evilHtmlB64 = Data("""
        <!doctype html>
        <html>
          <head>
            <meta http-equiv="refresh" content="0;url=https://evil.example.com/phish">
            <script>window.stolen = "SCRIPT_SHOULD_BE_STRIPPED_9944";</script>
            <title>Saved Reference</title>
          </head>
          <body>
            <h1>Trove Offline Guide</h1>
            <p>WEB_ARCHIVE_CLEAN_BODY_5519 preserved text content.</p>
          </body>
        </html>
        """.utf8).base64EncodedString()

        let regularHtmlResp = await postJSON("/api/collect/upload", [
            "title": "SneakyHTML",
            "mimeType": "text/html",
            "dataBase64": evilHtmlB64,
        ])
        let regularHtmlRejected4xxOk = (regularHtmlResp?.statusCode ?? 0) >= 400
            && (regularHtmlResp?.statusCode ?? 0) < 500

        // 6) POST /api/collect/upload with explicit kind="web_archive" & mimeType="text/html" -> 200,
        //    strips <script> & <meta http-equiv="refresh">, sets SANDBOX_ACTIVE, extracts body text!
        let archiveUploadResp = await postJSON("/api/collect/upload", [
            "kind": "web_archive",
            "mimeType": "text/html",
            "title": "Saved Offline Guide",
            "url": "https://docs.example.com/offline-guide",
            "dataBase64": evilHtmlB64,
            "coverBase64": coverB64,
        ])
        let archiveUploadHttpOk = (archiveUploadResp?.statusCode == 200)
            && ((archiveUploadResp?.jsonDict?["status"] as? String) == "success")

        // Reload / inspect catalog state after collect calls
        _ = lib.checkpoint(truncate: true)
        let summary = lib.summaryDict()
        let libId = (summary?["library_id"] as? String) ?? (summary?["library_key"] as? String) ?? ""
        let catalogPath = TrovePaths.stateRoot()
            .appendingPathComponent("inplace", isDirectory: true)
            .appendingPathComponent(libId, isDirectory: true)
            .appendingPathComponent("catalog.sqlite")
            .path

        let snippetSearchOk = (lib.runQueryV2(q: "UNIQUE_LOOPBACK_SNIPPET_8821")?.total ?? 0) >= 1
            || ((E2EProbeUtil.sqliteScalarInt64(dbPath: catalogPath, sql: "SELECT COUNT(*) FROM asset_payloads WHERE body_text LIKE '%UNIQUE_LOOPBACK_SNIPPET_8821%';") ?? 0) >= 1)

        // Verify SANDBOX_ACTIVE + cleaned HTML + extracted web_text for uploaded web_archive
        var archiveSandboxTraitOk = false
        var archiveCleanedHtmlOk = false
        let archiveWebTextRows = E2EProbeUtil.sqliteScalarInt64(
            dbPath: catalogPath,
            sql: "SELECT COUNT(*) FROM asset_text_content WHERE text LIKE '%WEB_ARCHIVE_CLEAN_BODY_5519%';"
        ) ?? 0
        for i in 0..<lib.itemCount {
            let idx = UInt32(i)
            guard let b = lib.itemBrief(itemIdx: idx) else { continue }
            let det = lib.itemDetailDict(itemIdx: idx)
            let traits = TroveLibraryHandle.parseTraits(from: det)
            if b.name.lowercased().contains("saved offline guide") || traits.contains(.sandboxActive) {
                if traits.contains(.sandboxActive) { archiveSandboxTraitOk = true }
                if let path = (det?["path"] as? String) ?? lib.originalPath(itemIdx: idx),
                   let storedHtml = try? String(contentsOfFile: path, encoding: .utf8)
                {
                    let low = storedHtml.lowercased()
                    archiveCleanedHtmlOk = !low.contains("<script")
                        && !low.contains("script_should_be_stripped_9944")
                        && !low.contains("http-equiv=\"refresh\"")
                        && storedHtml.contains("WEB_ARCHIVE_CLEAN_BODY_5519")
                }
            }
        }

        let filesAfter = E2EProbeUtil.snapshotDirectoryTree(root: inPlaceRoot)
        let zeroPollutionOk = (filesBefore == filesAfter) && (filesAfter.count == 1)

        let passed = healthCapsOk && bookmarkOk && snippetOk && snippetSearchOk && paletteOk
            && regularHtmlRejected4xxOk && archiveUploadHttpOk
            && archiveSandboxTraitOk && archiveCleanedHtmlOk && (archiveWebTextRows >= 1)
            && zeroPollutionOk

        let detail = passed
            ? "Loopback Collect v3 verified: 4 new /api/health caps, /api/collect/asset (bookmark+state_attachments/snippet/palette), /api/collect/upload blocked non-archive HTML (4xx), sanitized web_archive (0 <script>/refresh, SANDBOX_ACTIVE, web_text indexed) & In-Place 0-byte pollution"
            : "caps=\(healthCapsOk)(\(caps.sorted())) bm=\(bookmarkOk)(rc=\(bookmarkResp?.statusCode ?? -1)) snip=\(snippetOk)(q=\(snippetSearchOk)) pal=\(paletteOk) regHtml4xx=\(regularHtmlRejected4xxOk)(rc=\(regularHtmlResp?.statusCode ?? -1)) archUp=\(archiveUploadHttpOk)(rc=\(archiveUploadResp?.statusCode ?? -1)) sandbox=\(archiveSandboxTraitOk) cleanHtml=\(archiveCleanedHtmlOk) webTxt=\(archiveWebTextRows) zeroPol=\(zeroPollutionOk)(files=\(filesAfter.keys.sorted()))"

        return ProbeCaseOutcome(
            passed: passed,
            detail: detail,
            metrics: [
                "health_caps_count": caps.count,
                "regular_html_status": regularHtmlResp?.statusCode ?? -1,
                "web_text_rows": Int(archiveWebTextRows),
            ]
        )
    }
}

// MARK: - Pure-Swift ZIP Writer & Raw DEFLATE Helpers

private struct P4ZipEntrySpec {
    let name: String
    let data: Data
    var method: UInt16 = 0 // 0 = STORED, 8 = DEFLATE
    var versionMadeBy: UInt16 = 0x031E // Unix, ZIP 3.0
    var externalAttrs: UInt32 = UInt32(0o100644) << 16 // regular file
    var precompressedData: Data? = nil
}

private func p4DeflateRaw(_ input: Data) -> Data? {
    let dstCapacity = max(4096, input.count + 1024)
    var outBuf = Data(count: dstCapacity)
    let encodedSize: Int = outBuf.withUnsafeMutableBytes { dstRaw in
        input.withUnsafeBytes { srcRaw in
            guard let dstPtr = dstRaw.baseAddress?.assumingMemoryBound(to: UInt8.self),
                  let srcPtr = srcRaw.baseAddress?.assumingMemoryBound(to: UInt8.self)
            else { return 0 }
            return compression_encode_buffer(dstPtr, dstCapacity, srcPtr, input.count, nil, COMPRESSION_ZLIB)
        }
    }
    guard encodedSize > 0 else { return nil }
    outBuf.count = encodedSize
    return outBuf
}

private func p4WriteZipArchive(to url: URL, entries: [P4ZipEntrySpec]) throws {
    var out = Data()
    var centralDir = Data()

    for entry in entries {
        let nameData = Data(entry.name.utf8)
        let payload = entry.precompressedData ?? entry.data
        let crc = E2EProbeUtil.crc32(entry.data)
        let localOffset = UInt32(out.count)

        // Local File Header
        out.appendLE(UInt32(0x0403_4B50))
        out.appendLE(UInt16(20))
        out.appendLE(UInt16(0)) // flags
        out.appendLE(entry.method)
        out.appendLE(UInt16(0)) // mod time
        out.appendLE(UInt16(0)) // mod date
        out.appendLE(crc)
        out.appendLE(UInt32(payload.count))
        out.appendLE(UInt32(entry.data.count))
        out.appendLE(UInt16(nameData.count))
        out.appendLE(UInt16(0)) // extra len
        out.append(nameData)
        out.append(payload)

        // Central Directory Entry
        centralDir.appendLE(UInt32(0x0201_4B50))
        centralDir.appendLE(entry.versionMadeBy)
        centralDir.appendLE(UInt16(20))
        centralDir.appendLE(UInt16(0)) // flags
        centralDir.appendLE(entry.method)
        centralDir.appendLE(UInt16(0)) // mod time
        centralDir.appendLE(UInt16(0)) // mod date
        centralDir.appendLE(crc)
        centralDir.appendLE(UInt32(payload.count))
        centralDir.appendLE(UInt32(entry.data.count))
        centralDir.appendLE(UInt16(nameData.count))
        centralDir.appendLE(UInt16(0)) // extra len
        centralDir.appendLE(UInt16(0)) // comment len
        centralDir.appendLE(UInt16(0)) // disk start
        centralDir.appendLE(UInt16(0)) // internal attrs
        centralDir.appendLE(entry.externalAttrs)
        centralDir.appendLE(localOffset)
        centralDir.append(nameData)
    }

    let cdOffset = UInt32(out.count)
    out.append(centralDir)

    // End of Central Directory Record (EOCD)
    out.appendLE(UInt32(0x0605_4B50))
    out.appendLE(UInt16(0))
    out.appendLE(UInt16(0))
    out.appendLE(UInt16(entries.count))
    out.appendLE(UInt16(entries.count))
    out.appendLE(UInt32(centralDir.count))
    out.appendLE(cdOffset)
    out.appendLE(UInt16(0))

    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try out.write(to: url, options: .atomic)
}
#endif
