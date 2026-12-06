import Accelerate
import AVFoundation
import Combine
import CoreGraphics
import CoreMedia
import Foundation

enum SemanticSensitivity: String, CaseIterable, Identifiable, Codable {
    case strict
    case balanced
    case broad

    var id: String { rawValue }

    var label: String {
        switch self {
        case .strict: return "精准"
        case .balanced: return "平衡"
        case .broad: return "广泛"
        }
    }

    var textMinCosine: Float {
        switch self {
        case .strict: return 0.125
        case .balanced: return 0.095
        case .broad: return 0.065
        }
    }

    var textMarginFromTop: Float {
        switch self {
        case .strict: return 0.045
        case .balanced: return 0.065
        case .broad: return 0.110
        }
    }

    var maxResults: Int {
        switch self {
        case .strict: return 120
        case .balanced: return 240
        case .broad: return 450
        }
    }
}

struct SemanticHit: Identifiable, Hashable, Sendable {
    let id: String
    let cosine: Float
    let probability: Float
    let matchedTimestampSeconds: Double?

    init(id: String, cosine: Float, probability: Float, matchedTimestampSeconds: Double? = nil) {
        self.id = id
        self.cosine = cosine
        self.probability = probability
        self.matchedTimestampSeconds = matchedTimestampSeconds
    }
}

/// Fused ranking record produced by Reciprocal Rank Fusion (RRF) across keyword/FTS5 and SigLIP 2 hits.
struct HybridRRFHit: Identifiable, Hashable, Sendable {
    let id: String
    let rrfScore: Float
    let keywordRank: Int?
    let semanticRank: Int?
    let semanticCosine: Float?
    let semanticProbability: Float?
    let matchedTimestampSeconds: Double?
}

/// Pure stateless Reciprocal Rank Fusion (RRF) utility ready for Wave 2 `trove-vec` + `AppState+QueryLayout` integration.
enum SemanticHybridFusion {
    static func fuseRRF(
        keywordRankedIds: [String],
        semanticHits: [SemanticHit],
        k: Float = 60.0,
        keywordWeight: Float = 1.0,
        semanticWeight: Float = 1.0,
        limit: Int = 450
    ) -> [HybridRRFHit] {
        struct Acc {
            var score: Float = 0
            var kwRank: Int? = nil
            var semRank: Int? = nil
            var cos: Float? = nil
            var prob: Float? = nil
            var ts: Double? = nil
        }

        var map: [String: Acc] = [:]
        map.reserveCapacity(keywordRankedIds.count + semanticHits.count)

        for (idx, iid) in keywordRankedIds.enumerated() where !iid.isEmpty {
            let rank = idx + 1
            var entry = map[iid] ?? Acc()
            if entry.kwRank == nil {
                entry.kwRank = rank
                entry.score += keywordWeight / (k + Float(rank))
            }
            map[iid] = entry
        }

        for (idx, hit) in semanticHits.enumerated() where !hit.id.isEmpty {
            let rank = idx + 1
            var entry = map[hit.id] ?? Acc()
            if entry.semRank == nil {
                entry.semRank = rank
                entry.cos = hit.cosine
                entry.prob = hit.probability
                entry.ts = hit.matchedTimestampSeconds
                entry.score += semanticWeight / (k + Float(rank))
            }
            map[hit.id] = entry
        }

        var out: [HybridRRFHit] = map.map { (iid, acc) in
            HybridRRFHit(
                id: iid,
                rrfScore: acc.score,
                keywordRank: acc.kwRank,
                semanticRank: acc.semRank,
                semanticCosine: acc.cos,
                semanticProbability: acc.prob,
                matchedTimestampSeconds: acc.ts
            )
        }
        out.sort { a, b in
            if abs(a.rrfScore - b.rrfScore) > 1e-6 { return a.rrfScore > b.rrfScore }
            return (a.semanticCosine ?? -1) > (b.semanticCosine ?? -1)
        }
        if limit > 0 && out.count > limit {
            return Array(out.prefix(limit))
        }
        return out
    }
}

struct TagSuggestion: Identifiable, Hashable, Sendable {
    var id: String { tag }
    let tag: String
    let confidence: Float
}

struct SemanticIndexEntry: Codable, Sendable {
    let size: Int64
    let mtime: Int64
    let row: Int
}

struct SemanticIndexMeta: Codable, Sendable {
    var version: Int = 2
    var libraryPath: String
    var modelId: String
    var dim: Int
    var logitScale: Double
    var logitBias: Double
    var items: [String: SemanticIndexEntry]
    var updatedAt: TimeInterval
}

struct VideoKeyframeRecord: Codable, Hashable, Sendable {
    let itemId: String
    let timestampSeconds: Double
    let row: Int
}

struct VideoKeyframeIndexMeta: Codable, Sendable {
    var version: Int = 1
    var modelId: String
    var dim: Int
    var frames: [VideoKeyframeRecord]
    var indexedVideoStamps: [String: String] // itemId -> "mtime:size"
    var updatedAt: TimeInterval
}

struct VideoKeyframeHit: Identifiable, Hashable, Sendable {
    var id: String { "\(itemId)@\(Int((timestampSeconds * 10).rounded()))" }
    let itemId: String
    let timestampSeconds: Double
    let cosine: Float
    let probability: Float
}

struct SemanticNearDuplicateCluster: Identifiable, Hashable, Sendable {
    var id: String { itemIds.joined(separator: "|") }
    let itemIds: [String]
    let minPairwiseCosine: Float
    let avgCosine: Float
}

@MainActor
final class SemanticSearchEngine: ObservableObject {
    @Published var indexedCount: Int = 0
    @Published var totalCandidates: Int = 0
    @Published var isBuilding: Bool = false
    @Published var buildProgress: Double = 0.0
    @Published var itemsPerSec: Double = 0.0
    @Published var etaSeconds: Double = 0.0
    @Published var modelId: String = AIModelManager.semanticSigLIP2Id
    @Published var dim: Int = 768
    @Published var lastBuiltAt: TimeInterval? = nil
    @Published var indexedVideoKeyframeCount: Int = 0
    @Published var isIndexingVideoKeyframes: Bool = false
    @Published var isRustVecIndexActive: Bool = false
    @Published var lastMatchedTimestampById: [String: Double] = [:]

    let runtime = SemanticCoreMLRuntime()
    private let storeLock = NSLock()
    private let silentPersistQueue = DispatchQueue(label: "com.trove.semantic.persist", qos: .utility)
    private var cacheDir: URL?
    private var cacheGeneration: UInt64 = 0
    private var libraryPath: String = ""
    private var itemEntries: [String: SemanticIndexEntry] = [:]
    private var rowIds: [String] = []
    private var embMatrix: [Float] = []
    private var vecIndex: TroveVecIndexHandle?
    private var uidToItemId: [UInt64: String] = [:]
    private var embDim: Int = 768
    private var logitScale: Double = 112.90117645263672
    private var logitBias: Double = -16.77180290222168
    private var buildTask: Task<Void, Never>?
    private var silentSaveWork: DispatchWorkItem?
    private var silentDirtyDir: URL?

    private nonisolated static let vecIndexFileNames: [String] = [
        "header.bin", "uids.bin", "bits.bin", "scales.bin", "int8.bin", "wal.bin",
    ]

    // Video keyframe semantic vectors (8-16 frames per video)
    private var videoFrames: [VideoKeyframeRecord] = []
    private var videoFrameMatrix: [Float] = []
    private var videoIndexedStamps: [String: String] = [:]
    private var videoTask: Task<Void, Never>?

    nonisolated static var supportedVideoExts: Set<String> {
        AssetTaxonomy.videoExts
    }

    private static let seedConcepts: [String] = [
        "人像 Portrait", "风景 Landscape", "建筑 Architecture", "街拍 Street",
        "室内设计 Interior", "产品摄影 Product", "美食 Food", "动物 Animal",
        "植物花卉 Plants", "夜景 Night", "日落 Sunset", "海洋 Beach",
        "山脉 Mountains", "极简 Minimalist", "黑白 Monochrome", "复古 Vintage",
        "赛博朋克 Cyberpunk", "二次元 Anime", "插画 Illustration", "3D渲染 3D Render",
        "UI界面 UI Design", "图标 Icon", "海报排版 Typography", "LOGO品牌 Branding",
        "纹理材质 Texture", "科技 Futuristic", "水彩 Watercolor", "电影感 Cinematic",
    ]

    nonisolated static func cacheDirectory(for libraryURL: URL) -> URL {
        let key = TrovePaths.libraryKey(for: libraryURL)
        return TrovePaths.semanticDir().appendingPathComponent(key, isDirectory: true)
    }

    func invalidateRuntime() {
        runtime.reset()
    }

    func isModelMismatch(activePackId: String) -> Bool {
        indexedCount > 0 && !modelId.isEmpty && modelId != activePackId
    }

    func loadForLibrary(_ libraryURL: URL?) {
        silentSaveWork?.cancel()
        silentSaveWork = nil
        silentDirtyDir = nil
        buildTask?.cancel()
        buildTask = nil
        isBuilding = false
        videoTask?.cancel()
        videoTask = nil
        isIndexingVideoKeyframes = false
        TroveBackgroundScheduler.shared.finishTask(id: "ai.semantic.index")
        TroveBackgroundScheduler.shared.finishTask(id: "ai.semantic.video")

        guard let libraryURL else {
            storeLock.withLock {
                cacheGeneration &+= 1
                cacheDir = nil
                libraryPath = ""
                itemEntries = [:]
                rowIds = []
                embMatrix = []
                vecIndex = nil
                uidToItemId = [:]
                videoFrames = []
                videoFrameMatrix = []
                videoIndexedStamps = [:]
            }
            indexedCount = 0
            totalCandidates = 0
            lastBuiltAt = nil
            indexedVideoKeyframeCount = 0
            isRustVecIndexActive = false
            lastMatchedTimestampById.removeAll()
            return
        }

        let dir = TrovePaths.ensureDirectory(Self.cacheDirectory(for: libraryURL))
        let loadGen: UInt64 = storeLock.withLock {
            cacheGeneration &+= 1
            cacheDir = dir
            libraryPath = libraryURL.path
            return cacheGeneration
        }

        Task { @MainActor [weak self] in
            let loaded = await Task.detached(priority: .utility) {
                (Self.loadOrMigrateStore(dir: dir), Self.readVideoKeyframesFromDisk(dir: dir))
            }.value
            guard let self else { return }

            let matchedDir: Bool = self.storeLock.withLock {
                guard self.cacheDir == dir && self.cacheGeneration == loadGen else { return false }
                if let main = loaded.0 {
                    self.itemEntries = main.meta.items
                    self.rowIds = main.rowIds
                    self.embMatrix = main.matrix
                    self.vecIndex = main.vecIndex
                    self.uidToItemId = main.uidToItemId
                    self.embDim = main.meta.dim
                    self.logitScale = main.meta.logitScale
                    self.logitBias = main.meta.logitBias
                } else {
                    self.itemEntries = [:]
                    self.rowIds = []
                    self.embMatrix = []
                    self.vecIndex = nil
                    self.uidToItemId = [:]
                }
                if let vid = loaded.1 {
                    self.videoFrames = vid.meta.frames
                    self.videoFrameMatrix = vid.matrix
                    self.videoIndexedStamps = vid.meta.indexedVideoStamps
                } else {
                    self.videoFrames = []
                    self.videoFrameMatrix = []
                    self.videoIndexedStamps = [:]
                }
                return true
            }
            guard matchedDir else { return }

            if let main = loaded.0 {
                self.modelId = main.meta.modelId
                self.dim = main.meta.dim
                self.lastBuiltAt = main.meta.updatedAt
                self.indexedCount = main.rowIds.count
                self.isRustVecIndexActive = main.vecIndex != nil
            } else {
                self.indexedCount = 0
                self.lastBuiltAt = nil
                self.isRustVecIndexActive = false
            }
            self.indexedVideoKeyframeCount = loaded.1?.meta.frames.count ?? 0
        }
    }

