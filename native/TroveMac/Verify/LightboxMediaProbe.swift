#if TROVE_VERIFY
import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import ModelIO
import PDFKit
import SceneKit
import UniformTypeIdentifiers

// MARK: - Suite: media (Batch B P0-4 Multi-Format Lightbox, 1:1 Pixels & Video Frame Capture)

@MainActor
func runLightboxMediaProbeSuite(tempRoot: URL) async -> [E2ECaseResult] {
    await LightboxMediaProbe.run(tempRoot: tempRoot)
}

enum LightboxMediaProbe {
    @MainActor
    static func run(tempRoot: URL) async -> [E2ECaseResult] {
        [
            await testAnimatedGIFClassificationAndDecode(tempRoot: tempRoot),
            await testAudioWAVWaveformExtraction(tempRoot: tempRoot),
            await testPDFMultiPageDocument(tempRoot: tempRoot),
            await testInProcessCoreTextFontInspection(tempRoot: tempRoot),
            await testModel3DOBJSceneKitLoad(tempRoot: tempRoot),
            await testFullResolution5000x2500AndOneToOneMetrics(tempRoot: tempRoot),
            await testVideoMP4FrameCaptureAndLibraryImport(tempRoot: tempRoot),
        ]
    }

    // MARK: - 1. Animated GIF (3 frames)

    @MainActor
    private static func testAnimatedGIFClassificationAndDecode(tempRoot: URL) async -> E2ECaseResult {
        await E2EProbeUtil.runCase(suite: "media", name: "media_animated_gif_classify_and_decode") {
            let dir = try E2EProbeUtil.makeTempDir("media_gif", under: tempRoot)
            let animURL = dir.appendingPathComponent("spinner_3f.gif")
            let staticURL = dir.appendingPathComponent("single_1f.gif")

            let delays: [Double] = [0.08, 0.12, 0.16]
            let colors: [(UInt8, UInt8, UInt8)] = [(230, 70, 70), (70, 200, 90), (70, 120, 235)]
            try E2EProbeUtil.expect(
                writeSyntheticAnimatedGIF(to: animURL, width: 64, height: 48, colors: colors, delays: delays)
                    && writeSyntheticAnimatedGIF(to: staticURL, width: 64, height: 48, colors: [(120, 140, 200)], delays: [0.1]),
                "failed to synthesize animated/static GIF fixtures"
            )

            let animKind = LightboxMediaKind.classify(ext: "gif", filePath: animURL.path)
            let staticKind = LightboxMediaKind.classify(ext: "gif", filePath: staticURL.path)
            let seq = MediaImageDecoder.decodeAnimatedImage(atPath: animURL.path)

            let frameCountOk = seq?.frames.count == 3 && seq?.totalFrameCount == 3
            let delaysOk = seq?.frames.allSatisfy { $0.duration >= 0.05 && $0.duration <= 1.0 } == true
            let dimsOk = seq.map { Int($0.pixelSize.width) == 64 && Int($0.pixelSize.height) == 48 } ?? false
            let passed = animKind == .animatedImage && staticKind == .staticImage && frameCountOk && delaysOk && dimsOk

            return ProbeCaseOutcome(
                passed: passed,
                detail: passed
                    ? "3-frame GIF classified as .animatedImage, static GIF as .staticImage, delays valid"
                    : "animKind=\(animKind.rawValue) staticKind=\(staticKind.rawValue) frames=\(seq?.frames.count ?? 0) delaysOk=\(delaysOk) dimsOk=\(dimsOk)",
                metrics: [
                    "frame_count": seq?.frames.count ?? 0,
                    "durations_ms": (seq?.frames ?? []).map { Int(($0.duration * 1000.0).rounded()) },
                ]
            )
        }
    }

    // MARK: - 2. Audio WAV + Real Waveform Extraction

