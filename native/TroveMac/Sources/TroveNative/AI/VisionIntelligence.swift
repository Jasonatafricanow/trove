import Accelerate
import AppKit
import AVFoundation
import CoreMedia
import Foundation
@preconcurrency import Vision

/// Configurable weights for Multi-Dimensional Visual Radar fusion
/// (Subject Semantics [SigLIP 2] × Composition/Layout [FeaturePrint Rev 2] × Palette [OKLab]).
struct VisualRadarWeights: Equatable, Codable, Hashable, Sendable {
    var semantic: Float = 0.50
    var composition: Float = 0.30
    var color: Float = 0.20

    static let balanced = VisualRadarWeights(semantic: 0.50, composition: 0.30, color: 0.20)
    static let subjectFocus = VisualRadarWeights(semantic: 0.75, composition: 0.15, color: 0.10)
    static let layoutFocus = VisualRadarWeights(semantic: 0.20, composition: 0.65, color: 0.15)
    static let paletteFocus = VisualRadarWeights(semantic: 0.15, composition: 0.15, color: 0.70)

    var normalized: (semantic: Float, composition: Float, color: Float) {
        let s = max(0, semantic)
        let c = max(0, composition)
        let k = max(0, color)
        let sum = s + c + k
        guard sum > 1e-5 else { return (0.5, 0.3, 0.2) }
        return (s / sum, c / sum, k / sum)
    }
}

struct VisualRadarHit: Identifiable, Hashable, Sendable {
    let idx: UInt32
    let id: String
    let fusedScore: Float // higher = more similar [0..1]
    let semanticScore: Float?
    let compositionScore: Float?
    let colorScore: Float?
}

@MainActor
final class VisionIntelligence: ObservableObject {
    @Published var isIndexingOCR: Bool = false
    @Published var ocrProgress: Double = 0.0
    @Published var ocrProcessedCount: Int = 0
    @Published var ocrTotalCandidates: Int = 0
    @Published var isIndexingVision: Bool = false
    @Published var visionProgress: Double = 0.0
    @Published var visionProcessedCount: Int = 0
    @Published var visionTotalCandidates: Int = 0
    @Published var indexedPrintCount: Int = 0
    @Published var singleOCRItemIdx: Int? = nil

    private let printStore = FeaturePrintBinaryStore()
    private var visionDir: URL?
    private var ocrTask: Task<Void, Never>?
    private var visionTask: Task<Void, Never>?
    private var ocrGeneration: UInt64 = 0
    private var visionGeneration: UInt64 = 0

    nonisolated static let ocrImageExts: Set<String> = [
        "jpg", "jpeg", "png", "gif", "webp", "bmp", "tif", "tiff", "svg", "avif", "heic", "heif", "ico",
    ]

    nonisolated static let ocrSupportedExts: Set<String> = {
        var s = ocrImageExts
        s.formUnion(AICoreMLSupport.pdfExts)
        s.formUnion(AICoreMLSupport.videoExts)
        s.formUnion(AICoreMLSupport.rawExts)
        s.formUnion(["psd", "psb", "ai", "sketch", "eps"])
        return s
    }()

    nonisolated static func isOCRSupportedExtension(_ ext: String) -> Bool {
        ocrSupportedExts.contains(AICoreMLSupport.normalizedExtension(ext))
    }

    var featurePrintCacheURL: URL? {
        visionDir?.appendingPathComponent(FeaturePrintBinaryStore.binaryFilename)
    }

    func featurePrintCacheBytes() -> Int64 {
        guard let dir = visionDir else { return 0 }
        return AIModelManager.directorySize(dir)
    }

    func featurePrintVector(for itemId: String) -> [Float]? {
        printStore.vector(for: itemId)
    }

    func featurePrintMatrixSnapshot() -> (ids: [String], matrix: [Float], dim: Int) {
        printStore.matrixSnapshot()
    }

    func loadForLibrary(visionDir: URL?) {
        ocrGeneration &+= 1
        ocrTask?.cancel()
        ocrTask = nil
        isIndexingOCR = false
        ocrProgress = 0.0
        ocrProcessedCount = 0
        ocrTotalCandidates = 0
        singleOCRItemIdx = nil

        visionGeneration &+= 1
        visionTask?.cancel()
        visionTask = nil
        isIndexingVision = false
        visionProgress = 0.0
        visionProcessedCount = 0
        visionTotalCandidates = 0
        TroveBackgroundScheduler.shared.finishTask(id: "ai.vision.ocr")
        TroveBackgroundScheduler.shared.finishTask(id: "ai.vision.featureprint")

        self.visionDir = visionDir
        guard let visionDir else {
            printStore.clear()
            indexedPrintCount = 0
            return
        }
        let store = printStore
        Task { @MainActor [weak self] in
            let cnt = await Task.detached(priority: .utility) {
                store.load(from: visionDir)
            }.value
            guard let self, self.visionDir == visionDir, let cnt else { return }
            self.indexedPrintCount = cnt
        }
    }

    // MARK: - Concurrent Original-First OCR Text Indexing (<= 2048 px)

    nonisolated static func ocrItemStamp(
        lib: TroveLibraryHandle,
        itemIdx: UInt32,
        brief: ItemBrief? = nil
    ) -> String {
        let b = brief ?? lib.itemBrief(itemIdx: itemIdx)
        let mtime = b?.mtime ?? lib.itemMediaInfo(itemIdx: itemIdx)?.mtimeNs ?? 0
        let size = b?.size ?? 0
        return "\(mtime):\(size)"
    }