    func embedding(for itemId: String) -> [Float]? {
        let (entry, d, inMem, activeVec, dir) = storeLock.withLock {
            (itemEntries[itemId], embDim, embMatrix, vecIndex, cacheDir)
        }
        guard d > 0 else { return nil }
        if let entry {
            let start = entry.row * d
            let end = start + d
            if start >= 0 && end <= inMem.count {
                return Array(inMem[start..<end])
            }
        }
        // Zero-RAM lookup directly from quantized Rust mmap/WAL VecIndex when active.
        if let activeVec, !itemId.isEmpty {
            let uid = TroveLibraryHandle.itemUid(forId: itemId)
            if let vec = activeVec.getVector(itemUid: uid), vec.count == d {
                return vec
            }
        }
        // Fallback single-row lazy read from legacy embs.bin if present on disk (zero full-matrix RAM pin).
        guard let entry, let dir else { return nil }
        let binURL = dir.appendingPathComponent("embs.bin")
        guard let fh = try? FileHandle(forReadingFrom: binURL) else { return nil }
        defer { try? fh.close() }
        let byteOffset = UInt64(entry.row) * UInt64(d) * 4
        let byteCount = d * 4
        guard (try? fh.seek(toOffset: byteOffset)) != nil,
              let data = try? fh.read(upToCount: byteCount),
              data.count == byteCount
        else { return nil }
        var out = [Float](repeating: 0, count: d)
        out.withUnsafeMutableBytes { dst in
            _ = data.copyBytes(to: dst)
        }
        return out
    }

    func matrixSnapshot() -> (ids: [String], matrix: [Float], dim: Int) {
        let (ids, mat, d, dir) = storeLock.withLock { (rowIds, embMatrix, embDim, cacheDir) }
        if !mat.isEmpty || ids.isEmpty || d <= 0 {
            return (ids, mat, d)
        }
        if let dir, ids.count <= 25_000,
           let disk = AICoreMLSupport.readEmbeddingMatrix(
               from: dir.appendingPathComponent("embs.bin"),
               expectedFloats: ids.count * d
           )
        {
            return (ids, disk, d)
        }
        return (ids, mat, d)
    }

    // MARK: - Multimodal Asset Encoding (Video Multi-Keyframe Mean + PDF Page 1 + QuickLook)

    /// Encodes a single asset into a unit-length SigLIP 2 vector.
    /// - Videos: extracts up to 3 keyframes (15% / 45% / 75%), encodes each frame, and L2-normalizes
    ///   their arithmetic mean vector; falls back to thumbnail if decoding fails.
    /// - PDFs: renders cover page via `PDFKit` (through `AICoreMLSupport.loadCGImage`).
    /// - Non-bitmap design/vector/3D/RAW: uses pre-rendered thumbnail when present or falls back to
    ///   ImageIO + `QuickLookThumbnailing`.
    nonisolated static func encodeAssetSync(
        runtime: SemanticCoreMLRuntime,
        originalPath: String?,
        thumbPath: String?,
        ext: String,
        packId: String,
        traits: AssetTraits = [],
        members: [AssetMemberRecord] = []
    ) throws -> [Float] {
        let normExt = AICoreMLSupport.normalizedExtension(ext)
        let skipDataless = TroveBackgroundScheduler.shouldSkipCloudOnlyAssets

        if AICoreMLSupport.isVideoExtension(normExt),
           let orig = originalPath, !orig.isEmpty,
           !(skipDataless && ICloudPlatformService.isDataless(path: orig))
        {
            let frames: [CGImage]
            if ApplePhotosURI.isApplePhotosPath(orig) {
                frames = Self.extractApplePhotosVideoKeyframesSync(
                    path: orig,
                    maxCount: 3,
                    maxDimension: 768,
                    timeoutSeconds: 4.0
                )
            } else if FileManager.default.fileExists(atPath: orig) {
                frames = AICoreMLSupport.extractVideoKeyframes(
                    url: URL(fileURLWithPath: orig),
                    maxCount: 3,
                    maxDimension: 768
                )
            } else {
                frames = []
            }
            if !frames.isEmpty {
                var vecs: [[Float]] = []
                vecs.reserveCapacity(frames.count)
                var lastErr: Error? = nil
                for frame in frames {
                    do {
                        let v = try runtime.encodeImage(cgImage: frame, packId: packId)
                        if !v.isEmpty {
                            vecs.append(v)
                        }
                    } catch {
                        lastErr = error
                    }
                }
                if let meanVec = AICoreMLSupport.meanNormalizedVector(vecs) {
                    return meanVec
                }
                if thumbPath == nil, let lastErr {
                    throw lastErr
                }
            }
        }

        // Phase 3 multimodal multi-view pooling (3D 4-view / PBR 2-view / 360° HDRI 2-view) -> single 768d vector.
        if let orig = originalPath, !orig.isEmpty,
           !(skipDataless && ICloudPlatformService.isDataless(path: orig)),
           FileManager.default.fileExists(atPath: orig)
        {
            var effectiveTraits = traits
            if !effectiveTraits.contains(.hdri360), (normExt == "hdr" || normExt == "exr") {
                let lowerName = URL(fileURLWithPath: orig).lastPathComponent.lowercased()
                if lowerName.contains("hdri") || lowerName.contains("env")
                    || lowerName.contains("sky") || lowerName.contains("studio")
                    || lowerName.contains("360") || lowerName.contains("equirect")
                    || lowerName.contains("latlong")
                {
                    effectiveTraits.insert(.hdri360)
                }
            }
            let isSpatialCandidate = effectiveTraits.contains(.hdri360)
                || effectiveTraits.contains(.pbrMaterial)
                || effectiveTraits.contains(.scene3D)
                || LightboxMediaKind.isInteractiveModel3DExt(normExt)
            if isSpatialCandidate {
                let snapshots = AICoreMLSupport.renderMultimodalSnapshots(
                    url: URL(fileURLWithPath: orig),
                    traits: effectiveTraits,
                    members: members,
                    size: 384,
                    aiIndexingAllowed: true
                )
                if !snapshots.isEmpty,
                   let pooled = try? AICoreMLSupport.poolMultiviewEmbedding(
                       images: snapshots,
                       aiIndexingAllowed: true,
                       encode: { cg in
                           try runtime.encodeImage(cgImage: cg, packId: packId)
                       }
                   )
                {
                    return pooled
                }
            }
        }

        let orderedCandidates: [String]
        if AICoreMLSupport.isPDFExtension(normExt) {
            orderedCandidates = [originalPath, thumbPath].compactMap { p in
                guard let p, !p.isEmpty, !(skipDataless && ICloudPlatformService.isDataless(path: p)) else { return nil }
                return p
            }
        } else {
            orderedCandidates = [thumbPath, originalPath].compactMap { p in
                guard let p, !p.isEmpty, !(skipDataless && ICloudPlatformService.isDataless(path: p)) else { return nil }
                return p
            }
        }

        var lastError: Error? = nil
        var seen = Set<String>()
        for path in orderedCandidates where seen.insert(path).inserted {
            do {
                return try runtime.encodeImage(path: path, packId: packId)
            } catch {
                lastError = error
            }
        }
        throw lastError ?? NSError(
            domain: "SemanticSearchEngine",
            code: 12,
            userInfo: [NSLocalizedDescriptionKey: "无法解码素材画面"]
        )
    }

    // MARK: - Scope-Aware Semantic Search, RoI Crop Search & Video Keyframe Search

    func search(
        query: String,
        negativeQuery: String = "",
        referenceItemIdx: UInt32? = nil,
        allowedIds: Set<String>? = nil,
        lexicalRankedIds: [String]? = nil,
        lib: TroveLibraryHandle?,
        sensitivity: SemanticSensitivity = .balanced,
        packId: String = AIModelManager.semanticSigLIP2Id,
        restrictedFolderIds: Set<String> = []
    ) async throws -> [SemanticHit] {
        let posText = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let negText = negativeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !posText.isEmpty || referenceItemIdx != nil else { return [] }

        let (snapshotMatrix, snapshotIds, activeVec, uidMap, d, scale, bias, vidFrames, vidMatrix) = storeLock.withLock {
            (embMatrix, rowIds, vecIndex, uidToItemId, embDim, logitScale, logitBias, videoFrames, videoFrameMatrix)
        }
        guard (!snapshotIds.isEmpty || activeVec != nil || !vidFrames.isEmpty), d > 0 else {
            return []
        }

        var refOrigPath: String? = nil
        var refThumbPath: String? = nil
        var refExt: String = ""
        var refId: String? = nil
        if let rIdx = referenceItemIdx, let lib {
            let brief = lib.itemBrief(itemIdx: rIdx)
            let folderBlocked = !restrictedFolderIds.isEmpty && (brief?.folders.contains(where: { restrictedFolderIds.contains($0) }) ?? false)
            if lib.itemPrivacyFlags(itemIdx: rIdx).aiIndexingAllowed && !folderBlocked {
                refId = lib.itemId(itemIdx: rIdx)
                refOrigPath = lib.originalPath(itemIdx: rIdx)
                refThumbPath = lib.thumbPath(itemIdx: rIdx)
                refExt = brief?.ext ?? ""
            }
        }

        let rt = self.runtime
        let existingRefVec = refId.flatMap { self.embedding(for: $0) }
        let lexSnap = lexicalRankedIds

        return try await Task.detached(priority: .userInitiated) {
            var qVec: [Float]? = nil
            var isImageQuery = false

            if refId != nil {
                var imgVec = existingRefVec
                if imgVec == nil, (refOrigPath != nil || refThumbPath != nil) {
                    imgVec = try Self.encodeAssetSync(
                        runtime: rt,
                        originalPath: refOrigPath,
                        thumbPath: refThumbPath,
                        ext: refExt,
                        packId: packId
                    )
                }
                if let iv = imgVec {
                    isImageQuery = true
                    qVec = iv
                }
            }

            let baseVec: [Float]
            let posTextWeight: Float
            if let existing = qVec {
                baseVec = existing
                posTextWeight = 0.35
            } else if !posText.isEmpty {
                baseVec = try rt.encodeQueryText(posText, packId: packId)
                posTextWeight = 0.0
            } else {
                return []
            }
            guard baseVec.count == d else { return [] }

            let (finalQ, negScaleFactor) = try Self.blendQueryVector(
                base: baseVec,
                positiveText: posTextWeight > 0 ? posText : "",
                positiveWeight: posTextWeight,
                negativeText: negText,
                dim: d,
                runtime: rt,
                packId: packId
            )

            if let activeVec, !uidMap.isEmpty {
                return Self.scoreViaRustVecIndex(
                    vecIndex: activeVec,
                    uidToItemId: uidMap,
                    queryVec: finalQ,
                    vidFrames: vidFrames,
                    vidMatrix: vidMatrix,
                    dim: d,
                    scale: scale,
                    bias: bias,
                    isImageQuery: isImageQuery,
                    negScaleFactor: negScaleFactor,
                    allowedIds: allowedIds,
                    lexicalRankedIds: lexSnap,
                    sensitivity: sensitivity
                )
            }

            return Self.scoreAndFilterMatrix(
                queryVec: finalQ,
                snapshotIds: snapshotIds,
                snapshotMatrix: snapshotMatrix,
                vidFrames: vidFrames,
                vidMatrix: vidMatrix,
                dim: d,
                scale: scale,
                bias: bias,
                isImageQuery: isImageQuery,
                negScaleFactor: negScaleFactor,
                allowedIds: allowedIds,
                sensitivity: sensitivity
            )
        }.value
    }