    @MainActor
    private static func testAudioWAVWaveformExtraction(tempRoot: URL) async -> E2ECaseResult {
        await E2EProbeUtil.runCase(suite: "media", name: "media_audio_wav_waveform_extraction") {
            let dir = try E2EProbeUtil.makeTempDir("media_audio", under: tempRoot)
            let wavURL = dir.appendingPathComponent("tone_440hz_1s.wav")
            try E2EProbeUtil.writeSyntheticWAV(
                to: wavURL, sampleRate: 44100, durationSeconds: 1.0, frequencyHz: 440.0, amplitude: 0.85, modulated: true
            )

            let kind = LightboxMediaKind.classify(ext: "wav", filePath: wavURL.path)
            let summary = await AudioWaveformStore.shared.analyze(assetId: wavURL.path, filePath: wavURL.path, barCount: 144)
            let samples = (summary?.peaks ?? []).map { Float($0) / 255.0 }
            let maxAmp = samples.max() ?? 0
            let nonZeroBars = samples.filter { $0 > 0.1 }.count
            let sampleRateHz = summary?.sampleRate ?? 0
            let durationSec = summary?.durationSec ?? 0
            let passed = kind == .audio
                && summary != nil
                && samples.count == 144
                && nonZeroBars > 60
                && maxAmp > 0.5
                && abs(sampleRateHz - 44100.0) < 1.0
                && durationSec >= 0.85

            return ProbeCaseOutcome(
                passed: passed,
                detail: passed
                    ? "WAV classified as .audio, AudioWaveformStore extracted 144 real non-zero amplitude bars"
                    : "kind=\(kind.rawValue) hasSummary=\(summary != nil) bars=\(samples.count) nonZero=\(nonZeroBars) maxAmp=\(maxAmp) sr=\(sampleRateHz) dur=\(durationSec)",
                metrics: [
                    "bar_count": samples.count,
                    "non_zero_bars": nonZeroBars,
                    "max_amp": Double(maxAmp),
                    "sample_rate_hz": sampleRateHz,
                    "duration_sec": durationSec,
                ]
            )
        }
    }

    // MARK: - 3. Multi-Page PDF (3 Pages)

    @MainActor
    private static func testPDFMultiPageDocument(tempRoot: URL) async -> E2ECaseResult {
        await E2EProbeUtil.runCase(suite: "media", name: "media_pdf_multipage_3pages") {
            let dir = try E2EProbeUtil.makeTempDir("media_pdf", under: tempRoot)
            let pdfURL = dir.appendingPathComponent("specimen_3pages.pdf")
            try E2EProbeUtil.expect(writeSyntheticPDF(to: pdfURL, pageCount: 3), "failed to synthesize 3-page PDF")

            let kind = LightboxMediaKind.classify(ext: "pdf", filePath: pdfURL.path)
            let pageCount = PDFDocument(url: pdfURL)?.pageCount ?? 0
            let passed = kind == .pdf && pageCount == 3

            return ProbeCaseOutcome(
                passed: passed,
                detail: passed
                    ? "PDF classified as .pdf and PDFDocument loaded 3 pages"
                    : "kind=\(kind.rawValue) pageCount=\(pageCount)",
                metrics: ["page_count": pageCount]
            )
        }
    }

    // MARK: - 4. System Read-Only Font In-Process CoreText Inspection