    func runOCR(appState: AppState, limit: Int = 400, allLibrary: Bool = false) {
        guard !isIndexingOCR, let lib = appState.libHandle else { return }
        let qh = appState.queryHandle
        if !allLibrary && qh == nil { return }

        let existingOCRIds = Set(appState.extendedMeta.ocrCache.keys)
        let existingEmptyStamps = appState.extendedMeta.ocrEmptyCache
        let restrictedAIFolders = appState.restrictedAIFolderIds()

        struct OCRJob: Sendable {
            let itemId: String
            let originalPath: String?
            let thumbPath: String?
            let ext: String
            let stamp: String
        }

        ocrGeneration &+= 1
        let gen = ocrGeneration
        isIndexingOCR = true
        ocrProgress = 0.0
        ocrProcessedCount = 0
        ocrTotalCandidates = 0

        let taskId = "ai.vision.ocr"
        let scheduler = TroveBackgroundScheduler.shared
        scheduler.registerTask(
            id: taskId,
            kind: .ocr,
            title: "图内文字识别 (OCR)",
            detail: "正在扫描待识别素材…",
            total: 0
        ) { [weak self] in
            self?.cancelOCR()
        }

        let onTotals: @MainActor @Sendable (Int) -> Void = { [weak self] total in
            guard let self, self.ocrGeneration == gen else { return }
            self.ocrTotalCandidates = total
            TroveBackgroundScheduler.shared.updateTask(
                id: taskId,
                detail: "待识别 \(total) 项",
                processed: 0,
                total: total,
                progress: 0
            )
        }
        let onProgress: @MainActor @Sendable (Int, Int) -> Void = { [weak self] done, total in
            guard let self, self.ocrGeneration == gen else { return }
            self.ocrProcessedCount = done
            self.ocrTotalCandidates = total
            let prog = total > 0 ? Double(done) / Double(total) : 1.0
            self.ocrProgress = prog
            TroveBackgroundScheduler.shared.updateTask(
                id: taskId,
                detail: "\(done) / \(total) 项",
                processed: done,
                total: total,
                progress: prog
            )
        }
        let onFlushBatch: @MainActor @Sendable ([String: String], [String: String]) async -> Void = { [weak self, weak appState] batch, emptyBatch in
            guard let self, self.ocrGeneration == gen,
                  let appState, appState.libHandle === lib
            else { return }
            await appState.extendedMeta.mergeOCRBatchAsync(
                results: batch,
                emptyStamps: emptyBatch,
                lib: lib
            )
        }

        struct OCRRunResult: Sendable {
            let remainingBatch: [String: String]
            let remainingEmptyBatch: [String: String]
            let totalFound: Int
            let totalEmpty: Int
            let processed: Int
            let total: Int
            let failed: Int
            let skippedPrivacyCount: Int
            let cancelled: Bool
            let wasEmpty: Bool
        }

        let supportedExts = Self.ocrSupportedExts

        ocrTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            let worker = Task.detached(priority: .utility) { () -> OCRRunResult in
                var jobs: [OCRJob] = []
                var skippedPrivacyCount = 0

                func makeJob(idx: UInt32, brief: ItemBrief) -> OCRJob? {
                    guard !brief.id.isEmpty, !existingOCRIds.contains(brief.id) else { return nil }
                    let stamp = Self.ocrItemStamp(lib: lib, itemIdx: idx, brief: brief)
                    if existingEmptyStamps[brief.id] == stamp { return nil }
                    let rawOrig = lib.originalPath(itemIdx: idx)
                    let rawThumb = lib.thumbPath(itemIdx: idx)
                    let skipDataless = TroveBackgroundScheduler.shouldSkipCloudOnlyAssets
                    let orig = (skipDataless && ICloudPlatformService.isDataless(path: rawOrig)) ? nil : rawOrig
                    let thumb = (skipDataless && ICloudPlatformService.isDataless(path: rawThumb)) ? nil : rawThumb
                    guard orig != nil || thumb != nil else { return nil }
                    return OCRJob(
                        itemId: brief.id,
                        originalPath: orig,
                        thumbPath: thumb,
                        ext: AICoreMLSupport.normalizedExtension(brief.ext),
                        stamp: stamp
                    )
                }

                if allLibrary {
                    let totalItems = lib.itemCount
                    jobs.reserveCapacity(min(totalItems, 4096))
                    for i in 0..<totalItems {
                        if Task.isCancelled { break }
                        let idx = UInt32(i)
                        guard let brief = lib.itemBrief(itemIdx: idx), brief.isDeleted != true else { continue }
                        let extLower = AICoreMLSupport.normalizedExtension(brief.ext)
                        guard supportedExts.contains(extLower) else { continue }
                        guard AppState.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: restrictedAIFolders) else {
                            skippedPrivacyCount += 1
                            continue
                        }
                        if let job = makeJob(idx: idx, brief: brief) {
                            jobs.append(job)
                        }
                    }
                } else if let qh {
                    let maxJobs = limit > 0 ? limit : qh.total
                    jobs.reserveCapacity(min(qh.total, maxJobs))
                    for pos in 0..<qh.total {
                        if Task.isCancelled || jobs.count >= maxJobs { break }
                        guard let idx = qh.itemIdx(at: pos),
                              let brief = lib.itemBrief(itemIdx: idx),
                              !brief.id.isEmpty
                        else { continue }
                        guard AppState.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: restrictedAIFolders) else {
                            skippedPrivacyCount += 1
                            continue
                        }
                        if let job = makeJob(idx: idx, brief: brief) {
                            jobs.append(job)
                        }
                    }
                }
                await onTotals(jobs.count)

                if jobs.isEmpty {
                    return OCRRunResult(
                        remainingBatch: [:],
                        remainingEmptyBatch: [:],
                        totalFound: 0,
                        totalEmpty: 0,
                        processed: 0,
                        total: 0,
                        failed: 0,
                        skippedPrivacyCount: skippedPrivacyCount,
                        cancelled: Task.isCancelled,
                        wasEmpty: true
                    )
                }

                var pendingBatch: [String: String] = [:]
                var pendingEmptyBatch: [String: String] = [:]
                var totalFound = 0
                var totalEmpty = 0
                var processed = 0
                var failed = 0
                let n = jobs.count
                let baseConcurrency = max(2, min(4, ProcessInfo.processInfo.activeProcessorCount / 3))

                await scheduler.runAdaptiveBatch(
                    items: jobs,
                    baseConcurrency: baseConcurrency,
                    kind: .ocr,
                    work: { job -> Result<String?, Error> in
                        do {
                            let text = try Self.extractTextSync(
                                originalPath: job.originalPath,
                                thumbPath: job.thumbPath,
                                ext: job.ext
                            )
                            return .success(text)
                        } catch {
                            return .failure(error)
                        }
                    },
                    onResult: { job, outcome in
                        switch outcome {
                        case .success(let maybeText):
                            if let text = maybeText {
                                if !text.isEmpty {
                                    pendingBatch[job.itemId] = text
                                    totalFound += 1
                                } else {
                                    pendingEmptyBatch[job.itemId] = job.stamp
                                    totalEmpty += 1
                                }
                            }
                        case .failure(let err):
                            if !(err is CancellationError) {
                                failed += 1
                            }
                        }
                        processed += 1

                        let pendingCount = pendingBatch.count + pendingEmptyBatch.count
                        if pendingCount >= 40 || (processed % 100 == 0 && pendingCount > 0) {
                            let flushSnap = pendingBatch
                            let emptySnap = pendingEmptyBatch
                            pendingBatch.removeAll(keepingCapacity: true)
                            pendingEmptyBatch.removeAll(keepingCapacity: true)
                            await onFlushBatch(flushSnap, emptySnap)
                        }

                        if processed % 6 == 0 || processed == n {
                            await onProgress(processed, n)
                        }
                    }
                )