    /// Region-of-Interest (RoI) cropped semantic search (e.g. searching for a specific texture/object
    /// drawn in the Lightbox). `normalizedRect` is in top-left `[0, 1]` coordinates.
    func searchByRegion(
        itemIdx: UInt32,
        normalizedRect: CGRect,
        query: String = "",
        negativeQuery: String = "",
        allowedIds: Set<String>? = nil,
        lib: TroveLibraryHandle,
        sensitivity: SemanticSensitivity = .balanced,
        packId: String = AIModelManager.semanticSigLIP2Id
    ) async throws -> [SemanticHit] {
        guard lib.itemPrivacyFlags(itemIdx: itemIdx).aiIndexingAllowed,
              let path = lib.originalPath(itemIdx: itemIdx) ?? lib.thumbPath(itemIdx: itemIdx)
        else { return [] }

        let (snapshotMatrix, snapshotIds, activeVec, uidMap, d, scale, bias, vidFrames, vidMatrix) = storeLock.withLock {
            (embMatrix, rowIds, vecIndex, uidToItemId, embDim, logitScale, logitBias, videoFrames, videoFrameMatrix)
        }
        guard (!snapshotIds.isEmpty || activeVec != nil), d > 0 else { return [] }

        let posText = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let negText = negativeQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let rt = self.runtime

        return try await Task.detached(priority: .userInitiated) {
            let regionVec = try rt.encodeImageRegion(path: path, normalizedRect: normalizedRect, packId: packId)
            guard regionVec.count == d else { return [] }
            let (qVec, negScaleFactor) = try Self.blendQueryVector(
                base: regionVec,
                positiveText: posText,
                positiveWeight: 0.28,
                negativeText: negText,
                dim: d,
                runtime: rt,
                packId: packId
            )

            if let activeVec, !uidMap.isEmpty {
                return Self.scoreViaRustVecIndex(
                    vecIndex: activeVec,
                    uidToItemId: uidMap,
                    queryVec: qVec,
                    vidFrames: vidFrames,
                    vidMatrix: vidMatrix,
                    dim: d,
                    scale: scale,
                    bias: bias,
                    isImageQuery: true,
                    negScaleFactor: negScaleFactor,
                    allowedIds: allowedIds,
                    lexicalRankedIds: nil,
                    sensitivity: sensitivity
                )
            }

            return Self.scoreAndFilterMatrix(
                queryVec: qVec,
                snapshotIds: snapshotIds,
                snapshotMatrix: snapshotMatrix,
                vidFrames: vidFrames,
                vidMatrix: vidMatrix,
                dim: d,
                scale: scale,
                bias: bias,
                isImageQuery: true,
                negScaleFactor: negScaleFactor,
                allowedIds: allowedIds,
                sensitivity: sensitivity
            )
        }.value
    }

    /// Executes 2-stage mmap Binary Hamming + Int8 SIMD cosine + Scope-Aware RRF directly inside Rust `trove-vec`.
    nonisolated private static func scoreViaRustVecIndex(
        vecIndex: TroveVecIndexHandle,
        uidToItemId: [UInt64: String],
        queryVec: [Float],
        vidFrames: [VideoKeyframeRecord],
        vidMatrix: [Float],
        dim d: Int,
        scale: Double,
        bias: Double,
        isImageQuery: Bool,
        negScaleFactor: Float,
        allowedIds: Set<String>?,
        lexicalRankedIds: [String]?,
        sensitivity: SemanticSensitivity
    ) -> [SemanticHit] {
        let cap = sensitivity.maxResults
        let allowedUids: [UInt64]? = allowedIds.map { set in
            var out: [UInt64] = []
            out.reserveCapacity(set.count)
            for iid in set where !iid.isEmpty {
                out.append(TroveLibraryHandle.itemUid(forId: iid))
            }
            return out
        }
        var lexIdByUid: [UInt64: String] = [:]
        let lexUids: [UInt64]? = lexicalRankedIds.flatMap { ids in
            guard !ids.isEmpty else { return nil }
            var out: [UInt64] = []
            out.reserveCapacity(ids.count)
            lexIdByUid.reserveCapacity(ids.count)
            for iid in ids where !iid.isEmpty {
                let u = TroveLibraryHandle.itemUid(forId: iid)
                out.append(u)
                lexIdByUid[u] = iid
            }
            return out.isEmpty ? nil : out
        }

        let coarseK = max(1024, cap * 4)
        let rustHits = vecIndex.searchScopedRRF(
            queryVec: queryVec,
            topK: cap,
            coarseK: coarseK,
            minScore: nil,
            allowedUids: allowedUids,
            lexicalUids: lexUids,
            rrfK: 60.0,
            vecWeight: 1.15,
            lexWeight: 0.85
        )

        // Optional video keyframe timestamp enrichment (small matrix)
        let bestVideoById = Self.bestVideoKeyframeScores(
            queryVec: queryVec,
            vidFrames: vidFrames,
            vidMatrix: vidMatrix,
            dim: d,
            allowedIds: allowedIds
        )

        let hasLexical = (lexUids != nil)
        let topCosine = rustHits.compactMap { $0.vecRank != nil ? $0.cosine : nil }.max()
            ?? bestVideoById.values.map(\.cosine).max()
            ?? 0

        var out: [SemanticHit] = []
        out.reserveCapacity(min(cap, rustHits.count + 8))
        var seenIds = Set<String>()
        seenIds.reserveCapacity(rustHits.count + 8)

        let minImgCos: Float = sensitivity == .strict ? 0.55 : (sensitivity == .balanced ? 0.42 : 0.25)
        let floorCos = sensitivity.textMinCosine * negScaleFactor
        let relFloor = topCosine - sensitivity.textMarginFromTop
        let textThreshold = max(floorCos, relFloor)

        for rh in rustHits {
            guard let iid = uidToItemId[rh.itemUid] ?? lexIdByUid[rh.itemUid], !iid.isEmpty else { continue }
            if let allowedIds, !allowedIds.contains(iid) { continue }
            guard seenIds.insert(iid).inserted else { continue }

            let vid = bestVideoById[iid]
            let cos = max(rh.cosine ?? -1.0, vid?.cosine ?? -1.0)
            let isLexHit = (rh.ftsRank != nil)

            if !isLexHit {
                if isImageQuery {
                    if cos < minImgCos && out.count >= 12 { continue }
                } else if cos < textThreshold {
                    if !(sensitivity == .broad && out.count < 24 && cos > 0.045) {
                        continue
                    }
                }
            }

            let prob: Float
            if isImageQuery {
                prob = max(0, min(1, (cos - 0.30) / 0.70))
            } else if rh.vecRank != nil {
                prob = Float(1.0 / (1.0 + exp(-(scale * Double(cos) + bias))))
            } else if hasLexical {
                // Pure lexical FTS5/OCR/Prompt hit boosted via RRF
                prob = min(0.95, max(0.35, rh.score * 32.0))
            } else {
                prob = Float(1.0 / (1.0 + exp(-(scale * Double(cos) + bias))))
            }
            out.append(SemanticHit(id: iid, cosine: cos, probability: prob, matchedTimestampSeconds: vid?.ts))
            if out.count >= cap { break }
        }

        // Fold any strong video-keyframe-only hits not already present
        if !bestVideoById.isEmpty {
            let vidOnly = bestVideoById
                .filter { !seenIds.contains($0.key) && $0.value.cosine >= (isImageQuery ? minImgCos : textThreshold) }
                .sorted { $0.value.cosine > $1.value.cosine }
            var addedVideoHits = false
            for (iid, v) in vidOnly {
                let prob = isImageQuery
                    ? max(0, min(1, (v.cosine - 0.30) / 0.70))
                    : Float(1.0 / (1.0 + exp(-(scale * Double(v.cosine) + bias))))
                out.append(SemanticHit(id: iid, cosine: v.cosine, probability: prob, matchedTimestampSeconds: v.ts))
                seenIds.insert(iid)
                addedVideoHits = true
            }
            if addedVideoHits && out.count > cap {
                out.sort { $0.probability > $1.probability }
                out = Array(out.prefix(cap))
            }
        }

        // Fallback recall for pure text queries if threshold was too strict
        if out.isEmpty && !isImageQuery && topCosine >= 0.075 {
            for rh in rustHits.prefix(16) {
                guard let c = rh.cosine, c >= 0.075 else { continue }
                guard let iid = uidToItemId[rh.itemUid], !iid.isEmpty else { continue }
                if let allowedIds, !allowedIds.contains(iid) { continue }
                let prob = Float(1.0 / (1.0 + exp(-(scale * Double(c) + bias))))
                out.append(SemanticHit(id: iid, cosine: c, probability: prob, matchedTimestampSeconds: bestVideoById[iid]?.ts))
            }
        }

        return out
    }

    nonisolated private static func scoreAndFilterMatrix(
        queryVec: [Float],
        snapshotIds: [String],
        snapshotMatrix: [Float],
        vidFrames: [VideoKeyframeRecord],
        vidMatrix: [Float],
        dim d: Int,
        scale: Double,
        bias: Double,
        isImageQuery: Bool,
        negScaleFactor: Float,
        allowedIds: Set<String>?,
        sensitivity: SemanticSensitivity
    ) -> [SemanticHit] {
        // Compute item-level best cosine + optional video keyframe best timestamp.
        var bestById: [String: (cosine: Float, ts: Double?)] = [:]
        bestById.reserveCapacity(min(snapshotIds.count, allowedIds?.count ?? snapshotIds.count))

        let n = snapshotIds.count
        if n > 0 && snapshotMatrix.count == n * d {
            var scores = [Float](repeating: 0, count: n)
            snapshotMatrix.withUnsafeBufferPointer { mPtr in
                queryVec.withUnsafeBufferPointer { qPtr in
                    scores.withUnsafeMutableBufferPointer { oPtr in
                        guard let mp = mPtr.baseAddress, let qp = qPtr.baseAddress, let op = oPtr.baseAddress else { return }
                        vDSP_mmul(mp, 1, qp, 1, op, 1, vDSP_Length(n), 1, vDSP_Length(d))
                    }
                }
            }
            for i in 0..<n {
                let iid = snapshotIds[i]
                if let allowedIds, !allowedIds.contains(iid) { continue }
                bestById[iid] = (scores[i], nil)
            }
        }

        // Fold video keyframe hits (retaining highest-scoring frame's timestampSeconds per video).
        for (iid, v) in Self.bestVideoKeyframeScores(
            queryVec: queryVec,
            vidFrames: vidFrames,
            vidMatrix: vidMatrix,
            dim: d,
            allowedIds: allowedIds
        ) {
            if let prev = bestById[iid] {
                if v.cosine > prev.cosine {
                    bestById[iid] = (v.cosine, v.ts)
                }
            } else {
                bestById[iid] = (v.cosine, v.ts)
            }
        }

        guard !bestById.isEmpty else { return [] }
        let sorted = bestById.sorted { $0.value.cosine > $1.value.cosine }
        guard let topScore = sorted.first?.value.cosine else { return [] }

        let cap = sensitivity.maxResults
        var hits: [SemanticHit] = []
        hits.reserveCapacity(min(cap, sorted.count))

        if isImageQuery {
            let minImgCos: Float = sensitivity == .strict ? 0.55 : (sensitivity == .balanced ? 0.42 : 0.25)
            for (iid, entry) in sorted.prefix(cap) {
                let c = entry.cosine
                if c < minImgCos && hits.count >= 12 { break }
                let prob = max(0, min(1, (c - 0.30) / 0.70))
                hits.append(SemanticHit(id: iid, cosine: c, probability: prob, matchedTimestampSeconds: entry.ts))
            }
        } else {
            let floorCos = sensitivity.textMinCosine * negScaleFactor
            let relFloor = topScore - sensitivity.textMarginFromTop
            let threshold = max(floorCos, relFloor)
            for (iid, entry) in sorted.prefix(cap) {
                let c = entry.cosine
                if c < threshold {
                    if sensitivity == .broad && hits.count < 24 && c > 0.045 {
                        // Keep minimal recall in broad mode
                    } else {
                        break
                    }
                }
                let prob = Float(1.0 / (1.0 + exp(-(scale * Double(c) + bias))))
                hits.append(SemanticHit(id: iid, cosine: c, probability: prob, matchedTimestampSeconds: entry.ts))
            }
            if hits.isEmpty && topScore >= 0.075 {
                for (iid, entry) in sorted.prefix(16) where entry.cosine >= 0.075 {
                    let c = entry.cosine
                    let prob = Float(1.0 / (1.0 + exp(-(scale * Double(c) + bias))))
                    hits.append(SemanticHit(id: iid, cosine: c, probability: prob, matchedTimestampSeconds: entry.ts))
                }
            }
        }

        return hits
    }

    // MARK: - Shared Vector Blending & Video Keyframe Scoring Helpers