    @MainActor
    private static func testInProcessCoreTextFontInspection(tempRoot: URL) async -> E2ECaseResult {
        await E2EProbeUtil.runCase(suite: "media", name: "media_font_inprocess_coretext_inspection") {
            let candidatePaths = [
                "/System/Library/Fonts/Helvetica.ttc",
                "/System/Library/Fonts/HelveticaNeue.ttc",
                "/System/Library/Fonts/Geneva.ttf",
                "/System/Library/Fonts/Monaco.ttf",
                "/System/Library/Fonts/SFNS.ttf",
                "/System/Library/Fonts/Supplemental/Arial.ttf",
            ]
            let fontPath = try E2EProbeUtil.unwrap(
                candidatePaths.first(where: { FileManager.default.fileExists(atPath: $0) }),
                "no system read-only font fixture found"
            )

            let fontURL = URL(fileURLWithPath: fontPath)
            let kind = LightboxMediaKind.classify(ext: fontURL.pathExtension, filePath: fontURL.path)
            let collection = LightboxFontInspector.inspect(url: fontURL)
            let firstFace = collection?.faces.first
            let nsFont = firstFace.map { LightboxFontInspector.makeNSFont(from: $0.descriptor, size: 24.0) }

            let familyOk = !(firstFace?.familyName.isEmpty ?? true)
            let glyphOk = (firstFace?.glyphCount ?? 0) > 100
            let nsFontOk = nsFont != nil && abs((nsFont?.pointSize ?? 0) - 24.0) < 0.1
            let passed = kind == .font && familyOk && glyphOk && nsFontOk

            return ProbeCaseOutcome(
                passed: passed,
                detail: passed
                    ? "CoreText in-process loaded '\(firstFace?.familyName ?? "")' (\(firstFace?.glyphCount ?? 0) glyphs, \(collection?.faces.count ?? 0) faces)"
                    : "kind=\(kind.rawValue) family=\(firstFace?.familyName ?? "nil") glyphs=\(firstFace?.glyphCount ?? 0) nsFontOk=\(nsFontOk)",
                metrics: [
                    "font_path": fontPath,
                    "family": firstFace?.familyName ?? "",
                    "glyph_count": firstFace?.glyphCount ?? 0,
                    "face_count": collection?.faces.count ?? 0,
                ]
            )
        }
    }

    // MARK: - 5. 3D Model (.obj Cube -> MDLAsset -> SCNScene)

    @MainActor
    private static func testModel3DOBJSceneKitLoad(tempRoot: URL) async -> E2ECaseResult {
        await E2EProbeUtil.runCase(suite: "media", name: "media_model3d_obj_mdlasset_scnscene") {
            let dir = try E2EProbeUtil.makeTempDir("media_3d", under: tempRoot)
            let objURL = dir.appendingPathComponent("unit_cube.obj")

            let cubeOBJ = """
            # Trove Synthetic Unit Cube
            o UnitCube
            v -1.0 -1.0  1.0
            v  1.0 -1.0  1.0
            v  1.0  1.0  1.0
            v -1.0  1.0  1.0
            v -1.0 -1.0 -1.0
            v  1.0 -1.0 -1.0
            v  1.0  1.0 -1.0
            v -1.0  1.0 -1.0
            f 1 2 3
            f 1 3 4
            f 2 6 7
            f 2 7 3
            f 6 5 8
            f 6 8 7
            f 5 1 4
            f 5 4 8
            f 4 3 7
            f 4 7 8
            f 5 6 2
            f 5 2 1
            """
            try cubeOBJ.write(to: objURL, atomically: true, encoding: .utf8)

            let objKind = LightboxMediaKind.classify(ext: "obj", filePath: objURL.path)
            let glbKind = LightboxMediaKind.classify(ext: "glb", filePath: nil)
            let glbFallbackOk = !LightboxMediaKind.isNativeModel3DExt("glb")
            let loaded = Lightbox3DSceneLoader.loadScene(from: objURL)

            var geomNodesInScene = 0
            loaded?.scene.rootNode.enumerateChildNodes { node, _ in
                if node.geometry != nil { geomNodesInScene += 1 }
            }

            let passed = objKind == .model3d
                && glbKind == .model3d
                && glbFallbackOk
                && loaded != nil
                && (loaded?.meshNodeCount ?? 0) >= 1
                && geomNodesInScene >= 1
                && (loaded?.vertexEstimate ?? 0) >= 8

            return ProbeCaseOutcome(
                passed: passed,
                detail: passed
                    ? "OBJ loaded via MDLAsset -> SCNScene with \(geomNodesInScene) geometry node(s) and \(loaded?.vertexEstimate ?? 0) vertices"
                    : "objKind=\(objKind.rawValue) glbKind=\(glbKind.rawValue) loaded=\(loaded != nil) meshes=\(loaded?.meshNodeCount ?? 0) geomNodes=\(geomNodesInScene) verts=\(loaded?.vertexEstimate ?? 0)",
                metrics: [
                    "mesh_nodes": loaded?.meshNodeCount ?? 0,
                    "geometry_nodes": geomNodesInScene,
                    "vertex_estimate": loaded?.vertexEstimate ?? 0,
                ]
            )
        }
    }