                return OCRRunResult(
                    remainingBatch: pendingBatch,
                    remainingEmptyBatch: pendingEmptyBatch,
                    totalFound: totalFound,
                    totalEmpty: totalEmpty,
                    processed: processed,
                    total: n,
                    failed: failed,
                    skippedPrivacyCount: skippedPrivacyCount,
                    cancelled: Task.isCancelled,
                    wasEmpty: false
                )
            }

            let res = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self, self.ocrGeneration == gen else { return }
            self.isIndexingOCR = false
            self.ocrTask = nil

            if let appState, appState.libHandle === lib {
                if !res.remainingBatch.isEmpty || !res.remainingEmptyBatch.isEmpty {
                    await appState.extendedMeta.mergeOCRBatchAsync(
                        results: res.remainingBatch,
                        emptyStamps: res.remainingEmptyBatch,
                        lib: lib
                    )
                }
            }

            let privacySuffix = res.skippedPrivacyCount > 0
                ? "（已按隐私规则跳过 \(res.skippedPrivacyCount) 项）"
                : ""

            if res.wasEmpty {
                self.ocrProcessedCount = 0
                self.ocrTotalCandidates = 0
                self.ocrProgress = 0.0
                if !res.cancelled, let appState, appState.libHandle === lib {
                    if res.skippedPrivacyCount > 0 {
                        appState.showToast("已按隐私规则跳过 \(res.skippedPrivacyCount) 项素材，其余已完成 OCR 索引")
                    } else {
                        appState.showToast(allLibrary ? "当前资源库已完成 OCR 索引" : "当前视图已完成 OCR 索引")
                    }
                }
                return
            }

            self.ocrProcessedCount = res.processed
            self.ocrTotalCandidates = res.total
            if res.cancelled {
                self.ocrProgress = res.total > 0 ? Double(res.processed) / Double(res.total) : 0.0
                if let appState, appState.libHandle === lib {
                    if res.totalFound > 0 {
                        appState.showToast("已暂停文字识别（已保存新增 \(res.totalFound) 项文字）\(privacySuffix)")
                    } else {
                        appState.showToast("已暂停文字识别（已处理 \(res.processed) / \(res.total) 项）\(privacySuffix)")
                    }
                }
            } else {
                self.ocrProgress = 1.0
                if let appState, appState.libHandle === lib {
                    if res.failed > 0 && res.totalFound == 0 && res.totalEmpty == 0 {
                        appState.showToast("OCR 索引完成：0 项文字（\(res.failed) 项识别失败）\(privacySuffix)")
                    } else if res.totalFound == 0 && res.totalEmpty > 0 {
                        appState.showToast("OCR 索引完成：已扫描 \(res.processed) 项（无新增文字，后续自动跳过）\(privacySuffix)")
                    } else {
                        appState.showToast("OCR 索引完成：新增识别 \(res.totalFound) 项文字\(privacySuffix)")
                    }
                }
            }
        }
    }

    func cancelOCR() {
        ocrTask?.cancel()
        ocrTask = nil
    }

    func recognizeSingleItemOCR(itemIdx: UInt32, appState: AppState) async -> String? {
        await recognizeSingleItemOCR(itemIdx: Int(itemIdx), appState: appState)
    }

    func recognizeSingleItemOCR(itemIdx: Int, appState: AppState) async -> String? {
        guard itemIdx >= 0,
              let lib = appState.libHandle,
              let idx = UInt32(exactly: itemIdx),
              let iid = lib.itemId(itemIdx: idx),
              !iid.isEmpty
        else { return nil }
        guard appState.isAIIndexingAllowed(itemIdx: idx) else {
            appState.showToast("该素材所在文件夹已按隐私规则禁止 AI 索引")
            return nil
        }

        let brief = lib.itemBrief(itemIdx: idx)
        let stamp = Self.ocrItemStamp(lib: lib, itemIdx: idx, brief: brief)
        let extLower = AICoreMLSupport.normalizedExtension(brief?.ext ?? "")
        let origPath = lib.originalPath(itemIdx: idx)
        let thumbPath = lib.thumbPath(itemIdx: idx)
        guard origPath != nil || thumbPath != nil else { return nil }

        singleOCRItemIdx = itemIdx
        defer {
            if singleOCRItemIdx == itemIdx {
                singleOCRItemIdx = nil
            }
        }

        let worker = Task.detached(priority: .userInitiated) { () -> (text: String?, scanned: Bool) in
            if Task.isCancelled { return (nil, false) }
            if let text = try? Self.extractTextSync(
                originalPath: origPath,
                thumbPath: thumbPath,
                ext: extLower
            ) {
                return (text.isEmpty ? nil : text, true)
            }
            return (nil, false)
        }
        let result = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }

        guard !Task.isCancelled, appState.libHandle === lib else { return nil }
        guard let text = result.text, !text.isEmpty else {
            if result.scanned {
                appState.extendedMeta.mergeOCREmptyStamps([iid: stamp])
            }
            return nil
        }

        let entry = [iid: text]
        appState.extendedMeta.mergeOCRResults(entry)
        _ = lib.setOCRMap(entry)
        return text
    }

    nonisolated static func recognizeTextSync(cgImage: CGImage) throws -> String {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.automaticallyDetectsLanguage = true
        req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US", "ja-JP", "ko-KR"]
        req.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        try handler.perform([req])
        let obs = req.results ?? []
        let lines = obs.compactMap { $0.topCandidates(1).first?.string }
        return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Multimodal text extraction from a single file path (preserving `maxSide = 2048` default):
    /// - PDF: fast native `PDFKit` text extraction across up to 20 pages, with page-1 Vision OCR
    ///   fallback for scanned image-only PDFs.
    /// - Video: extracts up to 3 representative keyframes (`15% / 45% / 75%`) and merges deduplicated
    ///   subtitle / on-screen OCR lines.
    /// - Bitmaps, RAW, PSD, AI, Sketch, SVG, 3D: decodes via ImageIO / `QuickLookThumbnailing`
    ///   at up to `maxSide` pixels and runs Apple Vision text recognition.
    nonisolated static func recognizeTextSync(imagePath: String, maxSide: Int = 2048) throws -> String? {
        guard !imagePath.isEmpty else { return nil }

        // Resolve Apple Photos virtual URIs directly via ApplePhotosBridge instead of treating them as POSIX paths.
        if ApplePhotosURI.isApplePhotosPath(imagePath) {
            guard let cgImg = AICoreMLSupport.loadCGImage(path: imagePath, maxSide: maxSide) else { return nil }
            return try recognizeTextSync(cgImage: cgImg)
        }

        let url = URL(fileURLWithPath: imagePath)
        let ext = AICoreMLSupport.normalizedExtension(url.pathExtension)

        if AICoreMLSupport.isPDFExtension(ext) {
            if let nativeText = AICoreMLSupport.extractPDFText(url: url, maxPages: 20) {
                if !nativeText.isEmpty {
                    return nativeText
                }
                // Scanned image-only PDF fallback: OCR rendered first page.
                if let pageImg = AICoreMLSupport.renderPDFPage(url: url, pageIndex: 0, maxDimension: min(maxSide, 2048)) {
                    return try recognizeTextSync(cgImage: pageImg)
                }
                return ""
            }
            return nil
        }

        if AICoreMLSupport.isVideoExtension(ext) {
            let frames = AICoreMLSupport.extractVideoKeyframes(
                url: url,
                maxCount: 3,
                maxDimension: min(maxSide, 1280)
            )
            return try recognizeTextFromVideoFrames(frames)
        }

        guard let cgImg = AICoreMLSupport.loadCGImage(path: imagePath, maxSide: maxSide) else { return nil }
        return try recognizeTextSync(cgImage: cgImg)
    }

    nonisolated private static func recognizeTextFromVideoFrames(_ frames: [CGImage]) throws -> String? {
        guard !frames.isEmpty else { return nil }
        var mergedLines: [String] = []
        var seenLines = Set<String>()
        var anySucceeded = false
        var lastError: Error? = nil
        for frame in frames {
            do {
                let frameText = try recognizeTextSync(cgImage: frame)
                anySucceeded = true
                if !frameText.isEmpty {
                    for rawLine in frameText.components(separatedBy: .newlines) {
                        let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                        guard !line.isEmpty else { continue }
                        if seenLines.insert(line).inserted {
                            mergedLines.append(line)
                        }
                    }
                }
            } catch {
                lastError = error
            }
        }
        if !anySucceeded, let lastError {
            throw lastError
        }
        return mergedLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    nonisolated private static func extractApplePhotosVideoKeyframesSync(
        path: String,
        maxCount: Int,
        maxDimension: Int,
        timeoutSeconds: TimeInterval = 4.0
    ) -> [CGImage] {
        guard let localId = ApplePhotosURI.localIdentifier(from: path) else { return [] }
        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var frames: [CGImage] = []
        }
        let box = Box()
        let task = Task.detached(priority: .utility) {
            defer { sem.signal() }
            let res = await ApplePhotosBridge.shared.requestAVAsset(
                localIdentifier: localId,
                version: .edited,
                allowNetwork: false
            )
            guard let asset = res.avAsset else { return }
            let durCM = (try? await asset.load(.duration)) ?? .zero
            let duration = CMTimeGetSeconds(durCM)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: maxDimension, height: maxDimension)
            let targetCount = max(1, min(maxCount, 6))
            let times: [CMTime]
            if !duration.isFinite || duration <= 0.12 {
                times = [.zero]
                gen.requestedTimeToleranceBefore = .positiveInfinity
                gen.requestedTimeToleranceAfter = .positiveInfinity
            } else {
                let fracs: [Double] = targetCount == 3 ? [0.15, 0.45, 0.75] : (0..<targetCount).map { (Double($0) + 0.5) / Double(targetCount) }
                times = fracs.map { CMTime(seconds: max(0.05, min(duration - 0.05, duration * $0)), preferredTimescale: 600) }
                let tol = CMTime(seconds: min(0.5, duration / Double(targetCount * 2)), preferredTimescale: 600)
                gen.requestedTimeToleranceBefore = tol
                gen.requestedTimeToleranceAfter = tol
            }
            var extracted: [CGImage] = []
            for await item in gen.images(for: times) {
                if Task.isCancelled { break }
                if case .success(_, let cg, _) = item {
                    extracted.append(cg)
                }
            }
            box.lock.withLock { box.frames = extracted }
        }
        if sem.wait(timeout: .now() + max(0.3, timeoutSeconds)) == .timedOut {
            task.cancel()
            return []
        }
        return box.lock.withLock { box.frames }
    }

    /// Multimodal asset text extractor choosing the best source between `originalPath` and `thumbPath`.
    nonisolated static func extractTextSync(
        originalPath: String?,
        thumbPath: String?,
        ext: String,
        maxSide: Int = 2048
    ) throws -> String? {
        let normExt = AICoreMLSupport.normalizedExtension(ext)
        let preferOriginal = AICoreMLSupport.isPDFExtension(normExt)
            || AICoreMLSupport.isVideoExtension(normExt)
            || Self.ocrImageExts.contains(normExt)
            || AICoreMLSupport.rawExts.contains(normExt)

        let rawCandidates = preferOriginal ? [originalPath, thumbPath] : [thumbPath, originalPath]
        let skipDataless = TroveBackgroundScheduler.shouldSkipCloudOnlyAssets
        var seen = Set<String>()
        var candidates: [String] = []
        for p in rawCandidates {
            if let p, !p.isEmpty, !(skipDataless && ICloudPlatformService.isDataless(path: p)), seen.insert(p).inserted {
                candidates.append(p)
            }
        }
        guard !candidates.isEmpty else { return nil }

        var anyScanned = false
        var lastError: Error? = nil
        for path in candidates {
            do {
                if ApplePhotosURI.isApplePhotosPath(path) && AICoreMLSupport.isVideoExtension(normExt) {
                    let frames = extractApplePhotosVideoKeyframesSync(
                        path: path,
                        maxCount: 3,
                        maxDimension: min(maxSide, 1280)
                    )
                    if let videoText = try recognizeTextFromVideoFrames(frames) {
                        anyScanned = true
                        if !videoText.isEmpty {
                            return videoText
                        }
                        return ""
                    }
                }
                if let text = try recognizeTextSync(imagePath: path, maxSide: maxSide) {
                    anyScanned = true
                    if !text.isEmpty {
                        return text
                    }
                    // For PDF or Video, once the original file has been scanned directly (including
                    // PDFKit 20-page + scanned page-1 or 3 video keyframes), no need to re-OCR thumb.
                    if path == originalPath && (AICoreMLSupport.isPDFExtension(normExt) || AICoreMLSupport.isVideoExtension(normExt)) {
                        return ""
                    }
                }
            } catch {
                lastError = error
            }
        }
        if anyScanned {
            return ""
        }
        if let lastError {
            throw lastError
        }
        return nil
    }

    // MARK: - ANE Visual FeaturePrint Rev 2 (Compact Binary Store + Concurrent Thermal Pipeline)

    func indexFeaturePrints(appState: AppState, limit: Int = 800, allLibrary: Bool = false) {
        guard !isIndexingVision, let lib = appState.libHandle else { return }
        let qh = appState.queryHandle
        if !allLibrary && qh == nil { return }

        struct PrintJob: Sendable {
            let itemId: String
            let path: String
        }

        visionGeneration &+= 1
        let gen = visionGeneration
        let storeGen = printStore.currentGeneration()
        isIndexingVision = true
        visionProgress = 0.0
        visionProcessedCount = 0
        visionTotalCandidates = 0
        let store = printStore
        let saveDir = visionDir
        let supportedExts = Self.ocrSupportedExts
        let restrictedAIFolders = appState.restrictedAIFolderIds()

        let taskId = "ai.vision.featureprint"
        let scheduler = TroveBackgroundScheduler.shared
        scheduler.registerTask(
            id: taskId,
            kind: .featurePrint,
            title: "构建离线视觉特征 (\(FeaturePrintBinaryStore.revisionDisplayLabel))",
            detail: "正在扫描素材…",
            total: 0
        ) { [weak self] in
            self?.cancelFeaturePrints()
        }

        let onTotals: @MainActor @Sendable (Int) -> Void = { [weak self] total in
            guard let self, self.visionGeneration == gen else { return }
            self.visionTotalCandidates = total
            TroveBackgroundScheduler.shared.updateTask(id: taskId, detail: "待处理 \(total) 项", processed: 0, total: total, progress: 0)
        }
        let updateProgress: @MainActor @Sendable (Double, Int, Int, Int) -> Void = { [weak self] prog, processed, total, cnt in
            guard let self, self.visionGeneration == gen else { return }
            self.visionProgress = prog
            self.visionProcessedCount = processed
            self.visionTotalCandidates = total
            self.indexedPrintCount = cnt
            TroveBackgroundScheduler.shared.updateTask(
                id: taskId,
                detail: "\(processed) / \(total) 项",
                processed: processed,
                total: total,
                progress: prog
            )
        }

        struct VisionRunResult: Sendable {
            let finalCnt: Int
            let added: Int
            let processed: Int
            let total: Int
            let skippedPrivacyCount: Int
            let cancelled: Bool
            let wasEmpty: Bool
        }

        visionTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            let worker = Task.detached(priority: .utility) { () -> VisionRunResult in
                var jobs: [PrintJob] = []
                var skippedPrivacyCount = 0
                if allLibrary {
                    let totalItems = lib.itemCount
                    jobs.reserveCapacity(min(totalItems, 4096))
                    for i in 0..<totalItems {
                        if Task.isCancelled { break }
                        let idx = UInt32(i)
                        guard let brief = lib.itemBrief(itemIdx: idx), brief.isDeleted != true else { continue }
                        guard AppState.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: restrictedAIFolders) else {
                            skippedPrivacyCount += 1
                            continue
                        }
                        guard !brief.id.isEmpty, !store.contains(brief.id) else { continue }
                        let thumbPath = lib.thumbPath(itemIdx: idx)
                        let path: String?
                        if let thumbPath {
                            path = thumbPath
                        } else if supportedExts.contains(AICoreMLSupport.normalizedExtension(brief.ext)) {
                            path = lib.originalPath(itemIdx: idx)
                        } else {
                            path = nil
                        }
                        guard let path else { continue }
                        jobs.append(PrintJob(itemId: brief.id, path: path))
                    }
                } else if let qh {
                    let maxJobs = limit > 0 ? limit : qh.total
                    jobs.reserveCapacity(min(qh.total, maxJobs))
                    for pos in 0..<qh.total {
                        if Task.isCancelled || jobs.count >= maxJobs { break }
                        guard let idx = qh.itemIdx(at: pos),
                              let brief = lib.itemBrief(itemIdx: idx),
                              !brief.id.isEmpty
                        else { continue }
                        guard AppState.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: restrictedAIFolders) else {
                            skippedPrivacyCount += 1
                            continue
                        }
                        let iid = brief.id
                        guard !store.contains(iid),
                              let path = lib.thumbPath(itemIdx: idx) ?? lib.originalPath(itemIdx: idx)
                        else { continue }
                        jobs.append(PrintJob(itemId: iid, path: path))
                    }
                }
                await onTotals(jobs.count)

                if jobs.isEmpty {
                    return VisionRunResult(
                        finalCnt: store.count(),
                        added: 0,
                        processed: 0,
                        total: 0,
                        skippedPrivacyCount: skippedPrivacyCount,
                        cancelled: Task.isCancelled,
                        wasEmpty: true
                    )
                }

                let n = jobs.count
                var processed = 0
                var added = 0
                var savedAtAdded = 0

                await scheduler.runAdaptiveBatch(
                    items: jobs,
                    baseConcurrency: 3,
                    kind: .featurePrint,
                    work: { job -> [Float]? in
                        FeaturePrintBinaryStore.computeFeaturePrintVectorSync(imagePath: job.path)
                    },
                    onResult: { job, vec in
                        if let vec {
                            store.setVector(vec, for: job.itemId, expectedDir: saveDir, expectedGen: storeGen)
                            added += 1
                        }
                        processed += 1

                        if added - savedAtAdded >= 300, let saveDir {
                            store.save(to: saveDir, expectedGen: storeGen)
                            savedAtAdded = added
                        }
                        if processed % 16 == 0 || processed == n {
                            let prog = Double(processed) / Double(n)
                            let cnt = store.count()
                            await updateProgress(prog, processed, n, cnt)
                        }
                    }
                )

                let cancelled = Task.isCancelled
                if added > savedAtAdded, let saveDir {
                    store.save(to: saveDir, expectedGen: storeGen)
                }
                return VisionRunResult(
                    finalCnt: store.count(),
                    added: added,
                    processed: processed,
                    total: n,
                    skippedPrivacyCount: skippedPrivacyCount,
                    cancelled: cancelled,
                    wasEmpty: false
                )
            }

            let res = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self, self.visionGeneration == gen else { return }
            self.isIndexingVision = false
            self.visionTask = nil
            if self.visionDir == saveDir {
                self.indexedPrintCount = res.finalCnt
            }

            let privacySuffix = res.skippedPrivacyCount > 0
                ? "（已按隐私规则跳过 \(res.skippedPrivacyCount) 项）"
                : ""

            if res.wasEmpty {
                self.visionProcessedCount = 0
                self.visionTotalCandidates = 0
                self.visionProgress = 0.0
                if !res.cancelled, let appState, appState.libHandle === lib {
                    if res.skippedPrivacyCount > 0 {
                        appState.showToast("已按隐私规则跳过 \(res.skippedPrivacyCount) 项素材，其余视觉特征已是最新（\(res.finalCnt) 项）")
                    } else {
                        appState.showToast(
                            allLibrary
                                ? "当前资源库视觉特征索引已是最新（\(res.finalCnt) 项）"
                                : "当前视图视觉特征索引已是最新（\(res.finalCnt) 项）"
                        )
                    }
                }
                return
            }

            self.visionProcessedCount = res.processed
            self.visionTotalCandidates = res.total
            self.visionProgress = res.cancelled
                ? (res.total > 0 ? Double(res.processed) / Double(res.total) : 0.0)
                : 1.0
            if let appState, appState.libHandle === lib {
                if res.cancelled {
                    appState.showToast("已暂停视觉特征构建（已保存 \(res.finalCnt) 项）\(privacySuffix)")
                } else {
                    appState.showToast("视觉特征索引完成：新增 \(res.added) 项，共 \(res.finalCnt) 项\(privacySuffix)")
                }
            }
        }
    }

    func cancelFeaturePrints() {
        visionTask?.cancel()
        visionTask = nil
    }

    func clearFeaturePrints() {
        visionGeneration &+= 1
        visionTask?.cancel()
        visionTask = nil
        isIndexingVision = false
        visionProgress = 0.0
        visionProcessedCount = 0
        visionTotalCandidates = 0
        TroveBackgroundScheduler.shared.finishTask(id: "ai.vision.featureprint")
        printStore.clearPrints(for: visionDir)
        indexedPrintCount = 0

        if let dir = visionDir {
            let fm = FileManager.default
            if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
                for item in items {
                    do {
                        try fm.removeItem(at: item)
                    } catch {
                        fputs("[VisionIntelligence] failed removing \(item.path): \(error.localizedDescription)\n", stderr)
                    }
                }
            }
        }
    }

    /// Locks `VNGenerateImageFeaturePrintRequestRevision2` on macOS 14+ and falls back to
    /// `VNGenerateImageFeaturePrintRequestRevision1` on macOS 13 (consistent per OS revision).
    nonisolated static func computeFeaturePrintSync(imagePath: String) -> VNFeaturePrintObservation? {
        guard let cgImg = AICoreMLSupport.loadCGImage(path: imagePath, maxSide: 512) else { return nil }
        let req = VNGenerateImageFeaturePrintRequest()
        req.revision = FeaturePrintBinaryStore.targetRevision
        let handler = VNImageRequestHandler(cgImage: cgImg, options: [:])
        do {
            try handler.perform([req])
        } catch {
            fputs("[VisionIntelligence] feature print failed for \(imagePath): \(error.localizedDescription)\n", stderr)
            return nil
        }
        return req.results?.first as? VNFeaturePrintObservation
    }

    // MARK: - Multi-Dimensional Visual Radar (SigLIP 2 × FeaturePrint Rev 2 × OKLab)

    func findMultiDimensionalSimilar(
        itemIdx: UInt32,
        appState: AppState,
        weights: VisualRadarWeights = .balanced,
        allowedIds: Set<String>? = nil,
        limit: Int = 48
    ) async -> [VisualRadarHit] {
        guard let lib = appState.libHandle,
              let targetId = lib.itemId(itemIdx: itemIdx)
        else { return [] }
        guard appState.isAIIndexingAllowed(itemIdx: itemIdx) else {
            appState.showToast("该素材受隐私规则保护，未执行 AI 相似分析")
            return []
        }

        let normW = weights.normalized
        let candidatePool = max(limit * 3, 120)

        // Channel 1: SigLIP 2 Semantics
        var semScores: [String: Float] = [:]
        if normW.semantic > 0.01 && appState.semanticEngine.indexedCount >= 2 && appState.aiModels.isSemanticReady {
            if let hits = try? await appState.semanticEngine.search(
                query: "",
                referenceItemIdx: itemIdx,
                allowedIds: allowedIds,
                lib: lib,
                sensitivity: .broad,
                packId: appState.aiModels.activeSemanticPackId
            ) {
                for h in hits where h.id != targetId {
                    semScores[h.id] = max(0, min(1, (h.cosine + 0.1) / 1.1))
                }
            }
        }

        // Channel 2: Vision FeaturePrint Rev 2 Composition
        let targetPath = lib.thumbPath(itemIdx: itemIdx) ?? lib.originalPath(itemIdx: itemIdx)
        let store = printStore
        let expectedDir = visionDir
        let compScores: [String: Float] = await Task.detached(priority: .userInitiated) {
            guard normW.composition > 0.01 else { return [:] }
            var targetVec = store.vector(for: targetId)
            if targetVec == nil, let targetPath, let computed = FeaturePrintBinaryStore.computeFeaturePrintVectorSync(imagePath: targetPath) {
                store.setVector(computed, for: targetId, expectedDir: expectedDir)
                targetVec = computed
            }
            guard let targetVec else { return [:] }
            let hits = store.searchNearest(
                queryVector: targetVec,
                excludeItemId: targetId,
                allowedIds: allowedIds,
                limit: candidatePool
            )
            var out: [String: Float] = [:]
            out.reserveCapacity(hits.count)
            for h in hits {
                out[h.id] = max(0, min(1, (h.cosine + 1.0) * 0.5))
            }
            return out
        }.value

        // Channel 3: OKLab Palette Similarity
        var colorScores: [String: Float] = [:]
        if normW.color > 0.01 {
            let colorHits = lib.oklabSimilar(itemIdx: itemIdx, limit: candidatePool)
            for h in colorHits where h.id != targetId {
                if let allowedIds, !allowedIds.contains(h.id) { continue }
                let dist = Float(sqrt(max(0.0, h.distSq)))
                // Map OKLab distance (~0.0 .. 0.6) smoothly into [0..1]
                colorScores[h.id] = exp(-dist * 3.5)
            }
        }

        var allCandidateIds = Set<String>()
        allCandidateIds.formUnion(semScores.keys)
        allCandidateIds.formUnion(compScores.keys)
        allCandidateIds.formUnion(colorScores.keys)
        guard !allCandidateIds.isEmpty else { return [] }

        let allIds = lib.allItemIds()
        var idToIdx: [String: UInt32] = [:]
        idToIdx.reserveCapacity(allIds.count)
        for (i, iid) in allIds.enumerated() where !iid.isEmpty {
            idToIdx[iid] = UInt32(i)
        }

        var fused: [VisualRadarHit] = []
        fused.reserveCapacity(allCandidateIds.count)
        for candId in allCandidateIds {
            guard let idx = idToIdx[candId] else { continue }
            guard appState.isAIIndexingAllowed(itemIdx: idx) else { continue }
            let sVal = semScores[candId]
            let cVal = compScores[candId]
            let kVal = colorScores[candId]

            var weightedSum: Float = 0
            var activeWeight: Float = 0
            if let sVal, normW.semantic > 0.01 {
                weightedSum += sVal * normW.semantic
                activeWeight += normW.semantic
            }
            if let cVal, normW.composition > 0.01 {
                weightedSum += cVal * normW.composition
                activeWeight += normW.composition
            }
            if let kVal, normW.color > 0.01 {
                weightedSum += kVal * normW.color
                activeWeight += normW.color
            }
            guard activeWeight > 0 else { continue }
            // Slight bonus for items corroborated across multiple active channels
            let coverageRatio = min(1.0, activeWeight / max(1e-4, (semScores.isEmpty ? 0 : normW.semantic) + (compScores.isEmpty ? 0 : normW.composition) + (colorScores.isEmpty ? 0 : normW.color)))
            let finalScore = (weightedSum / activeWeight) * (0.82 + 0.18 * coverageRatio)
            fused.append(VisualRadarHit(
                idx: idx,
                id: candId,
                fusedScore: finalScore,
                semanticScore: sVal,
                compositionScore: cVal,
                colorScore: kVal
            ))
        }

        fused.sort { $0.fusedScore > $1.fusedScore }
        return Array(fused.prefix(limit))
    }

    /// FeaturePrint Rev 2 visual near-duplicate clustering (fallback when SigLIP 2 index is absent).
    func findFeaturePrintNearDuplicates(
        minCosine: Float = 0.90,
        allowedIds: Set<String>? = nil,
        maxGroups: Int = 200
    ) async -> [SemanticNearDuplicateCluster] {
        let snap = printStore.matrixSnapshot()
        guard snap.ids.count >= 2, snap.dim > 0, snap.matrix.count == snap.ids.count * snap.dim else { return [] }

        return await Task.detached(priority: .userInitiated) {
            let d = snap.dim
            var ids: [String] = []
            var mat: [Float] = []
            if let allowedIds {
                for (r, iid) in snap.ids.enumerated() where allowedIds.contains(iid) {
                    ids.append(iid)
                    let s = r * d
                    mat.append(contentsOf: snap.matrix[s..<(s + d)])
                }
            } else {
                ids = snap.ids
                mat = snap.matrix
            }
            let scanN = min(ids.count, 20_000)
            guard scanN >= 2 else { return [] }

            var matT = [Float](repeating: 0, count: d * scanN)
            mat.withUnsafeBufferPointer { src in
                matT.withUnsafeMutableBufferPointer { dst in
                    vDSP_mtrans(src.baseAddress!, 1, dst.baseAddress!, 1, vDSP_Length(d), vDSP_Length(scanN))
                }
            }

            var adj = [[(Int, Float)]](repeating: [], count: scanN)
            let blockRows = 512
            var simBlock = [Float](repeating: 0, count: min(blockRows, scanN) * scanN)
            var rowBlock = 0
            while rowBlock < scanN {
                if Task.isCancelled { return [] }
                let bLen = min(blockRows, scanN - rowBlock)
                mat.withUnsafeBufferPointer { aPtr in
                    matT.withUnsafeBufferPointer { bPtr in
                        simBlock.withUnsafeMutableBufferPointer { cPtr in
                            vDSP_mmul(
                                aPtr.baseAddress!.advanced(by: rowBlock * d),
                                1,
                                bPtr.baseAddress!,
                                1,
                                cPtr.baseAddress!,
                                1,
                                vDSP_Length(bLen),
                                vDSP_Length(scanN),
                                vDSP_Length(d)
                            )
                        }
                    }
                }
                for li in 0..<bLen {
                    let i = rowBlock + li
                    let base = li * scanN
                    for j in (i + 1)..<scanN {
                        let c = simBlock[base + j]
                        if c >= minCosine {
                            adj[i].append((j, c))
                            adj[j].append((i, c))
                        }
                    }
                }
                rowBlock += bLen
            }

            let diameterFloor = max(0.78, minCosine - 0.04)
            var visited = [Bool](repeating: false, count: scanN)
            let order = (0..<scanN).filter { !adj[$0].isEmpty }.sorted { adj[$0].count > adj[$1].count }
            var clusters: [SemanticNearDuplicateCluster] = []

            for seed in order {
                if visited[seed] { continue }
                visited[seed] = true
                var members = [seed]
                for (cand, _) in adj[seed].sorted(by: { $0.1 > $1.1 }) {
                    if visited[cand] { continue }
                    var fits = true
                    for m in members {
                        var dot: Float = 0
                        mat.withUnsafeBufferPointer { mp in
                            vDSP_dotpr(mp.baseAddress!.advanced(by: cand * d), 1, mp.baseAddress!.advanced(by: m * d), 1, &dot, vDSP_Length(d))
                        }
                        if dot < diameterFloor { fits = false; break }
                    }
                    if fits {
                        visited[cand] = true
                        members.append(cand)
                        if members.count >= 24 { break }
                    }
                }
                if members.count >= 2 {
                    var minSim: Float = 1.0
                    var sumSim: Float = 0
                    var pairs = 0
                    for a in 0..<members.count {
                        for b in (a + 1)..<members.count {
                            var dot: Float = 0
                            mat.withUnsafeBufferPointer { mp in
                                vDSP_dotpr(mp.baseAddress!.advanced(by: members[a] * d), 1, mp.baseAddress!.advanced(by: members[b] * d), 1, &dot, vDSP_Length(d))
                            }
                            minSim = min(minSim, dot)
                            sumSim += dot
                            pairs += 1
                        }
                    }
                    clusters.append(SemanticNearDuplicateCluster(
                        itemIds: members.map { ids[$0] },
                        minPairwiseCosine: minSim,
                        avgCosine: pairs > 0 ? sumSim / Float(pairs) : minSim
                    ))
                    if clusters.count >= maxGroups { break }
                }
            }
            clusters.sort { $0.avgCosine > $1.avgCosine }
            return clusters
        }.value
    }

    func findVisuallySimilar(
        itemIdx: UInt32,
        appState: AppState,
        limit: Int = 36
    ) async -> [(idx: UInt32, id: String, distance: Float)] {
        guard let lib = appState.libHandle,
              let targetId = lib.itemId(itemIdx: itemIdx) else { return [] }
        guard !appState.isItemHiddenInLockedVault(itemIdx: itemIdx) else {
            appState.showLockedVaultBlockedToast()
            return []
        }
        guard appState.isAIIndexingAllowed(itemIdx: itemIdx) else {
            appState.showToast("该素材受隐私规则保护，未执行 AI 相似分析")
            return []
        }

        let hiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        let blockedFolders = appState.restrictedAIFolderIds().union(hiddenVaultIds)

        // Prefer 768-d SigLIP 2 semantic similarity when ready & indexed.
        if appState.semanticEngine.indexedCount >= 3 && appState.aiModels.isSemanticReady {
            if let hits = try? await appState.semanticEngine.search(
                query: "",
                referenceItemIdx: itemIdx,
                lib: lib,
                sensitivity: .broad,
                packId: appState.aiModels.activeSemanticPackId,
                restrictedFolderIds: blockedFolders
            ), !hits.isEmpty {
                guard appState.libHandle === lib else { return [] }
                var out: [(idx: UInt32, id: String, distance: Float)] = []
                out.reserveCapacity(min(limit, hits.count))
                for h in hits where h.id != targetId {
                    if let idx = appState.itemIndex(forItemId: h.id),
                       !appState.isItemHiddenInLockedVault(itemIdx: idx),
                       appState.isAIIndexingAllowed(itemIdx: idx)
                    {
                        out.append((idx, h.id, max(0, 1.0 - h.cosine)))
                        if out.count >= limit { break }
                    }
                }
                if !out.isEmpty { return out }
            }
        }

        let targetPath = lib.thumbPath(itemIdx: itemIdx) ?? lib.originalPath(itemIdx: itemIdx)
        let store = printStore
        let expectedDir = visionDir
        let fetchLimit = max(limit * 3, limit + 48)

        let rawMatches: [(idx: UInt32, id: String, distance: Float)] = await Task.detached(priority: .userInitiated) {
            var targetVec = store.vector(for: targetId)
            if targetVec == nil,
               let targetPath,
               !ICloudPlatformService.isDataless(path: targetPath),
               let computed = FeaturePrintBinaryStore.computeFeaturePrintVectorSync(imagePath: targetPath)
            {
                store.setVector(computed, for: targetId, expectedDir: expectedDir)
                targetVec = computed
            }
            guard let targetVec, store.count() >= 3 else {
                return lib.oklabSimilar(itemIdx: itemIdx, limit: fetchLimit).map {
                    ($0.idx, $0.id, Float(sqrt(max(0.0, $0.distSq))))
                }
            }

            let nearest = store.searchNearest(queryVector: targetVec, excludeItemId: targetId, limit: fetchLimit)
            guard !nearest.isEmpty else {
                return lib.oklabSimilar(itemIdx: itemIdx, limit: fetchLimit).map {
                    ($0.idx, $0.id, Float(sqrt(max(0.0, $0.distSq))))
                }
            }

            let allIds = lib.allItemIds()
            var idToIdx: [String: UInt32] = [:]
            idToIdx.reserveCapacity(allIds.count)
            for (i, iid) in allIds.enumerated() where !iid.isEmpty {
                idToIdx[iid] = UInt32(i)
            }

            var out: [(idx: UInt32, id: String, distance: Float)] = []
            out.reserveCapacity(nearest.count)
            for n in nearest {
                if let idx = idToIdx[n.id] {
                    out.append((idx, n.id, n.distance))
                }
            }
            return out
        }.value

        guard appState.libHandle === lib else { return [] }
        var filtered: [(idx: UInt32, id: String, distance: Float)] = []
        filtered.reserveCapacity(min(limit, rawMatches.count))
        for m in rawMatches where m.id != targetId {
            guard !appState.isItemHiddenInLockedVault(itemIdx: m.idx),
                  appState.isAIIndexingAllowed(itemIdx: m.idx)
            else { continue }
            filtered.append(m)
            if filtered.count >= limit { break }
        }
        return filtered
    }

    func knnRecommendations(for itemIdx: UInt32, appState: AppState) async -> [KNNRecommendation] {
        guard let lib = appState.libHandle,
              !appState.isItemHiddenInLockedVault(itemIdx: itemIdx),
              appState.isAIIndexingAllowed(itemIdx: itemIdx),
              let detail = lib.itemDetailDict(itemIdx: itemIdx) else { return [] }
        let ownFolders = Set(detail["folders"] as? [String] ?? [])
        let existingTags = detail["tags"] as? [String] ?? []
        let ownTags = Set(existingTags.map { $0.lowercased() })
        let hiddenVaultIds = appState.privacyVault.hiddenFolderIds(
            folderTree: appState.folderTree,
            libraryKey: appState.currentVaultLibraryKey
        )
        let blockedFolders = appState.restrictedAIFolderIds().union(hiddenVaultIds)
        let folderNameMap = Dictionary(uniqueKeysWithValues: appState.flatFolders.map { ($0.id, $0.name) })

        let neighbors = await findVisuallySimilar(itemIdx: itemIdx, appState: appState, limit: 16)
        guard appState.libHandle === lib else { return [] }
        var folderScores: [String: Double] = [:]
        var tagScores: [String: Double] = [:]

        for n in neighbors {
            guard !appState.isItemHiddenInLockedVault(itemIdx: n.idx),
                  appState.isAIIndexingAllowed(itemIdx: n.idx)
            else { continue }
            let weight = 1.0 / (0.15 + Double(max(0, n.distance)))
            guard let brief = lib.itemBrief(itemIdx: n.idx) else { continue }
            for f in brief.folders where !ownFolders.contains(f) && !hiddenVaultIds.contains(f) && !blockedFolders.contains(f) {
                folderScores[f, default: 0] += weight
            }
            for t in brief.tags where !ownTags.contains(t.lowercased()) {
                tagScores[t, default: 0] += weight
            }
        }

        // Fuse SigLIP 2 zero-shot semantic tag suggestions when model is ready.
        if appState.aiModels.isSemanticReady {
            let topLibTags = appState.tags.map(\.name)
            let zeroShot = await appState.semanticEngine.suggestTags(
                itemIdx: itemIdx,
                lib: lib,
                existingTags: existingTags,
                libraryTopTags: topLibTags,
                packId: appState.aiModels.activeSemanticPackId,
                topK: 6,
                restrictedFolderIds: blockedFolders
            )
            for s in zeroShot where s.confidence >= 0.08 {
                tagScores[s.tag, default: 0] += Double(s.confidence) * 4.0
            }
        }

        var recs: [KNNRecommendation] = []
        for (fid, sc) in folderScores.sorted(by: { $0.value > $1.value }).prefix(3) {
            let name = folderNameMap[fid] ?? fid
            recs.append(KNNRecommendation(id: "f:\(fid)", kind: "folder", value: fid, label: name, score: sc))
        }
        for (tag, sc) in tagScores.sorted(by: { $0.value > $1.value }).prefix(6) {
            recs.append(KNNRecommendation(id: "t:\(tag)", kind: "tag", value: tag, label: tag, score: sc))
        }
        return recs
    }
}