    nonisolated private static func blendQueryVector(
        base: [Float],
        positiveText: String,
        positiveWeight: Float,
        negativeText: String,
        dim d: Int,
        runtime: SemanticCoreMLRuntime,
        packId: String
    ) throws -> (vector: [Float], negScaleFactor: Float) {
        var qVec = base
        if !positiveText.isEmpty && positiveWeight > 0 {
            let tv = try runtime.encodeQueryText(positiveText, packId: packId)
            if tv.count == d {
                let baseW = 1.0 - positiveWeight
                var combined = [Float](repeating: 0, count: d)
                for i in 0..<d {
                    combined[i] = baseW * qVec[i] + positiveWeight * tv[i]
                }
                qVec = AICoreMLSupport.l2Normalize(combined)
            }
        }
        var negScaleFactor: Float = 1.0
        if !negativeText.isEmpty {
            let negVec = try runtime.encodeQueryText(negativeText, packId: packId)
            if negVec.count == d {
                let origQ = qVec
                var diff = [Float](repeating: 0, count: d)
                for i in 0..<d {
                    diff[i] = origQ[i] - 0.45 * negVec[i]
                }
                qVec = AICoreMLSupport.l2Normalize(diff)
                var dotOrig: Float = 0
                vDSP_dotpr(origQ, 1, qVec, 1, &dotOrig, vDSP_Length(d))
                negScaleFactor = max(0.65, min(1.0, dotOrig))
            }
        }
        return (qVec, negScaleFactor)
    }

    nonisolated private static func bestVideoKeyframeScores(
        queryVec: [Float],
        vidFrames: [VideoKeyframeRecord],
        vidMatrix: [Float],
        dim d: Int,
        allowedIds: Set<String>?
    ) -> [String: (cosine: Float, ts: Double)] {
        let vn = vidFrames.count
        guard vn > 0, d > 0, vidMatrix.count == vn * d, queryVec.count == d else { return [:] }
        var vScores = [Float](repeating: 0, count: vn)
        vidMatrix.withUnsafeBufferPointer { mPtr in
            queryVec.withUnsafeBufferPointer { qPtr in
                vScores.withUnsafeMutableBufferPointer { oPtr in
                    guard let mp = mPtr.baseAddress, let qp = qPtr.baseAddress, let op = oPtr.baseAddress else { return }
                    vDSP_mmul(mp, 1, qp, 1, op, 1, vDSP_Length(vn), 1, vDSP_Length(d))
                }
            }
        }
        var bestById: [String: (cosine: Float, ts: Double)] = [:]
        for i in 0..<vn {
            let rec = vidFrames[i]
            if let allowedIds, !allowedIds.contains(rec.itemId) { continue }
            let sc = vScores[i]
            if let prev = bestById[rec.itemId] {
                if sc > prev.cosine { bestById[rec.itemId] = (sc, rec.timestampSeconds) }
            } else {
                bestById[rec.itemId] = (sc, rec.timestampSeconds)
            }
        }
        return bestById
    }

    // MARK: - Video Keyframe Semantic Encoding (8–16 Keyframes)

    /// Resolves a local file path or `apple-photos://` asset URI to an `AVAsset` without triggering iCloud download storms.
    nonisolated static func resolveAVAsset(for path: String) async -> AVAsset? {
        if ApplePhotosURI.isApplePhotosPath(path) {
            guard let localId = ApplePhotosURI.localIdentifier(from: path) else { return nil }
            let result = await ApplePhotosBridge.shared.requestAVAsset(
                localIdentifier: localId,
                version: .edited,
                allowNetwork: false
            )
            return result.avAsset
        }
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return AVURLAsset(url: URL(fileURLWithPath: path), options: [AVURLAssetPreferPreciseDurationAndTimingKey: false])
    }

    nonisolated private static func extractApplePhotosVideoKeyframesSync(
        path: String,
        maxCount: Int,
        maxDimension: Int,
        timeoutSeconds: TimeInterval
    ) -> [CGImage] {
        let sem = DispatchSemaphore(value: 0)
        final class Box: @unchecked Sendable {
            let lock = NSLock()
            var frames: [CGImage] = []
        }
        let box = Box()
        let task = Task.detached(priority: .utility) {
            defer { sem.signal() }
            guard let asset = await Self.resolveAVAsset(for: path) else { return }
            let durCM = (try? await asset.load(.duration)) ?? .zero
            let duration = CMTimeGetSeconds(durCM)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: maxDimension, height: maxDimension)
            let targetCount = max(1, min(maxCount, 8))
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
            for await res in gen.images(for: times) {
                if Task.isCancelled { break }
                if case .success(_, let cg, _) = res {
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

    /// Extracts `frameCount` (clamped to 8...16) evenly-spaced keyframes from a local video file or Apple Photos asset
    /// and encodes each frame via SigLIP 2 ANE.
    nonisolated static func extractAndEncodeVideoKeyframes(
        videoPath: String,
        frameCount: Int = 10,
        runtime: SemanticCoreMLRuntime,
        packId: String = AIModelManager.semanticSigLIP2Id
    ) async throws -> [(timestampSeconds: Double, vector: [Float])] {
        if TroveBackgroundScheduler.shouldSkipCloudOnlyAssets && ICloudPlatformService.isDataless(path: videoPath) {
            return []
        }
        let count = max(8, min(16, frameCount))
        guard let asset = await Self.resolveAVAsset(for: videoPath) else { return [] }
        let durCM = try await asset.load(.duration)
        let duration = CMTimeGetSeconds(durCM)
        guard duration.isFinite, duration > 0.25 else { return [] }

        let gen = AVAssetImageGenerator(asset: asset)
        gen.appliesPreferredTrackTransform = true
        gen.maximumSize = CGSize(width: 512, height: 512)
        let tol = CMTime(seconds: min(0.5, duration / Double(count * 2)), preferredTimescale: 600)
        gen.requestedTimeToleranceBefore = tol
        gen.requestedTimeToleranceAfter = tol

        let times: [CMTime] = (0..<count).map { k in
            let frac = (Double(k) + 0.5) / Double(count)
            let sec = max(0.05, min(duration - 0.05, duration * frac))
            return CMTime(seconds: sec, preferredTimescale: 600)
        }

        var results: [(timestampSeconds: Double, vector: [Float])] = []
        results.reserveCapacity(count)

        try await withTaskCancellationHandler {
            for await item in gen.images(for: times) {
                try Task.checkCancellation()
                if case .success(requestedTime: let reqTime, image: let cgImg, actualTime: _) = item,
                   let vec = try? runtime.encodeImage(cgImage: cgImg, packId: packId),
                   !vec.isEmpty
                {
                    let sec = CMTimeGetSeconds(reqTime)
                    results.append((sec.isFinite ? sec : 0.0, vec))
                }
            }
        } onCancel: {
            gen.cancelAllCGImageGeneration()
        }
        return results
    }

    /// Indexes 8–16 semantic keyframes for all video items in the current library, respecting thermal pressure.
    func indexVideoKeyframes(
        appState: AppState,
        frameCount: Int = 10,
        packId: String = AIModelManager.semanticSigLIP2Id,
        limit: Int = 0
    ) {
        guard !isIndexingVideoKeyframes, let lib = appState.libHandle, let dir = storeLock.withLock({ cacheDir }) else { return }
        guard AIModelManager.isPackReady(packId) else {
            appState.showToast("请先在智能中心安装语义搜图模型")
            return
        }

        let restrictedAIFolders = appState.restrictedAIFolderIds()
        let (prevStamps, prevFrames, prevMatrix, capturedGen) = storeLock.withLock {
            (videoIndexedStamps, videoFrames, videoFrameMatrix, cacheGeneration)
        }
        let rt = self.runtime
        let scheduler = TroveBackgroundScheduler.shared
        let taskId = "ai.semantic.video"
        isIndexingVideoKeyframes = true

        scheduler.registerTask(
            id: taskId,
            kind: .semanticIndex,
            title: "视频关键帧语义编码",
            detail: "正在扫描视频素材…",
            total: 0,
            onOpenUI: { [weak appState] in
                appState?.openAIStudio(tab: .overview)
            }
        ) { [weak self] in
            self?.cancelVideoKeyframeIndexing()
        }

        videoTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            struct VideoJob: Sendable {
                let id: String
                let path: String
                let stamp: String
            }

            let worker = Task.detached(priority: .utility) { () -> (VideoKeyframeIndexMeta, [Float], Int, Bool) in
                let cal = rt.calibrationParams(packId: packId)
                let skipDataless = TroveBackgroundScheduler.shouldSkipCloudOnlyAssets
                var jobs: [VideoJob] = []
                let totalItems = lib.itemCount
                for i in 0..<totalItems {
                    if Task.isCancelled { break }
                    if limit > 0 && jobs.count >= limit { break }
                    let idx = UInt32(i)
                    guard let brief = lib.itemBrief(itemIdx: idx), brief.isDeleted != true else { continue }
                    guard Self.supportedVideoExts.contains(brief.ext.lowercased()) else { continue }
                    guard AppState.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: restrictedAIFolders) else { continue }
                    guard let path = lib.originalPath(itemIdx: idx) else { continue }
                    guard !(skipDataless && ICloudPlatformService.isDataless(path: path)) else { continue }
                    let mtime = lib.itemMediaInfo(itemIdx: idx)?.mtimeNs ?? (brief.mtime ?? 0)
                    let stamp = "\(mtime):\(brief.size ?? 0)"
                    jobs.append(VideoJob(id: brief.id, path: path, stamp: stamp))
                }

                var nextFrames: [VideoKeyframeRecord] = []
                var nextMatrix: [Float] = []
                var nextStamps: [String: String] = [:]

                // Reuse unchanged video keyframe embeddings
                var todo: [VideoJob] = []
                var oldByVideo: [String: [VideoKeyframeRecord]] = [:]
                for f in prevFrames { oldByVideo[f.itemId, default: []].append(f) }
                for j in jobs {
                    if prevStamps[j.id] == j.stamp, let oldList = oldByVideo[j.id], !oldList.isEmpty {
                        var valid = true
                        for rec in oldList {
                            if rec.row < 0 || (rec.row + 1) * cal.dim > prevMatrix.count {
                                valid = false
                                break
                            }
                        }
                        if valid {
                            for rec in oldList {
                                let newRow = nextFrames.count
                                nextFrames.append(VideoKeyframeRecord(itemId: j.id, timestampSeconds: rec.timestampSeconds, row: newRow))
                                let s = rec.row * cal.dim
                                nextMatrix.append(contentsOf: prevMatrix[s..<(s + cal.dim)])
                            }
                            nextStamps[j.id] = j.stamp
                            continue
                        }
                    }
                    todo.append(j)
                }

                let totalJobsCount = jobs.count
                let todoCount = todo.count
                let alreadyDoneCount = totalJobsCount - todoCount
                await MainActor.run {
                    TroveBackgroundScheduler.shared.updateTask(
                        id: taskId,
                        detail: "待处理 \(todoCount) 个视频",
                        processed: alreadyDoneCount,
                        total: totalJobsCount
                    )
                }

                var newlyEncodedVideos = 0
                for (offset, job) in todo.enumerated() {
                    if Task.isCancelled { break }
                    do {
                        try await scheduler.waitForComputeSlot(kind: .semanticIndex)
                    } catch {
                        break
                    }
                    if let encoded = try? await Self.extractAndEncodeVideoKeyframes(
                        videoPath: job.path,
                        frameCount: frameCount,
                        runtime: rt,
                        packId: packId
                    ), !encoded.isEmpty {
                        for (ts, vec) in encoded where vec.count == cal.dim {
                            let newRow = nextFrames.count
                            nextFrames.append(VideoKeyframeRecord(itemId: job.id, timestampSeconds: ts, row: newRow))
                            nextMatrix.append(contentsOf: vec)
                        }
                        nextStamps[job.id] = job.stamp
                        newlyEncodedVideos += 1
                    }
                    let doneCount = alreadyDoneCount + offset + 1
                    let totalFramesSnap = nextFrames.count
                    await MainActor.run {
                        TroveBackgroundScheduler.shared.updateTask(
                            id: taskId,
                            detail: "\(doneCount)/\(totalJobsCount) 个视频 · \(totalFramesSnap) 关键帧",
                            processed: doneCount,
                            total: totalJobsCount
                        )
                    }
                }

                let meta = VideoKeyframeIndexMeta(
                    version: 1,
                    modelId: packId,
                    dim: cal.dim,
                    frames: nextFrames,
                    indexedVideoStamps: nextStamps,
                    updatedAt: Date().timeIntervalSince1970
                )
                let stillValidToPersist = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    return self.storeLock.withLock { self.cacheDir == dir && self.cacheGeneration == capturedGen }
                }
                if stillValidToPersist {
                    try? Self.writeVideoKeyframesToDisk(dir: dir, meta: meta, matrix: nextMatrix)
                }
                return (meta, nextMatrix, newlyEncodedVideos, Task.isCancelled)
            }

            let (meta, mat, newlyEncoded, cancelled) = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self else { return }
            self.isIndexingVideoKeyframes = false
            self.videoTask = nil
            let matched = self.storeLock.withLock { () -> Bool in
                guard self.cacheDir == dir && self.cacheGeneration == capturedGen else { return false }
                self.videoFrames = meta.frames
                self.videoFrameMatrix = mat
                self.videoIndexedStamps = meta.indexedVideoStamps
                return true
            }
            guard matched else { return }
            self.indexedVideoKeyframeCount = meta.frames.count
            if let appState, appState.libHandle === lib {
                appState.showToast(
                    cancelled
                        ? "已暂停视频关键帧编码（已保存 \(meta.frames.count) 帧）"
                        : "视频语义编码完成：新增 \(newlyEncoded) 个视频 · 共 \(meta.frames.count) 关键帧"
                )
            }
        }
    }