    // MARK: - 6. Full-Resolution 5000x2500 PNG (No 4096 Truncation) + EXIF Orientation + 1:1 Scale Math

    @MainActor
    private static func testFullResolution5000x2500AndOneToOneMetrics(tempRoot: URL) async -> E2ECaseResult {
        await E2EProbeUtil.runCase(suite: "media", name: "media_fullres_5000x2500_no_4096_cap_and_1to1_scale") {
            let dir = tempRoot.appendingPathComponent("media_fullres", isDirectory: true)
            let bigPNG = dir.appendingPathComponent("hi_res_5000x2500.png")
            let orientJPG = dir.appendingPathComponent("exif_orient6_120x60.jpg")

            try E2EProbeUtil.expect(
                E2EProbeUtil.writeSyntheticImage(to: bigPNG, width: 5000, height: 2500, r: 44, g: 132, b: 218, type: .png)
                    && E2EProbeUtil.writeSyntheticImage(to: orientJPG, width: 120, height: 60, r: 210, g: 120, b: 60, type: .jpeg, orientation: 6),
                "failed to synthesize 5000x2500 PNG or EXIF-oriented JPEG"
            )

            let fastImg = MediaImageDecoder.loadNSImage(atPath: bigPNG.path, maxPixelSize: 4096)
            let fastPx = fastImg.map { MediaImageDecoder.pixelSize(of: $0) } ?? .zero
            let fastBoundedOk = fastPx.width > 0 && max(fastPx.width, fastPx.height) <= 4096.5

            let fullImg = MediaImageDecoder.decodeFullResolutionNSImage(path: bigPNG.path)
            let fullPx = fullImg.map { MediaImageDecoder.pixelSize(of: $0) } ?? .zero
            let fullExactOk = Int(fullPx.width.rounded()) == 5000
                && Int(fullPx.height.rounded()) == 2500
                && Int((fullImg?.size.width ?? 0).rounded()) == 5000
                && Int((fullImg?.size.height ?? 0).rounded()) == 2500

            let orientImg = MediaImageDecoder.decodeFullResolutionNSImage(path: orientJPG.path)
            let orientPx = orientImg.map { MediaImageDecoder.pixelSize(of: $0) } ?? .zero
            let orientOk = Int(orientPx.width.rounded()) == 60 && Int(orientPx.height.rounded()) == 120

            let metrics = MediaImageDecoder.computeLightboxScaleMetrics(
                imagePixelSize: CGSize(width: 5000, height: 2500),
                viewportSize: CGSize(width: 1000, height: 600),
                backingScaleFactor: 2.0,
                rotationDegrees: 0
            )
            let scaleMathOk = abs(metrics.oneToOnePointSize.width - 2500.0) < 0.01
                && abs(metrics.oneToOnePointSize.height - 1250.0) < 0.01
                && abs(metrics.fittedPointSize.width - 1000.0) < 0.01
                && abs(metrics.fittedPointSize.height - 500.0) < 0.01
                && abs(metrics.fitToActualRatio - 0.40) < 0.001
                && abs(metrics.oneToOneZoomScale - 2.50) < 0.001
                && abs(metrics.fittedPointSize.width * metrics.oneToOneZoomScale - 2500.0) < 0.01

            let passed = fastBoundedOk && fullExactOk && orientOk && scaleMathOk
            return ProbeCaseOutcome(
                passed: passed,
                detail: passed
                    ? "decodeFullResolutionNSImage returned exact 5000x2500 (EXIF orient-6 -> 60x120), 1:1 scale=2.5x @2x Retina"
                    : "fastPx=\(Int(fastPx.width))x\(Int(fastPx.height)) fullPx=\(Int(fullPx.width))x\(Int(fullPx.height)) orientPx=\(Int(orientPx.width))x\(Int(orientPx.height)) scaleMathOk=\(scaleMathOk)",
                metrics: [
                    "fast_w": Int(fastPx.width.rounded()),
                    "fast_h": Int(fastPx.height.rounded()),
                    "full_w": Int(fullPx.width.rounded()),
                    "full_h": Int(fullPx.height.rounded()),
                    "orient_w": Int(orientPx.width.rounded()),
                    "orient_h": Int(orientPx.height.rounded()),
                    "one_to_one_zoom": Double(metrics.oneToOneZoomScale),
                    "fit_to_actual_ratio": Double(metrics.fitToActualRatio),
                ]
            )
        }
    }