    func cancelVideoKeyframeIndexing() {
        videoTask?.cancel()
        videoTask = nil
    }

    /// Searches indexed video keyframes directly and returns per-hit `timestampSeconds` for lightbox `seek`.
    func searchVideoKeyframes(
        query: String,
        allowedIds: Set<String>? = nil,
        limit: Int = 36,
        packId: String = AIModelManager.semanticSigLIP2Id
    ) async throws -> [VideoKeyframeHit] {
        let cleaned = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty else { return [] }
        let (frames, mat, d, scale, bias) = storeLock.withLock {
            (videoFrames, videoFrameMatrix, embDim, logitScale, logitBias)
        }
        guard !frames.isEmpty, d > 0, mat.count == frames.count * d else { return [] }
        let rt = self.runtime
        return try await Task.detached(priority: .userInitiated) {
            let qVec = try rt.encodeQueryText(cleaned, packId: packId)
            guard qVec.count == d else { return [] }
            let bestPerVideo = Self.bestVideoKeyframeScores(
                queryVec: qVec,
                vidFrames: frames,
                vidMatrix: mat,
                dim: d,
                allowedIds: allowedIds
            )
            var hits: [VideoKeyframeHit] = bestPerVideo.map { iid, val in
                let prob = Float(1.0 / (1.0 + exp(-(scale * Double(val.cosine) + bias))))
                return VideoKeyframeHit(itemId: iid, timestampSeconds: val.ts, cosine: val.cosine, probability: prob)
            }
            hits.sort { $0.cosine > $1.cosine }
            return Array(hits.prefix(limit))
        }.value
    }

    // MARK: - Visual Near-Duplicate Detection (SigLIP 2 Cosine + Clique Diameter Guard)