    // MARK: - 7. MP4 Video Synthesis -> Exact Frame Capture -> importCapturedVideoFrame into .trovelib

    @MainActor
    private static func testVideoMP4FrameCaptureAndLibraryImport(tempRoot: URL) async -> E2ECaseResult {
        await E2EProbeUtil.runCase(suite: "media", name: "media_video_mp4_capture_frame_and_import") {
            let dir = try E2EProbeUtil.makeTempDir("media_video", under: tempRoot)
            let libURL = dir.appendingPathComponent("VideoCaptureVault.trovelib", isDirectory: true)
            let mp4URL = dir.appendingPathComponent("review_clip.mp4")

            let mp4Created = await E2EProbeUtil.writeSyntheticMP4(to: mp4URL, width: 320, height: 240, frameCount: 15, fps: 30)
            try E2EProbeUtil.expect(mp4Created, "AVAssetWriter failed to synthesize MP4 video fixture")

            let kind = LightboxMediaKind.classify(ext: "mp4", filePath: mp4URL.path)
            let (appState, lib) = try await E2EProbeUtil.openManagedAppState(at: libURL, name: "VideoCaptureVault", timeout: 5.0)
            defer {
                appState.ingestManager.shutdown()
                appState.libraryWatcher?.stop()
            }

            let importSummary = await appState.importController.importURLs(
                [mp4URL],
                appState: appState,
                preserveFolderStructure: false,
                skipDuplicates: false,
                showToastOnComplete: false
            )
            try E2EProbeUtil.expect(
                importSummary.imported == 1 && lib.itemCount >= 1,
                "failed to import synthetic MP4 (imported=\(importSummary.imported) count=\(lib.itemCount))"
            )

            let videoIdx: UInt32 = 0
            let videoId = try E2EProbeUtil.unwrap(
                lib.itemId(itemIdx: videoIdx).flatMap { $0.isEmpty ? nil : $0 },
                "missing video itemId after import"
            )

            _ = await appState.updateItemsAsync(ids: [videoId], spec: ["addTags": ["video-review"]])
            let countBeforeCapture = lib.itemCount
            let videoOrigPath = lib.originalPath(itemIdx: videoIdx) ?? mp4URL.path

            let capturedCG = try E2EProbeUtil.unwrap(
                await LightboxVideoController.captureFrame(from: URL(fileURLWithPath: videoOrigPath), atSeconds: 0.25),
                "AVAssetImageGenerator frame capture returned nil"
            )

            let capturedFrameId = await appState.importCapturedVideoFrame(
                capturedCG,
                sourceItemIdx: Int(videoIdx),
                timestampSeconds: 0.25
            )

            let countAfterCapture = lib.itemCount
            var frameBrief: ItemBrief? = nil
            var frameDiskPath: String? = nil
            if let fid = capturedFrameId, let fIdx = appState.itemIndex(forItemId: fid) {
                frameBrief = lib.itemBrief(itemIdx: fIdx)
                frameDiskPath = lib.originalPath(itemIdx: fIdx)
            }

            let decodedImportedSize = frameDiskPath.flatMap { MediaImageDecoder.probeOrientedPixelSize(atPath: $0) }
            let frameDimsOk = capturedCG.width == 320 && capturedCG.height == 240
            let importedOk = capturedFrameId != nil
                && countAfterCapture == countBeforeCapture + 1
                && frameBrief?.ext.lowercased() == "png"
                && (frameBrief?.name.contains("_frame_") == true)
                && (frameBrief?.tags.contains("video-review") == true)
                && frameDiskPath.map { FileManager.default.fileExists(atPath: $0) } == true
                && decodedImportedSize.map { Int($0.width.rounded()) == 320 && Int($0.height.rounded()) == 240 } == true

            let passed = kind == .video && frameDimsOk && importedOk
            return ProbeCaseOutcome(
                passed: passed,
                detail: passed
                    ? "MP4 frame captured (320x240) and imported as PNG '\(frameBrief?.name ?? "")' inheriting source tag"
                    : "kind=\(kind.rawValue) frame=\(capturedCG.width)x\(capturedCG.height) newId=\(capturedFrameId ?? "nil") count=\(countBeforeCapture)->\(countAfterCapture) ext=\(frameBrief?.ext ?? "nil") tags=\(frameBrief?.tags ?? [])",
                metrics: [
                    "captured_w": capturedCG.width,
                    "captured_h": capturedCG.height,
                    "items_before": countBeforeCapture,
                    "items_after": countAfterCapture,
                    "imported_frame_id": capturedFrameId ?? "",
                ]
            )
        }
    }

    // MARK: - Synthetic Asset Generators (Zero External Dependencies)

    private static func writeSyntheticAnimatedGIF(
        to url: URL,
        width: Int,
        height: Int,
        colors: [(UInt8, UInt8, UInt8)],
        delays: [Double]
    ) -> Bool {
        guard !colors.isEmpty, colors.count == delays.count else { return false }
        guard let dst = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.gif.identifier as CFString,
            colors.count,
            nil
        ) else { return false }

        let fileProps: [CFString: Any] = [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0],
        ]
        CGImageDestinationSetProperties(dst, fileProps as CFDictionary)

        for i in 0..<colors.count {
            let (r, g, b) = colors[i]
            guard let cg = E2EProbeUtil.makeSolidCGImage(width: width, height: height, r: r, g: g, b: b) else {
                return false
            }
            let frameProps: [CFString: Any] = [
                kCGImagePropertyGIFDictionary: [
                    kCGImagePropertyGIFDelayTime: delays[i],
                    kCGImagePropertyGIFUnclampedDelayTime: delays[i],
                ],
            ]
            CGImageDestinationAddImage(dst, cg, frameProps as CFDictionary)
        }
        return CGImageDestinationFinalize(dst)
    }

    private static func writeSyntheticPDF(to url: URL, pageCount: Int) -> Bool {
        var mediaBox = CGRect(x: 0, y: 0, width: 420, height: 595)
        guard let ctx = CGContext(url as CFURL, mediaBox: &mediaBox, nil) else { return false }
        for page in 0..<pageCount {
            ctx.beginPDFPage(nil)
            let hue = CGFloat(page) / CGFloat(max(1, pageCount))
            ctx.setFillColor(NSColor(calibratedHue: hue, saturation: 0.45, brightness: 0.92, alpha: 1.0).cgColor)
            ctx.fill(CGRect(x: 40, y: 120, width: 340, height: 350))
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return FileManager.default.fileExists(atPath: url.path)
    }
}
#endif