    /// Clusters semantically near-duplicate images using Rust mmap `VecIndex` (when active)
    /// or chunked BLAS cosine similarity fallback with strict clique-diameter validation.
    func findSemanticNearDuplicates(
        minCosine: Float = 0.93,
        allowedIds: Set<String>? = nil,
        maxGroups: Int = 200
    ) async -> [SemanticNearDuplicateCluster] {
        let (activeVec, uidMap) = storeLock.withLock { (vecIndex, uidToItemId) }
        if let activeVec, !uidMap.isEmpty {
            return await Task.detached(priority: .userInitiated) {
                if Task.isCancelled { return [] }
                let allowedUids: [UInt64]? = allowedIds.map { set in
                    var out: [UInt64] = []
                    out.reserveCapacity(set.count)
                    for iid in set where !iid.isEmpty {
                        out.append(TroveLibraryHandle.itemUid(forId: iid))
                    }
                    return out
                }
                if let allowedUids, allowedUids.count < 2 {
                    return []
                }
                let groups = activeVec.findNearDuplicates(
                    threshold: minCosine,
                    maxGroups: maxGroups,
                    allowedUids: allowedUids
                )
                var clusters: [SemanticNearDuplicateCluster] = []
                clusters.reserveCapacity(groups.count)
                for g in groups {
                    var itemIds: [String] = []
                    itemIds.reserveCapacity(g.uids.count)
                    var seen = Set<String>()
                    for uid in g.uids {
                        guard let iid = uidMap[uid], !iid.isEmpty else { continue }
                        if let allowedIds, !allowedIds.contains(iid) { continue }
                        if seen.insert(iid).inserted {
                            itemIds.append(iid)
                        }
                    }
                    if itemIds.count >= 2 {
                        clusters.append(SemanticNearDuplicateCluster(
                            itemIds: itemIds,
                            minPairwiseCosine: g.minScore,
                            avgCosine: g.avgScore
                        ))
                    }
                }
                clusters.sort {
                    if abs($0.avgCosine - $1.avgCosine) > 0.005 { return $0.avgCosine > $1.avgCosine }
                    return $0.itemIds.count > $1.itemIds.count
                }
                return clusters
            }.value
        }

        let (allIds, allMat, d) = matrixSnapshot()
        guard allIds.count >= 2, d > 0, allMat.count == allIds.count * d else { return [] }

        return await Task.detached(priority: .userInitiated) {
            var ids: [String] = []
            var mat: [Float] = []
            if let allowedIds {
                ids.reserveCapacity(min(allIds.count, allowedIds.count))
                for (row, iid) in allIds.enumerated() where allowedIds.contains(iid) {
                    ids.append(iid)
                    let s = row * d
                    mat.append(contentsOf: allMat[s..<(s + d)])
                }
            } else {
                ids = allIds
                mat = allMat
            }

            let n = ids.count
            guard n >= 2 else { return [] }

            // Cap pairwise scan safely on huge libraries while scanning in 512-row BLAS blocks.
            let scanN = min(n, 25_000)
            var matT = [Float](repeating: 0, count: d * scanN)
            mat.withUnsafeBufferPointer { src in
                matT.withUnsafeMutableBufferPointer { dst in
                    guard let sp = src.baseAddress, let dp = dst.baseAddress else { return }
                    vDSP_mtrans(sp, 1, dp, 1, vDSP_Length(d), vDSP_Length(scanN))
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

            // Greedy clique-diameter verified grouping (every member must be >= minCosine - 0.03 to seed & group).
            let diameterFloor = max(0.80, minCosine - 0.03)
            var visited = [Bool](repeating: false, count: scanN)
            let degreeOrder = (0..<scanN).filter { !adj[$0].isEmpty }.sorted { adj[$0].count > adj[$1].count }
            var clusters: [SemanticNearDuplicateCluster] = []

            for seed in degreeOrder {
                if visited[seed] { continue }
                visited[seed] = true
                var members = [seed]
                let sortedNbrs = adj[seed].sorted { $0.1 > $1.1 }
                for (cand, _) in sortedNbrs {
                    if visited[cand] { continue }
                    // Verify clique diameter against all already-accepted members.
                    var fitsAll = true
                    for m in members {
                        var dot: Float = 0
                        mat.withUnsafeBufferPointer { mp in
                            vDSP_dotpr(mp.baseAddress!.advanced(by: cand * d), 1, mp.baseAddress!.advanced(by: m * d), 1, &dot, vDSP_Length(d))
                        }
                        if dot < diameterFloor {
                            fitsAll = false
                            break
                        }
                    }
                    if fitsAll {
                        visited[cand] = true
                        members.append(cand)
                        if members.count >= 24 { break }
                    }
                }

                if members.count >= 2 {
                    var minSim: Float = 1.0
                    var sumSim: Float = 0
                    var pairCount = 0
                    for a in 0..<members.count {
                        for b in (a + 1)..<members.count {
                            var dot: Float = 0
                            mat.withUnsafeBufferPointer { mp in
                                vDSP_dotpr(
                                    mp.baseAddress!.advanced(by: members[a] * d),
                                    1,
                                    mp.baseAddress!.advanced(by: members[b] * d),
                                    1,
                                    &dot,
                                    vDSP_Length(d)
                                )
                            }
                            minSim = min(minSim, dot)
                            sumSim += dot
                            pairCount += 1
                        }
                    }
                    let avgSim = pairCount > 0 ? sumSim / Float(pairCount) : minSim
                    clusters.append(SemanticNearDuplicateCluster(
                        itemIds: members.map { ids[$0] },
                        minPairwiseCosine: minSim,
                        avgCosine: avgSim
                    ))
                    if clusters.count >= maxGroups { break }
                }
            }

            clusters.sort {
                if abs($0.avgCosine - $1.avgCosine) > 0.005 { return $0.avgCosine > $1.avgCosine }
                return $0.itemIds.count > $1.itemIds.count
            }
            return clusters
        }.value
    }

    func suggestTags(
        itemIdx: UInt32,
        lib: TroveLibraryHandle,
        existingTags: [String],
        libraryTopTags: [String],
        packId: String = AIModelManager.semanticSigLIP2Id,
        topK: Int = 8,
        restrictedFolderIds: Set<String> = []
    ) async -> [TagSuggestion] {
        guard AIModelManager.isPackReady(packId),
              lib.itemPrivacyFlags(itemIdx: itemIdx).aiIndexingAllowed,
              let iid = lib.itemId(itemIdx: itemIdx)
        else { return [] }
        let brief = lib.itemBrief(itemIdx: itemIdx)
        if !restrictedFolderIds.isEmpty,
           brief?.folders.contains(where: { restrictedFolderIds.contains($0) }) == true
        {
            return []
        }
        let origPath = lib.originalPath(itemIdx: itemIdx)
        let thumbPath = lib.thumbPath(itemIdx: itemIdx)
        let ext = brief?.ext ?? ""
        let cachedVec = embedding(for: iid)
        let ownLower = Set(existingTags.map { $0.lowercased() })

        var candidates: [String] = []
        var seen = Set<String>()
        for t in libraryTopTags.prefix(150) {
            let clean = t.trimmingCharacters(in: .whitespacesAndNewlines)
            if !clean.isEmpty && !ownLower.contains(clean.lowercased()) && seen.insert(clean.lowercased()).inserted {
                candidates.append(clean)
            }
        }
        for c in Self.seedConcepts {
            let clean = c.split(separator: " ").first.map(String.init) ?? c
            if !ownLower.contains(clean.lowercased()) && seen.insert(clean.lowercased()).inserted {
                candidates.append(clean)
            }
        }
        guard !candidates.isEmpty else { return [] }

        let rt = self.runtime
        return await Task.detached(priority: .userInitiated) {
            guard let vec = cachedVec ?? (try? Self.encodeAssetSync(
                      runtime: rt,
                      originalPath: origPath,
                      thumbPath: thumbPath,
                      ext: ext,
                      packId: packId
                  )),
                  let scored = try? rt.scoreTagCandidates(imageVec: vec, candidates: candidates, packId: packId)
            else { return [] }
            return Array(scored.prefix(topK))
        }.value
    }

    // MARK: - MCP Local Loopback Semantic Bridge

    /// Structured payload matching the Rust `POST /api/ai/semantic-search` bridge contract.
    /// Reuses the Rust `VecIndex`-accelerated `search(...)` pipeline, performs defense-in-depth
    /// privacy filtering (`aiIndexingAllowed && mcpVisible`) in Swift before Rust's secondary
    /// `mcp_context = true` guard, and NEVER triggers model download UI.
    func searchBridgePayload(
        query: String,
        negativeQuery: String = "",
        limit: Int = 20,
        appState: AppState
    ) async -> [String: Any] {
        let packId = appState.aiModels.activeSemanticPackId
        let modelReady = AIModelManager.isPackReady(packId)
        guard let lib = appState.libHandle else {
            return [
                "ok": false,
                "code": "no_library",
                "message": "Trove 当前未打开任何资源库",
                "model": packId,
                "modelReady": modelReady,
                "indexedCount": 0,
                "items": [[String: Any]](),
            ]
        }
        guard modelReady else {
            return [
                "ok": false,
                "code": "model_not_installed",
                "message": "尚未安装 SigLIP 2 本地语义模型，请在 Trove「智能中心 → 本地模型」手动安装后重试",
                "model": packId,
                "modelReady": false,
                "indexedCount": indexedCount,
                "items": [[String: Any]](),
            ]
        }
        guard indexedCount > 0 || indexedVideoKeyframeCount > 0 else {
            return [
                "ok": false,
                "code": "index_empty",
                "message": "当前资源库尚未建立语义索引，请在 Trove「智能中心」建立索引或等待后台静默索引完成",
                "model": packId,
                "modelReady": true,
                "indexedCount": 0,
                "items": [[String: Any]](),
            ]
        }

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return [
                "ok": true,
                "code": "ok",
                "message": "",
                "model": packId,
                "modelReady": true,
                "indexedCount": indexedCount,
                "items": [[String: Any]](),
            ]
        }

        let cap = max(1, min(200, limit))
        do {
            let hits = try await search(
                query: trimmed,
                negativeQuery: negativeQuery,
                referenceItemIdx: nil,
                allowedIds: nil,
                lexicalRankedIds: nil,
                lib: lib,
                sensitivity: .broad,
                packId: packId
            )
            guard appState.libHandle === lib else {
                return [
                    "ok": false,
                    "code": "no_library",
                    "message": "资源库已切换，请重试",
                    "model": packId,
                    "modelReady": true,
                    "indexedCount": indexedCount,
                    "items": [[String: Any]](),
                ]
            }

            var items: [[String: Any]] = []
            items.reserveCapacity(min(cap, hits.count))
            for h in hits {
                guard let idx = appState.itemIndex(forItemId: h.id),
                      appState.isAIIndexingAllowed(itemIdx: idx),
                      appState.isMCPVisible(itemIdx: idx),
                      let brief = lib.itemBrief(itemIdx: idx),
                      brief.isDeleted != true
                else { continue }
                var entry: [String: Any] = [
                    "id": h.id,
                    "score": Double(h.probability),
                    "cosine": Double(h.cosine),
                    "name": brief.name,
                    "ext": brief.ext,
                ]
                if let ts = h.matchedTimestampSeconds {
                    entry["timestampSeconds"] = ts
                }
                items.append(entry)
                if items.count >= cap { break }
            }

            return [
                "ok": true,
                "code": "ok",
                "message": "",
                "model": packId,
                "modelReady": true,
                "indexedCount": indexedCount,
                "items": items,
            ]
        } catch {
            return [
                "ok": false,
                "code": "search_failed",
                "message": error.localizedDescription,
                "model": packId,
                "modelReady": true,
                "indexedCount": indexedCount,
                "items": [[String: Any]](),
            ]
        }
    }

    /// Convenience MCP bridge entry point returning filtered hit dictionaries (`id`, `score`, `cosine`, `name`, `ext`).
    func searchForBridge(
        query: String,
        negativeQuery: String = "",
        limit: Int = 20,
        appState: AppState
    ) async -> [[String: Any]] {
        let payload = await searchBridgePayload(
            query: query,
            negativeQuery: negativeQuery,
            limit: limit,
            appState: appState
        )
        return (payload["items"] as? [[String: Any]]) ?? []
    }

    // MARK: - Silent Single-Item Incremental Indexing (BackgroundAIQueue + Rust VecIndex Sync)

    func hasUpToDateEmbedding(for itemId: String, size: Int64, mtime: Int64, packId: String) -> Bool {
        storeLock.withLock {
            guard !rowIds.isEmpty,
                  modelId == packId,
                  let entry = itemEntries[itemId],
                  entry.size == size,
                  entry.mtime == mtime,
                  entry.row >= 0
            else { return false }
            if vecIndex != nil {
                let uid = TroveLibraryHandle.itemUid(forId: itemId)
                return uidToItemId[uid] == itemId
            }
            return (entry.row + 1) * embDim <= embMatrix.count
        }
    }

    /// Silently embeds a single item into the active semantic index when the model pack is
    /// already installed, synchronously upserting into Rust `VecIndex` + `uidToItemId` so
    /// 500k mmap vector search stays 100% consistent. Never shows toasts, sheets, or download prompts.
    func indexSingleItemSilently(
        itemIdx: UInt32,
        appState: AppState,
        packId: String? = nil
    ) async -> Bool {
        let targetPackId = packId ?? appState.aiModels.activeSemanticPackId
        guard !isBuilding,
              AIModelManager.isPackReady(targetPackId),
              let lib = appState.libHandle,
              let dir = storeLock.withLock({ cacheDir })
        else { return false }

        guard appState.isAIIndexingAllowed(itemIdx: itemIdx),
              let brief = lib.itemBrief(itemIdx: itemIdx),
              brief.isDeleted != true,
              !brief.id.isEmpty
        else { return false }

        let size = brief.size ?? 0
        let mtime = lib.itemMediaInfo(itemIdx: itemIdx)?.mtimeNs ?? (brief.mtime ?? 0)

        let (modelCompatible, needOpenVec): (Bool, Bool) = storeLock.withLock {
            let compat = rowIds.isEmpty || modelId.isEmpty || modelId == targetPackId
            let needOpen = (vecIndex == nil && rowIds.isEmpty)
            return (compat, needOpen)
        }
        guard modelCompatible else { return false }

        if hasUpToDateEmbedding(for: brief.id, size: size, mtime: mtime, packId: targetPackId) {
            return false
        }

        let origPath = lib.originalPath(itemIdx: itemIdx)
        let thumbPath = lib.thumbPath(itemIdx: itemIdx)
        guard origPath != nil || thumbPath != nil else { return false }

        let ext = brief.ext
        let rt = self.runtime
        let worker = Task.detached(priority: .background) { () -> (vec: [Float], dim: Int, scale: Double, bias: Double, openedVec: TroveVecIndexHandle?)? in
            if Task.isCancelled { return nil }
            let cal = rt.calibrationParams(packId: targetPackId)
            guard let vec = try? Self.encodeAssetSync(
                runtime: rt,
                originalPath: origPath,
                thumbPath: thumbPath,
                ext: ext,
                packId: targetPackId
            ), vec.count == cal.dim else {
                return nil
            }
            let openedVec = needOpenVec ? TroveVecIndexHandle(indexDir: dir.path, dim: UInt32(cal.dim)) : nil
            return (vec, cal.dim, cal.scale, cal.bias, openedVec)
        }
        let encoded = await withTaskCancellationHandler {
            await worker.value
        } onCancel: {
            worker.cancel()
        }

        guard !Task.isCancelled,
              let encoded,
              !isBuilding,
              appState.libHandle === lib,
              appState.isAIIndexingAllowed(itemIdx: itemIdx)
        else { return false }

        let uid = TroveLibraryHandle.itemUid(forId: brief.id)
        let nowTs = Date().timeIntervalSince1970
        let commit: (count: Int, activeVec: TroveVecIndexHandle?)? = storeLock.withLock {
            guard self.cacheDir == dir else { return nil }
            if self.rowIds.isEmpty {
                self.embDim = encoded.dim
                self.logitScale = encoded.scale
                self.logitBias = encoded.bias
                if self.vecIndex == nil, let opened = encoded.openedVec {
                    self.vecIndex = opened
                }
            } else if self.embDim != encoded.dim {
                return nil
            }

            let targetVec = self.vecIndex
            self.uidToItemId[uid] = brief.id

            if targetVec != nil {
                if let old = self.itemEntries[brief.id] {
                    self.itemEntries[brief.id] = SemanticIndexEntry(size: size, mtime: mtime, row: old.row)
                    if !self.embMatrix.isEmpty, old.row >= 0, (old.row + 1) * self.embDim <= self.embMatrix.count {
                        let start = old.row * self.embDim
                        self.embMatrix.replaceSubrange(start..<(start + self.embDim), with: encoded.vec)
                    }
                } else {
                    let newRow = self.rowIds.count
                    self.rowIds.append(brief.id)
                    self.itemEntries[brief.id] = SemanticIndexEntry(size: size, mtime: mtime, row: newRow)
                    if !self.embMatrix.isEmpty && self.embMatrix.count == newRow * self.embDim {
                        self.embMatrix.append(contentsOf: encoded.vec)
                    }
                }
            } else {
                if let old = self.itemEntries[brief.id],
                   old.row >= 0,
                   (old.row + 1) * self.embDim <= self.embMatrix.count
                {
                    let start = old.row * self.embDim
                    self.embMatrix.replaceSubrange(start..<(start + self.embDim), with: encoded.vec)
                    self.itemEntries[brief.id] = SemanticIndexEntry(size: size, mtime: mtime, row: old.row)
                } else {
                    let newRow = self.rowIds.count
                    self.rowIds.append(brief.id)
                    self.embMatrix.append(contentsOf: encoded.vec)
                    self.itemEntries[brief.id] = SemanticIndexEntry(size: size, mtime: mtime, row: newRow)
                }
            }
            return (self.rowIds.count, targetVec)
        }
        guard let commit else { return false }

        if let activeVec = commit.activeVec {
            let vecToUpsert = encoded.vec
            await Task.detached(priority: .utility) {
                _ = activeVec.upsertBatch(itemUids: [uid], vectorsFlat: vecToUpsert)
            }.value
        }

        self.modelId = targetPackId
        self.dim = encoded.dim
        self.indexedCount = commit.count
        self.lastBuiltAt = nowTs
        self.isRustVecIndexActive = (commit.activeVec != nil)
        scheduleSilentDiskFlush(dir: dir)
        return true
    }

    private func scheduleSilentDiskFlush(dir: URL) {
        silentDirtyDir = dir
        silentSaveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor [weak self] in
                self?.flushSilentPersistenceIfNeeded()
            }
        }
        silentSaveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    func flushSilentPersistenceIfNeeded() {
        silentSaveWork?.cancel()
        silentSaveWork = nil
        guard let targetDir = silentDirtyDir else { return }
        silentDirtyDir = nil

        let packSnap = modelId
        let snap: (dir: URL, meta: SemanticIndexMeta, matrix: [Float], hasVecIndex: Bool)? = storeLock.withLock {
            guard cacheDir == targetDir, !rowIds.isEmpty, embDim > 0 else { return nil }
            let meta = SemanticIndexMeta(
                version: 2,
                libraryPath: libraryPath,
                modelId: packSnap,
                dim: embDim,
                logitScale: logitScale,
                logitBias: logitBias,
                items: itemEntries,
                updatedAt: Date().timeIntervalSince1970
            )
            return (targetDir, meta, embMatrix, vecIndex != nil)
        }
        guard let snap else { return }
        silentPersistQueue.async {
            do {
                if snap.hasVecIndex {
                    try AICoreMLSupport.writeAtomicJSON(snap.meta, to: snap.dir.appendingPathComponent("index.json"))
                } else {
                    try Self.writeToDisk(dir: snap.dir, meta: snap.meta, matrix: snap.matrix)
                }
            } catch {
                fputs("[SemanticSearchEngine] silent flush failed: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    // MARK: - Incremental Thermal-Aware ANE Indexing

    func buildIndex(
        appState: AppState,
        packId: String = AIModelManager.semanticSigLIP2Id,
        forceRebuild: Bool = false,
        limit: Int = 0
    ) {
        guard !isBuilding, let lib = appState.libHandle, let dir = storeLock.withLock({ cacheDir }) else { return }
        guard AIModelManager.isPackReady(packId) else {
            appState.showToast("请先在智能中心安装语义搜图模型")
            appState.openAIStudio(tab: .models)
            return
        }

        let libPathSnap = storeLock.withLock { libraryPath }
        let (prevEntries, prevMatrix, prevVecSnap, prevModel, prevDim, capturedGen) = storeLock.withLock { () -> ([String: SemanticIndexEntry], [Float], TroveVecIndexHandle?, String, Int, UInt64) in
            let oldVec = forceRebuild ? nil : vecIndex
            if forceRebuild {
                // Close & unmap live Rust VecIndex handle BEFORE worker unlinks vec_index.* files.
                vecIndex = nil
            }
            return (itemEntries, embMatrix, oldVec, modelId, embDim, cacheGeneration)
        }
        let restrictedAIFolders = appState.restrictedAIFolderIds()

        silentSaveWork?.cancel()
        silentSaveWork = nil
        silentDirtyDir = nil
        isBuilding = true
        buildProgress = 0
        totalCandidates = 0
        itemsPerSec = 0
        etaSeconds = 0

        let taskId = "ai.semantic.index"
        let scheduler = TroveBackgroundScheduler.shared
        scheduler.registerTask(
            id: taskId,
            kind: .semanticIndex,
            title: "建立画面语义索引",
            detail: "正在准备素材列表…",
            total: 0
        ) { [weak self] in
            self?.cancelBuild()
        }

        let rt = self.runtime
        let onTotals: @MainActor @Sendable (Int, Int, Double) -> Void = { [weak self] total, idxCnt, prog in
            guard let self, self.storeLock.withLock({ self.cacheDir == dir }) else { return }
            self.totalCandidates = total
            self.indexedCount = idxCnt
            self.buildProgress = prog
            TroveBackgroundScheduler.shared.updateTask(
                id: taskId,
                detail: "已索引 \(idxCnt) / \(total) 项",
                processed: idxCnt,
                total: total,
                progress: prog
            )
        }
        let onProgress: @MainActor @Sendable (Int, Double, Double, Double) -> Void = { [weak self] idxCnt, prog, ips, eta in
            guard let self, self.storeLock.withLock({ self.cacheDir == dir }) else { return }
            self.indexedCount = idxCnt
            self.buildProgress = prog
            self.itemsPerSec = ips
            self.etaSeconds = eta
            let detail = ips > 0.1
                ? String(format: "%d / %d · %.1f 项/秒", idxCnt, self.totalCandidates, ips)
                : "\(idxCnt) / \(self.totalCandidates)"
            TroveBackgroundScheduler.shared.updateTask(
                id: taskId,
                detail: detail,
                processed: idxCnt,
                total: self.totalCandidates,
                progress: prog
            )
        }

        struct BuildResult: Sendable {
            let entries: [String: SemanticIndexEntry]
            let ids: [String]
            let matrix: [Float]
            let vecIndex: TroveVecIndexHandle?
            let uidToItemId: [UInt64: String]
            let meta: SemanticIndexMeta
            let newlyEmbedded: Int
            let failedCount: Int
            let skippedPrivacyCount: Int
            let firstError: String?
            let finalSpeed: Double
            let cancelled: Bool
        }

        buildTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            let worker = Task.detached(priority: .utility) { () -> BuildResult in
                let cal = rt.calibrationParams(packId: packId)
                let sameModelAndDim = !forceRebuild && prevModel == packId && prevDim == cal.dim

                // Prepare Rust mmap quantized vector index (zero full-file write amplification via WAL).
                var reusablePrevVec = prevVecSnap
                let activeVec: TroveVecIndexHandle?
                if forceRebuild || (!prevEntries.isEmpty && !sameModelAndDim) {
                    reusablePrevVec = nil
                    await MainActor.run { [weak self] in
                        guard let self else { return }
                        self.storeLock.withLock {
                            if self.cacheDir == dir && self.cacheGeneration == capturedGen {
                                self.vecIndex = nil
                            }
                        }
                    }
                    Self.removeVecIndexFiles(in: dir)
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent("embs.bin"))
                    activeVec = TroveVecIndexHandle(indexDir: dir.path, dim: UInt32(cal.dim))
                } else if let prevVec = reusablePrevVec, (prevVec.stats()?.dim ?? 0) == cal.dim {
                    activeVec = prevVec
                } else {
                    reusablePrevVec = nil
                    activeVec = TroveVecIndexHandle(indexDir: dir.path, dim: UInt32(cal.dim))
                }

                let vecAliveBefore = activeVec?.stats()?.aliveCount ?? 0
                let canReuseViaVec = sameModelAndDim && activeVec != nil && vecAliveBefore > 0
                let canReuseViaMatrix = sameModelAndDim && !prevMatrix.isEmpty

                struct Job: Sendable {
                    let id: String
                    let originalPath: String?
                    let thumbPath: String?
                    let ext: String
                    let size: Int64
                    let mtime: Int64
                }

                let totalItems = lib.itemCount
                var jobs: [Job] = []
                var skippedPrivacyCount = 0
                jobs.reserveCapacity(limit > 0 ? min(totalItems, limit) : totalItems)
                for i in 0..<totalItems {
                    if Task.isCancelled { break }
                    if limit > 0 && jobs.count >= limit { break }
                    let idx = UInt32(i)
                    guard let brief = lib.itemBrief(itemIdx: idx), brief.isDeleted != true else { continue }
                    guard AppState.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: restrictedAIFolders) else {
                        skippedPrivacyCount += 1
                        continue
                    }
                    let origPath = lib.originalPath(itemIdx: idx)
                    let thumbPath = lib.thumbPath(itemIdx: idx)
                    guard origPath != nil || thumbPath != nil else { continue }
                    let mtime = lib.itemMediaInfo(itemIdx: idx)?.mtimeNs ?? (brief.mtime ?? 0)
                    jobs.append(Job(
                        id: brief.id,
                        originalPath: origPath,
                        thumbPath: thumbPath,
                        ext: brief.ext,
                        size: brief.size ?? 0,
                        mtime: mtime
                    ))
                }

                let t0 = CFAbsoluteTimeGetCurrent()
                var nextEntries: [String: SemanticIndexEntry] = [:]
                var nextIds: [String] = []
                var nextMatrix: [Float] = []
                var nextUidMap: [UInt64: String] = [:]
                nextEntries.reserveCapacity(jobs.count)
                nextIds.reserveCapacity(jobs.count)
                nextUidMap.reserveCapacity(jobs.count)
                if activeVec == nil {
                    nextMatrix.reserveCapacity(jobs.count * cal.dim)
                }

                let currentJobIds = Set(jobs.map(\.id))
                if let activeVec, canReuseViaVec {
                    var staleUids: [UInt64] = []
                    for oldId in prevEntries.keys where !currentJobIds.contains(oldId) {
                        staleUids.append(TroveLibraryHandle.itemUid(forId: oldId))
                    }
                    if !staleUids.isEmpty {
                        _ = activeVec.removeBatch(itemUids: staleUids)
                    }
                }

                var todo: [Job] = []
                var pendingMigrateUids: [UInt64] = []
                var pendingMigrateVecs: [Float] = []
                for j in jobs {
                    if let old = prevEntries[j.id], old.size == j.size, old.mtime == j.mtime {
                        if canReuseViaVec {
                            let newRow = nextIds.count
                            nextIds.append(j.id)
                            nextEntries[j.id] = SemanticIndexEntry(size: j.size, mtime: j.mtime, row: newRow)
                            nextUidMap[TroveLibraryHandle.itemUid(forId: j.id)] = j.id
                            continue
                        } else if canReuseViaMatrix {
                            let start = old.row * cal.dim
                            let end = start + cal.dim
                            if start >= 0 && end <= prevMatrix.count {
                                let newRow = nextIds.count
                                nextIds.append(j.id)
                                nextEntries[j.id] = SemanticIndexEntry(size: j.size, mtime: j.mtime, row: newRow)
                                let uid = TroveLibraryHandle.itemUid(forId: j.id)
                                nextUidMap[uid] = j.id
                                if let activeVec {
                                    pendingMigrateUids.append(uid)
                                    pendingMigrateVecs.append(contentsOf: prevMatrix[start..<end])
                                    if pendingMigrateUids.count >= 512 {
                                        _ = activeVec.upsertBatch(itemUids: pendingMigrateUids, vectorsFlat: pendingMigrateVecs)
                                        pendingMigrateUids.removeAll(keepingCapacity: true)
                                        pendingMigrateVecs.removeAll(keepingCapacity: true)
                                    }
                                } else {
                                    nextMatrix.append(contentsOf: prevMatrix[start..<end])
                                }
                                continue
                            }
                        }
                    }
                    todo.append(j)
                }
                if let activeVec, !pendingMigrateUids.isEmpty {
                    _ = activeVec.upsertBatch(itemUids: pendingMigrateUids, vectorsFlat: pendingMigrateVecs)
                    pendingMigrateUids.removeAll()
                    pendingMigrateVecs.removeAll()
                }

                let total = jobs.count
                var processed = nextIds.count
                var newlyEmbedded = 0
                var failedCount = 0
                var firstError: String? = nil
                var lastCheckpointTime = t0
                var lastCheckpointEmbedded = 0

                var walBatchUids: [UInt64] = []
                var walBatchVecs: [Float] = []
                walBatchUids.reserveCapacity(64)
                walBatchVecs.reserveCapacity(64 * cal.dim)

                func flushWalBatch() {
                    guard let activeVec, !walBatchUids.isEmpty else { return }
                    _ = activeVec.upsertBatch(itemUids: walBatchUids, vectorsFlat: walBatchVecs)
                    walBatchUids.removeAll(keepingCapacity: true)
                    walBatchVecs.removeAll(keepingCapacity: true)
                }

                await onTotals(total, processed, total > 0 ? Double(processed) / Double(total) : 1.0)

                // Dynamically thermal-governed ANE embedding pipeline (1..4 concurrent workers)
                await scheduler.runAdaptiveBatch(
                    items: todo,
                    baseConcurrency: 4,
                    kind: .semanticIndex,
                    work: { job -> Result<[Float], Error> in
                        do {
                            let vec = try Self.encodeAssetSync(
                                runtime: rt,
                                originalPath: job.originalPath,
                                thumbPath: job.thumbPath,
                                ext: job.ext,
                                packId: packId
                            )
                            return .success(vec)
                        } catch {
                            return .failure(error)
                        }
                    },
                    onResult: { job, outcome in
                        switch outcome {
                        case .success(let vec) where vec.count == cal.dim:
                            let newRow = nextIds.count
                            let uid = TroveLibraryHandle.itemUid(forId: job.id)
                            nextIds.append(job.id)
                            nextEntries[job.id] = SemanticIndexEntry(size: job.size, mtime: job.mtime, row: newRow)
                            nextUidMap[uid] = job.id
                            if activeVec != nil {
                                walBatchUids.append(uid)
                                walBatchVecs.append(contentsOf: vec)
                                if walBatchUids.count >= 64 {
                                    flushWalBatch()
                                }
                            } else {
                                nextMatrix.append(contentsOf: vec)
                            }
                            newlyEmbedded += 1
                        case .success:
                            failedCount += 1
                            if firstError == nil { firstError = "向量维度不匹配" }
                        case .failure(let err):
                            if !(err is CancellationError) {
                                failedCount += 1
                                if firstError == nil { firstError = err.localizedDescription }
                            }
                        }
                        processed += 1

                        // Checkpoint metadata every 1000 newly embedded items OR every 30s (O(1) WAL flush!).
                        let now = CFAbsoluteTimeGetCurrent()
                        if newlyEmbedded - lastCheckpointEmbedded >= 1000
                            || (newlyEmbedded > lastCheckpointEmbedded && now - lastCheckpointTime >= 30.0)
                        {
                            lastCheckpointEmbedded = newlyEmbedded
                            lastCheckpointTime = now
                            flushWalBatch()
                            let meta = SemanticIndexMeta(
                                version: 2,
                                libraryPath: libPathSnap,
                                modelId: packId,
                                dim: cal.dim,
                                logitScale: cal.scale,
                                logitBias: cal.bias,
                                items: nextEntries,
                                updatedAt: Date().timeIntervalSince1970
                            )
                            do {
                                if activeVec != nil {
                                    try AICoreMLSupport.writeAtomicJSON(meta, to: dir.appendingPathComponent("index.json"))
                                } else {
                                    try Self.writeToDisk(dir: dir, meta: meta, matrix: nextMatrix)
                                }
                            } catch {
                                fputs("[SemanticSearchEngine] checkpoint write failed: \(error.localizedDescription)\n", stderr)
                            }
                        }

                        if processed % 12 == 0 || processed == total {
                            let dt = max(0.05, now - t0)
                            let ips = Double(newlyEmbedded) / dt
                            let rem = max(0, total - processed)
                            let eta = ips > 0.1 ? Double(rem) / ips : 0
                            let prog = total > 0 ? Double(processed) / Double(total) : 1.0
                            await onProgress(nextIds.count, prog, ips, eta)
                        }
                    }
                )

                flushWalBatch()
                if let activeVec {
                    _ = activeVec.compact()
                }

                let cancelled = Task.isCancelled
                let finalMeta = SemanticIndexMeta(
                    version: 2,
                    libraryPath: libPathSnap,
                    modelId: packId,
                    dim: cal.dim,
                    logitScale: cal.scale,
                    logitBias: cal.bias,
                    items: nextEntries,
                    updatedAt: Date().timeIntervalSince1970
                )
                let stillValidToPersist = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    return self.storeLock.withLock { self.cacheDir == dir && self.cacheGeneration == capturedGen }
                }
                if stillValidToPersist && (!nextIds.isEmpty || forceRebuild || skippedPrivacyCount > 0) {
                    do {
                        if activeVec != nil {
                            try AICoreMLSupport.writeAtomicJSON(finalMeta, to: dir.appendingPathComponent("index.json"))
                            // Remove stale legacy float32 embs.bin once Rust mmap VecIndex owns the store.
                            try? FileManager.default.removeItem(at: dir.appendingPathComponent("embs.bin"))
                        } else {
                            try Self.writeToDisk(dir: dir, meta: finalMeta, matrix: nextMatrix)
                        }
                    } catch {
                        fputs("[SemanticSearchEngine] final write failed: \(error.localizedDescription)\n", stderr)
                    }
                }

                let elapsed = CFAbsoluteTimeGetCurrent() - t0
                let finalSpeed = elapsed > 0.05 ? Double(newlyEmbedded) / elapsed : 0
                return BuildResult(
                    entries: nextEntries,
                    ids: nextIds,
                    matrix: nextMatrix,
                    vecIndex: activeVec,
                    uidToItemId: nextUidMap,
                    meta: finalMeta,
                    newlyEmbedded: newlyEmbedded,
                    failedCount: failedCount,
                    skippedPrivacyCount: skippedPrivacyCount,
                    firstError: firstError,
                    finalSpeed: finalSpeed,
                    cancelled: cancelled
                )
            }
            let res = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self else { return }
            let stillCurrent: Bool = self.storeLock.withLock {
                guard self.cacheDir == dir && self.cacheGeneration == capturedGen else { return false }
                self.itemEntries = res.entries
                self.rowIds = res.ids
                self.embMatrix = res.matrix
                self.vecIndex = res.vecIndex
                self.uidToItemId = res.uidToItemId
                self.embDim = res.meta.dim
                self.logitScale = res.meta.logitScale
                self.logitBias = res.meta.logitBias
                return true
            }
            guard stillCurrent else { return }

            self.modelId = packId
            self.dim = res.meta.dim
            self.indexedCount = res.ids.count
            self.lastBuiltAt = res.meta.updatedAt
            self.isRustVecIndexActive = res.vecIndex != nil
            self.isBuilding = false
            self.buildProgress = 1.0
            self.itemsPerSec = res.finalSpeed
            self.etaSeconds = 0

            guard let appState, appState.libHandle === lib else { return }
            let privacySuffix = res.skippedPrivacyCount > 0
                ? "（已按隐私规则跳过 \(res.skippedPrivacyCount) 项）"
                : ""
            if res.cancelled {
                appState.showToast("已暂停语义索引（已保存 \(res.ids.count) 项进度）\(privacySuffix)")
            } else if res.newlyEmbedded == 0 && res.failedCount > 0 {
                let errDetail = res.firstError ?? "CoreML 推理失败"
                appState.showToast("语义索引失败（\(res.failedCount) 项出错：\(errDetail)）\(privacySuffix)")
            } else if res.ids.isEmpty && res.skippedPrivacyCount > 0 {
                appState.showToast("已按隐私规则跳过全部 \(res.skippedPrivacyCount) 项素材，未建立语义索引")
            } else {
                appState.showToast(
                    String(
                        format: "语义索引完成：共 %d 项（新增 %d，%.1f 张/秒）%@",
                        res.ids.count,
                        res.newlyEmbedded,
                        res.finalSpeed,
                        privacySuffix
                    )
                )
            }
        }
    }

    func cancelBuild() {
        buildTask?.cancel()
        buildTask = nil
    }

    func clearIndex() {
        silentSaveWork?.cancel()
        silentSaveWork = nil
        silentDirtyDir = nil
        buildTask?.cancel()
        buildTask = nil
        isBuilding = false
        videoTask?.cancel()
        videoTask = nil
        isIndexingVideoKeyframes = false
        TroveBackgroundScheduler.shared.finishTask(id: "ai.semantic.index")
        TroveBackgroundScheduler.shared.finishTask(id: "ai.semantic.video")
        let dir = storeLock.withLock { () -> URL? in
            cacheGeneration &+= 1
            itemEntries = [:]
            rowIds = []
            embMatrix = []
            vecIndex = nil
            uidToItemId = [:]
            videoFrames = []
            videoFrameMatrix = []
            videoIndexedStamps = [:]
            return cacheDir
        }
        if let dir {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("index.json"))
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("embs.bin"))
            Self.removeVecIndexFiles(in: dir)
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("video_keyframes.json"))
            try? FileManager.default.removeItem(at: dir.appendingPathComponent("video_keyframes.bin"))
        }
        indexedCount = 0
        indexedVideoKeyframeCount = 0
        lastBuiltAt = nil
        isRustVecIndexActive = false
        lastMatchedTimestampById.removeAll()
    }

    func diskUsageBytes() -> Int64 {
        guard let dir = storeLock.withLock({ cacheDir }) else { return 0 }
        return AIModelManager.directorySize(dir)
    }

    // MARK: - Internal Disk Persistence (also used by Verify)

    func replaceInMemoryState(dir: URL, libraryPath: String, meta: SemanticIndexMeta, ids: [String], matrix: [Float]) {
        var uidMap: [UInt64: String] = [:]
        uidMap.reserveCapacity(ids.count)
        var uids: [UInt64] = []
        uids.reserveCapacity(ids.count)
        for iid in ids {
            let u = TroveLibraryHandle.itemUid(forId: iid)
            uids.append(u)
            if !iid.isEmpty { uidMap[u] = iid }
        }
        var openedVec: TroveVecIndexHandle? = nil
        if meta.dim > 0 && !ids.isEmpty && matrix.count == ids.count * meta.dim {
            Self.removeVecIndexFiles(in: dir)
            if let vh = TroveVecIndexHandle(indexDir: dir.path, dim: UInt32(meta.dim)) {
                _ = vh.upsertBatch(itemUids: uids, vectorsFlat: matrix)
                _ = vh.compact()
                openedVec = vh
            }
        }
        storeLock.withLock {
            self.cacheDir = dir
            self.libraryPath = libraryPath
            self.itemEntries = meta.items
            self.rowIds = ids
            self.embMatrix = matrix
            self.vecIndex = openedVec
            self.uidToItemId = uidMap
            self.embDim = meta.dim
            self.logitScale = meta.logitScale
            self.logitBias = meta.logitBias
        }
        self.isRustVecIndexActive = openedVec != nil
    }

    private nonisolated static func removeVecIndexFiles(in dir: URL) {
        let fm = FileManager.default
        for name in vecIndexFileNames {
            try? fm.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    /// Loads `index.json` + Rust mmap `TroveVecIndexHandle`, seamlessly migrating legacy `embs.bin`
    /// on first open and dropping multi-GB float32 RAM matrices once quantized mmap slabs are active.
    private nonisolated static func loadOrMigrateStore(
        dir: URL
    ) -> (meta: SemanticIndexMeta, rowIds: [String], matrix: [Float], vecIndex: TroveVecIndexHandle?, uidToItemId: [UInt64: String])? {
        let idxURL = dir.appendingPathComponent("index.json")
        guard let idxData = try? Data(contentsOf: idxURL),
              let meta = try? JSONDecoder().decode(SemanticIndexMeta.self, from: idxData),
              meta.version == 2,
              meta.dim > 0,
              !meta.items.isEmpty
        else { return nil }

        let rowCount = meta.items.count
        var ids = [String](repeating: "", count: rowCount)
        var uidMap: [UInt64: String] = [:]
        uidMap.reserveCapacity(rowCount)
        for (iid, e) in meta.items {
            if e.row >= 0 && e.row < rowCount {
                ids[e.row] = iid
            }
            if !iid.isEmpty {
                uidMap[TroveLibraryHandle.itemUid(forId: iid)] = iid
            }
        }

        if let vec = TroveVecIndexHandle(indexDir: dir.path, dim: UInt32(meta.dim)) {
            if let st = vec.stats(), st.aliveCount > 0 {
                // Pure Rust mmap VecIndex already active — zero Swift float32 RAM allocation!
                return (meta, ids, [], vec, uidMap)
            }
            // One-time smooth migration from legacy `embs.bin` into quantized Rust mmap VecIndex.
            let binURL = dir.appendingPathComponent("embs.bin")
            if let mat = AICoreMLSupport.readEmbeddingMatrix(from: binURL, expectedFloats: rowCount * meta.dim) {
                let chunkSize = 2048
                var offset = 0
                while offset < rowCount {
                    let end = min(rowCount, offset + chunkSize)
                    var chunkUids: [UInt64] = []
                    var chunkVecs: [Float] = []
                    chunkUids.reserveCapacity(end - offset)
                    chunkVecs.reserveCapacity((end - offset) * meta.dim)
                    for r in offset..<end {
                        let iid = ids[r]
                        guard !iid.isEmpty else { continue }
                        chunkUids.append(TroveLibraryHandle.itemUid(forId: iid))
                        let s = r * meta.dim
                        chunkVecs.append(contentsOf: mat[s..<(s + meta.dim)])
                    }
                    if !chunkUids.isEmpty {
                        _ = vec.upsertBatch(itemUids: chunkUids, vectorsFlat: chunkVecs)
                    }
                    offset = end
                }
                _ = vec.compact()
                if (vec.stats()?.aliveCount ?? 0) > 0 {
                    return (meta, ids, [], vec, uidMap)
                }
                return (meta, ids, mat, nil, uidMap)
            }
            return nil
        }

        // Fallback to legacy float32 embs.bin if Rust VecIndex could not be opened.
        guard let legacy = readFromDisk(dir: dir) else { return nil }
        return (legacy.meta, legacy.rowIds, legacy.matrix, nil, uidMap)
    }

    nonisolated static func readFromDisk(dir: URL) -> (meta: SemanticIndexMeta, rowIds: [String], matrix: [Float])? {
        let idxURL = dir.appendingPathComponent("index.json")
        let binURL = dir.appendingPathComponent("embs.bin")
        guard let idxData = try? Data(contentsOf: idxURL),
              let meta = try? JSONDecoder().decode(SemanticIndexMeta.self, from: idxData),
              meta.version == 2,
              meta.dim > 0
        else { return nil }

        let rowCount = meta.items.count
        guard rowCount > 0,
              let mat = AICoreMLSupport.readEmbeddingMatrix(from: binURL, expectedFloats: rowCount * meta.dim)
        else { return nil }

        var ids = [String](repeating: "", count: rowCount)
        for (iid, e) in meta.items where e.row >= 0 && e.row < rowCount {
            ids[e.row] = iid
        }
        return (meta, ids, mat)
    }

    nonisolated static func writeToDisk(dir: URL, meta: SemanticIndexMeta, matrix: [Float]) throws {
        try AICoreMLSupport.writeEmbeddingMatrix(matrix, to: dir.appendingPathComponent("embs.bin"))
        try AICoreMLSupport.writeAtomicJSON(meta, to: dir.appendingPathComponent("index.json"))
    }

    nonisolated static func readVideoKeyframesFromDisk(dir: URL) -> (meta: VideoKeyframeIndexMeta, matrix: [Float])? {
        let idxURL = dir.appendingPathComponent("video_keyframes.json")
        let binURL = dir.appendingPathComponent("video_keyframes.bin")
        guard let idxData = try? Data(contentsOf: idxURL),
              let meta = try? JSONDecoder().decode(VideoKeyframeIndexMeta.self, from: idxData),
              meta.version == 1,
              meta.dim > 0,
              !meta.frames.isEmpty,
              let mat = AICoreMLSupport.readEmbeddingMatrix(from: binURL, expectedFloats: meta.frames.count * meta.dim)
        else { return nil }
        return (meta, mat)
    }

    nonisolated static func writeVideoKeyframesToDisk(dir: URL, meta: VideoKeyframeIndexMeta, matrix: [Float]) throws {
        try AICoreMLSupport.writeEmbeddingMatrix(matrix, to: dir.appendingPathComponent("video_keyframes.bin"))
        try AICoreMLSupport.writeAtomicJSON(meta, to: dir.appendingPathComponent("video_keyframes.json"))
    }
}
