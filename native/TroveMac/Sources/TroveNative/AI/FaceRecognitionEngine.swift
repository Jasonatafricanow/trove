import Accelerate
import AppKit
import Combine
import Foundation

enum PeopleFilterTab: String, CaseIterable, Identifiable {
    case all
    case favorite
    case named
    case unnamed
    case single
    case hidden

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all: return TroveL10n.t("people.tab.all", fallback: "全部")
        case .favorite: return TroveL10n.t("people.tab.favorite", fallback: "收藏")
        case .named: return TroveL10n.t("people.tab.named", fallback: "已命名")
        case .unnamed: return TroveL10n.t("people.tab.unnamed", fallback: "未命名")
        case .single: return TroveL10n.t("people.tab.single", fallback: "单张脸")
        case .hidden: return TroveL10n.t("people.tab.hidden", fallback: "已隐藏")
        }
    }
}

enum PeopleSortMode: String, CaseIterable, Identifiable {
    case count
    case name
    case seq

    var id: String { rawValue }

    var label: String {
        switch self {
        case .count: return TroveL10n.t("people.sort.face_count", fallback: "人脸数量")
        case .name: return TroveL10n.t("people.sort.name", fallback: "人物姓名")
        case .seq: return TroveL10n.t("people.sort.seq", fallback: "发现顺序")
        }
    }
}

enum PersonFacesSortMode: String, CaseIterable, Identifiable {
    case quality
    case outlier

    var id: String { rawValue }

    var label: String {
        switch self {
        case .quality: return TroveL10n.t("people.faces.sort.quality", fallback: "清晰度优先")
        case .outlier: return TroveL10n.t("people.faces.sort.outlier", fallback: "异类度优先（快速剔错）")
        }
    }
}

struct FaceItemRecord: Codable, Sendable {
    var m: Int64
    var s: Int64
    var r: [Int]
}

struct FaceRecord: Codable, Hashable, Sendable {
    var i: String            // itemId
    var b: [Float]           // pixel box [x1, y1, x2, y2] in detection frame
    var bn: [Float]?         // normalized top-left [x, y, w, h] in [0, 1]
    var q: Float             // quality [0, 1]
    var w: Float             // pixel width
    var yaw: Float?          // radians
    var p: String            // personId
    var pinned: Bool?
    var ignored: Bool?
    var cover: Bool?
    var fid: String? = nil   // stable face identifier for partitioned Rust mmap VecIndex

    func resolvedFaceId(row: Int) -> String {
        if let fid, !fid.isEmpty { return fid }
        return "legacy:\(i):\(row)"
    }

    func vecUid(row: Int) -> UInt64 {
        TroveVecIndexHandle.faceUid(faceId: resolvedFaceId(row: row))
    }
}

struct FacePersonRecord: Codable, Identifiable, Hashable, Sendable {
    var id: String
    var name: String
    var seq: Int
    var n: Int
    var row: Int
    var cover: Int
    var favorite: Bool?
    var hidden: Bool?

    var isNamed: Bool {
        !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var displayLabel: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "人物 \(seq)" : trimmed
    }
}

struct FaceIndexMeta: Codable, Sendable {
    var v: Int = 2
    var library: String
    var modelId: String
    var dim: Int
    var clusterThreshold: Float
    var minQuality: Float
    var minWidth: Float
    var items: [String: FaceItemRecord]
    var faces: [FaceRecord]
    var people: [FacePersonRecord]
    var assign: [String: [String]]
    var dismissedMerges: [String]?
    var updatedAt: TimeInterval
}

struct FaceMergeSuggestion: Identifiable, Hashable, Sendable {
    var id: String { "\(pidA)|\(pidB)" }
    let pidA: String
    let pidB: String
    let similarity: Float
}

enum FaceRenameOutcome: Equatable, Sendable {
    case renamed(pid: String, name: String)
    case mergedInto(targetPid: String, name: String)
    case nameCollision(existingPid: String, existingName: String, existingFaceCount: Int)
    case cleared(pid: String, fallbackLabel: String)
    case unchanged
}

struct FaceOverlayInfo: Identifiable, Hashable, Sendable {
    var id: Int { row }
    let row: Int
    let itemId: String
    let normRect: CGRect // top-left normalized [0..1]
    let personId: String
    let personLabel: String
    let isNamed: Bool
    let quality: Float
    let ignored: Bool
    let pinned: Bool
    let cropPath: String?
    let centroidSimilarity: Float?

    init(
        row: Int,
        itemId: String,
        normRect: CGRect,
        personId: String,
        personLabel: String,
        isNamed: Bool,
        quality: Float,
        ignored: Bool,
        pinned: Bool,
        cropPath: String?,
        centroidSimilarity: Float? = nil
    ) {
        self.row = row
        self.itemId = itemId
        self.normRect = normRect
        self.personId = personId
        self.personLabel = personLabel
        self.isNamed = isNamed
        self.quality = quality
        self.ignored = ignored
        self.pinned = pinned
        self.cropPath = cropPath
        self.centroidSimilarity = centroidSimilarity
    }
}

@MainActor
final class FaceRecognitionEngine: ObservableObject {
    @Published var people: [FacePersonRecord] = []
    @Published var totalFaces: Int = 0
    @Published var ignoredFacesCount: Int = 0
    @Published var imagesWithFace: Int = 0
    @Published var scannedItemsCount: Int = 0
    @Published var lastScannedAt: TimeInterval? = nil
    @Published var mergeSuggestions: [FaceMergeSuggestion] = []
    @Published var isScanning: Bool = false
    @Published var scanProgress: Double = 0.0
    @Published var scannedCount: Int = 0
    @Published var totalCandidates: Int = 0
    @Published var activeModelId: String = AIModelManager.faceAuraFaceId
    @Published var clusterThreshold: Float = 0.48
    @Published var minQuality: Float = 0.28
    @Published var isLoaded: Bool = false
    @Published var isRustFaceVecIndexActive: Bool = false

    let runtime = FaceCoreMLRuntime()
    private let lock = NSLock()
    private let persistQueue = DispatchQueue(label: "com.trove.face.persist", qos: .utility)
    private var cacheDir: URL?
    private var cacheGeneration: UInt64 = 0
    private var libraryPath: String = ""
    private var meta: FaceIndexMeta? {
        didSet {
            cachedPeopleById.removeAll(keepingCapacity: true)
            cachedCropExistsByRow.removeAll(keepingCapacity: true)
        }
    }
    private var cachedPeopleById: [String: FacePersonRecord] = [:]
    private var cachedCropExistsByRow: [Int: Bool] = [:]
    /// Partitioned Rust mmap `VecIndex` (`STATE_DIR/facecache/<libKey>/vec/`, UID = `TroveVecIndexHandle.faceUid`).
    /// When active, `embsMatrix` stays empty (`[]`) to eliminate 500k Swift heap RAM pressure.
    private var faceVecIndex: TroveVecIndexHandle?
    private var embsMatrix: [Float] = [] // legacy fallback only when `faceVecIndex == nil`
    private var scanTask: Task<Void, Never>?
    private var mergeSuggestionTask: Task<Void, Never>?
    private var mergeSuggestionGeneration: UInt64 = 0

    // Incremental single-item scaling & debounced persistence state.
    private static let incrementalReclusterThreshold: Int = 24
    private static let incrementalPersistBatchSize: Int = 16
    private static let incrementalPersistDebounceNs: UInt64 = 2_500_000_000
    private var pendingUnmatchedIncrementalFaces: Int = 0
    private var pendingIncrementalPersistCount: Int = 0
    private var pendingIncrementalPersistNeedsEmbs: Bool = false
    private var pendingIncrementalPersistDir: URL? = nil
    private var pendingIncrementalPersistTask: Task<Void, Never>? = nil
    private var terminateCancellable: AnyCancellable? = nil

    init() {
        terminateCancellable = NotificationCenter.default
            .publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                if Thread.isMainThread {
                    MainActor.assumeIsolated {
                        self?.flushPendingIncrementalPersistence(sync: true)
                    }
                } else {
                    Task { @MainActor [weak self] in
                        self?.flushPendingIncrementalPersistence(sync: true)
                    }
                }
            }
    }

    /// Standard raster + PSD/PSB + Apple ImageIO RAW formats supported for face scanning.
    nonisolated static let standardImageExts: Set<String> = [
        "jpg", "jpeg", "png", "webp", "bmp", "tif", "tiff", "avif", "heic", "heif",
        "psd", "psb",
    ]

    nonisolated static let rawImageExts: Set<String> = AICoreMLSupport.rawExts

    nonisolated static let supportedFaceImageExts: Set<String> = standardImageExts.union(rawImageExts)

    nonisolated static let supportedFaceExts: Set<String> = supportedFaceImageExts

    nonisolated static func isFaceSupportedExtension(_ ext: String) -> Bool {
        supportedFaceExts.contains(AICoreMLSupport.normalizedExtension(ext))
    }

    var visiblePeopleCount: Int {
        people.filter { !($0.hidden ?? false) && $0.n > 0 }.count
    }

    var namedPeopleCount: Int {
        people.filter { !($0.hidden ?? false) && $0.isNamed }.count
    }

    nonisolated static func cacheDirectory(for libraryURL: URL) -> URL {
        let key = TrovePaths.libraryKey(for: libraryURL)
        return TrovePaths.faceCacheDir().appendingPathComponent(key, isDirectory: true)
    }

    nonisolated static func vecDirectory(for faceCacheDir: URL) -> URL {
        faceCacheDir.appendingPathComponent("vec", isDirectory: true)
    }

    @inline(__always)
    nonisolated static func centroidUid(forPersonId pid: String) -> UInt64 {
        TroveVecIndexHandle.faceUid(faceId: "centroid:\(pid)")
    }

    nonisolated static func makeStableFaceId(itemId: String) -> String {
        "\(itemId)_\(UUID().uuidString.prefix(8))"
    }

    /// Reads face + person centroid vectors into a flat `[(F + P) * dim]` matrix on demand from
    /// partitioned Rust `mmap VecIndex` (used only transiently off-MainActor during full reclustering).
    nonisolated private static func materializeMatrixFromVecIndex(
        meta: FaceIndexMeta,
        vecIndex: TroveVecIndexHandle,
        includeCentroids: Bool = true
    ) -> [Float] {
        let dim = meta.dim
        let fCount = meta.faces.count
        let pCount = includeCentroids ? meta.people.count : 0
        guard dim > 0, (fCount + pCount) > 0 else { return [] }

        var uids: [UInt64] = []
        uids.reserveCapacity(fCount + pCount)
        for (r, f) in meta.faces.enumerated() {
            uids.append(f.vecUid(row: r))
        }
        if includeCentroids {
            for p in meta.people {
                uids.append(Self.centroidUid(forPersonId: p.id))
            }
        }
        let fetched = vecIndex.getVectorsBatch(uids: uids)
        var out = [Float](repeating: 0, count: (fCount + pCount) * dim)
        for (r, f) in meta.faces.enumerated() {
            if let v = fetched[f.vecUid(row: r)], v.count == dim {
                let dst = r * dim
                for k in 0..<dim { out[dst + k] = v[k] }
            }
        }
        if includeCentroids {
            for (pi, p) in meta.people.enumerated() {
                if let v = fetched[Self.centroidUid(forPersonId: p.id)], v.count == dim {
                    let dst = (fCount + pi) * dim
                    for k in 0..<dim { out[dst + k] = v[k] }
                }
            }
        }
        return out
    }

    /// Batch-upserts all face vectors and person centroid vectors from `matrix` into partitioned `vecIndex`.
    nonisolated private static func upsertFullMatrixToVecIndex(
        meta: FaceIndexMeta,
        matrix: [Float],
        vecIndex: TroveVecIndexHandle,
        compact: Bool = true
    ) {
        let dim = meta.dim
        guard dim > 0 else { return }
        let chunkSize = 2048

        let fCount = meta.faces.count
        var offset = 0
        while offset < fCount {
            let end = min(fCount, offset + chunkSize)
            var uids: [UInt64] = []
            var flat: [Float] = []
            uids.reserveCapacity(end - offset)
            flat.reserveCapacity((end - offset) * dim)
            for r in offset..<end {
                let s = r * dim
                guard s + dim <= matrix.count else { continue }
                uids.append(meta.faces[r].vecUid(row: r))
                flat.append(contentsOf: matrix[s..<(s + dim)])
            }
            if !uids.isEmpty {
                _ = vecIndex.upsertBatch(itemUids: uids, vectorsFlat: flat)
            }
            offset = end
        }

        let pCount = meta.people.count
        if pCount > 0 {
            var pOffset = 0
            while pOffset < pCount {
                let end = min(pCount, pOffset + chunkSize)
                var uids: [UInt64] = []
                var flat: [Float] = []
                uids.reserveCapacity(end - pOffset)
                flat.reserveCapacity((end - pOffset) * dim)
                for pi in pOffset..<end {
                    let p = meta.people[pi]
                    let s = p.row * dim
                    guard s >= 0, s + dim <= matrix.count else { continue }
                    uids.append(Self.centroidUid(forPersonId: p.id))
                    flat.append(contentsOf: matrix[s..<(s + dim)])
                }
                if !uids.isEmpty {
                    _ = vecIndex.upsertBatch(itemUids: uids, vectorsFlat: flat)
                }
                pOffset = end
            }
        }

        if compact {
            _ = vecIndex.compact()
        }
    }

    func invalidateRuntime() {
        runtime.reset()
    }

    func isModelMismatch(activePackId: String) -> Bool {
        let hasScannedData = scannedItemsCount > 0 || totalFaces > 0
        return hasScannedData && !activeModelId.isEmpty && activeModelId != activePackId
    }

    func loadForLibrary(_ libraryURL: URL?, appState: AppState? = nil) {
        flushPendingIncrementalPersistence(sync: false)
        resetIncrementalTracking()
        scanTask?.cancel()
        scanTask = nil
        mergeSuggestionTask?.cancel()
        mergeSuggestionTask = nil
        isScanning = false
        TroveBackgroundScheduler.shared.finishTask(id: "ai.face.scan")

        guard let libraryURL else {
            lock.withLock {
                cacheGeneration &+= 1
                cacheDir = nil
                libraryPath = ""
                meta = nil
                faceVecIndex?.close()
                faceVecIndex = nil
                embsMatrix = []
            }
            people = []
            totalFaces = 0
            ignoredFacesCount = 0
            imagesWithFace = 0
            scannedItemsCount = 0
            lastScannedAt = nil
            mergeSuggestions = []
            isLoaded = false
            isRustFaceVecIndexActive = false
            return
        }

        let primaryDir = Self.cacheDirectory(for: libraryURL)
        let loadGen: UInt64 = lock.withLock {
            cacheGeneration &+= 1
            cacheDir = primaryDir
            libraryPath = libraryURL.path
            return cacheGeneration
        }

        Task { @MainActor [weak self, weak appState] in
            let resolved = await Task.detached(priority: .userInitiated) {
                Self.loadOrMigrateV2FromDisk(dir: primaryDir)
            }.value
            guard let self else { return }
            let isStillCurrent = self.lock.withLock { self.cacheDir == primaryDir && self.cacheGeneration == loadGen }
            guard isStillCurrent else { return }

            if let resolved {
                self.lock.withLock {
                    self.meta = resolved.meta
                    self.faceVecIndex = resolved.vecIndex
                    self.embsMatrix = resolved.matrix
                }
                self.isRustFaceVecIndexActive = (resolved.vecIndex != nil)
                self.publishMeta(resolved.meta, appState: appState)
            } else {
                self.lock.withLock {
                    self.meta = nil
                    self.faceVecIndex = nil
                    self.embsMatrix = []
                }
                self.people = []
                self.totalFaces = 0
                self.ignoredFacesCount = 0
                self.imagesWithFace = 0
                self.scannedItemsCount = 0
                self.lastScannedAt = nil
                self.mergeSuggestions = []
                self.isLoaded = true
                self.isRustFaceVecIndexActive = false
            }
        }
    }

    // MARK: - Queries for UI

    func person(matchingDisplayLabel label: String) -> FacePersonRecord? {
        if let exact = people.first(where: { $0.displayLabel == label }) {
            return exact
        }
        return people.first(where: {
            $0.displayLabel.caseInsensitiveCompare(label) == .orderedSame
                || (!$0.name.isEmpty && $0.name.caseInsensitiveCompare(label) == .orderedSame)
        })
    }

    func coverImagePath(for personId: String) -> String? {
        guard let dir = lock.withLock({ cacheDir }) else { return nil }
        for ext in ["jpg", "webp", "png"] {
            let p = dir.appendingPathComponent("crops/\(personId).\(ext)").path
            if FileManager.default.fileExists(atPath: p) {
                return p
            }
        }
        return nil
    }

    /// Vault-safe person cover path: if the person's cover face belongs to a locked Private Vault asset,
    /// NEVER returns `crops/<personId>.jpg`; instead selects the highest-quality non-hidden face crop (or `nil`).
    func safeCoverImagePath(for personId: String, excludingHiddenItem isHidden: (String) -> Bool) -> String? {
        let snapshot: (coverItemId: String?, fallbackRow: Int?, dir: URL?) = lock.withLock {
            guard let m = meta, let p = m.people.first(where: { $0.id == personId }) else {
                return (nil, nil, cacheDir)
            }
            let coverItem: String? = (p.cover >= 0 && p.cover < m.faces.count) ? m.faces[p.cover].i : nil
            if let coverItem, !isHidden(coverItem) {
                return (coverItem, nil, cacheDir)
            }
            var bestRow: Int? = nil
            var bestQ: Float = -1
            for (r, f) in m.faces.enumerated() where f.p == personId && !(f.ignored ?? false) {
                guard !isHidden(f.i) else { continue }
                if f.q > bestQ {
                    bestQ = f.q
                    bestRow = r
                }
            }
            return (coverItem, bestRow, cacheDir)
        }
        if let coverItem = snapshot.coverItemId, !isHidden(coverItem) {
            return coverImagePath(for: personId)
        }
        if let row = snapshot.fallbackRow {
            return resolveCachedCropPath(row: row, dir: snapshot.dir)
        }
        return nil
    }

    /// Returns a vault-filtered copy of `people` where faces belonging to locked Private Vault items are excluded.
    /// People whose faces are ALL inside locked vault folders are omitted completely, and remaining people
    /// have their face counts (`n`) and cover row adjusted so locked vault crops are never leaked.
    func visiblePeople(excludingHiddenItem isHidden: (String) -> Bool) -> [FacePersonRecord] {
        let mOpt = lock.withLock { meta }
        guard let m = mOpt else { return people }
        var visibleRowsByPid: [String: [(row: Int, quality: Float)]] = [:]
        for (r, f) in m.faces.enumerated() where !(f.ignored ?? false) && !f.p.isEmpty {
            guard !isHidden(f.i) else { continue }
            visibleRowsByPid[f.p, default: []].append((r, f.q))
        }
        var out: [FacePersonRecord] = []
        out.reserveCapacity(people.count)
        for var p in people {
            guard let rows = visibleRowsByPid[p.id], !rows.isEmpty else { continue }
            p.n = rows.count
            if p.cover >= 0 && p.cover < m.faces.count && isHidden(m.faces[p.cover].i) {
                if let best = rows.max(by: { $0.quality < $1.quality }) {
                    p.cover = best.row
                }
            }
            out.append(p)
        }
        return out
    }

    func itemIds(forPersonId pid: String) -> [String] {
        lock.withLock {
            guard let m = meta else { return [] }
            return m.assign.compactMap { $0.value.contains(pid) ? $0.key : nil }
        }
    }

    private func resolveCachedCropPath(row: Int, dir: URL?) -> String? {
        guard let dir else { return nil }
        let cp = dir.appendingPathComponent("face_crops/\(row).jpg").path
        if let cached = lock.withLock({ cachedCropExistsByRow[row] }) {
            return cached ? cp : nil
        }
        let exists = FileManager.default.fileExists(atPath: cp)
        lock.withLock {
            cachedCropExistsByRow[row] = exists
        }
        return exists ? cp : nil
    }

    func itemFaces(itemId: String, isHiddenInVault: Bool = false) -> [FaceOverlayInfo] {
        guard !isHiddenInVault else { return [] }
        let snapshot: (rows: [(Int, FaceRecord, FacePersonRecord?)], dir: URL?) = lock.withLock {
            guard let m = meta, let rec = m.items[itemId] else { return ([], nil) }
            if cachedPeopleById.isEmpty && !m.people.isEmpty {
                cachedPeopleById = Dictionary(uniqueKeysWithValues: m.people.map { ($0.id, $0) })
            }
            let items: [(Int, FaceRecord, FacePersonRecord?)] = rec.r.compactMap { r in
                guard r >= 0 && r < m.faces.count else { return nil }
                let f = m.faces[r]
                return (r, f, cachedPeopleById[f.p])
            }
            return (items, cacheDir)
        }
        return snapshot.rows.map { (r, f, p) in
            let rect: CGRect
            if let bn = f.bn, bn.count == 4 {
                rect = CGRect(x: CGFloat(bn[0]), y: CGFloat(bn[1]), width: CGFloat(bn[2]), height: CGFloat(bn[3]))
            } else {
                rect = CGRect(x: 0.3, y: 0.25, width: 0.4, height: 0.4)
            }
            let crop = resolveCachedCropPath(row: r, dir: snapshot.dir)
            return FaceOverlayInfo(
                row: r,
                itemId: f.i,
                normRect: rect,
                personId: f.p,
                personLabel: p?.displayLabel ?? "未命名",
                isNamed: p?.isNamed ?? false,
                quality: f.q,
                ignored: f.ignored ?? false,
                pinned: f.pinned ?? false,
                cropPath: crop
            )
        }
    }

    func faces(
        forPersonId pid: String,
        sortMode: PersonFacesSortMode = .quality,
        excludingHiddenItem isHidden: ((String) -> Bool)? = nil
    ) -> [FaceOverlayInfo] {
        let snapshot: (rows: [(Int, FaceRecord)], person: FacePersonRecord?, sims: [Int: Float], dir: URL?) = lock.withLock {
            guard let m = meta else { return ([], nil, [:], nil) }
            let p = m.people.first { $0.id == pid }
            var matched: [(Int, FaceRecord)] = []
            for (r, f) in m.faces.enumerated() where f.p == pid && !(f.ignored ?? false) {
                matched.append((r, f))
            }
            let sims: [Int: Float]
            if let vh = faceVecIndex {
                sims = FaceClustering.centroidSimilarities(forPersonId: pid, meta: m, vecIndex: vh)
            } else {
                sims = FaceClustering.centroidSimilarities(forPersonId: pid, meta: m, embs: embsMatrix)
            }
            return (matched, p, sims, cacheDir)
        }
        let fm = FileManager.default
        let visibleRows: [(Int, FaceRecord)] = {
            guard let isHidden else { return snapshot.rows }
            return snapshot.rows.filter { !isHidden($0.1.i) }
        }()
        var out: [FaceOverlayInfo] = visibleRows.map { (r, f) in
            let rect: CGRect
            if let bn = f.bn, bn.count == 4 {
                rect = CGRect(x: CGFloat(bn[0]), y: CGFloat(bn[1]), width: CGFloat(bn[2]), height: CGFloat(bn[3]))
            } else {
                rect = CGRect(x: 0.3, y: 0.25, width: 0.4, height: 0.4)
            }
            let crop = snapshot.dir.flatMap { d -> String? in
                let cp = d.appendingPathComponent("face_crops/\(r).jpg").path
                return fm.fileExists(atPath: cp) ? cp : nil
            }
            return FaceOverlayInfo(
                row: r,
                itemId: f.i,
                normRect: rect,
                personId: pid,
                personLabel: snapshot.person?.displayLabel ?? pid,
                isNamed: snapshot.person?.isNamed ?? false,
                quality: f.q,
                ignored: false,
                pinned: f.pinned ?? false,
                cropPath: crop,
                centroidSimilarity: snapshot.sims[r]
            )
        }
        switch sortMode {
        case .quality:
            out.sort { $0.quality > $1.quality }
        case .outlier:
            out.sort { a, b in
                let sa = a.centroidSimilarity ?? 1.0
                let sb = b.centroidSimilarity ?? 1.0
                if abs(sa - sb) > 1e-4 { return sa < sb }
                return a.quality < b.quality
            }
        }
        return out
    }

    /// Returns all faces previously marked as ignored (misdetections), enabling full trash recovery.
    func ignoredFaces(excludingHiddenItem isHidden: ((String) -> Bool)? = nil) -> [FaceOverlayInfo] {
        let snapshot: (rows: [(Int, FaceRecord)], dir: URL?) = lock.withLock {
            guard let m = meta else { return ([], nil) }
            var list: [(Int, FaceRecord)] = []
            for (r, f) in m.faces.enumerated() where f.ignored ?? false {
                list.append((r, f))
            }
            return (list, cacheDir)
        }
        let fm = FileManager.default
        let visibleRows: [(Int, FaceRecord)] = {
            guard let isHidden else { return snapshot.rows }
            return snapshot.rows.filter { !isHidden($0.1.i) }
        }()
        var out: [FaceOverlayInfo] = visibleRows.map { (r, f) in
            let rect: CGRect
            if let bn = f.bn, bn.count == 4 {
                rect = CGRect(x: CGFloat(bn[0]), y: CGFloat(bn[1]), width: CGFloat(bn[2]), height: CGFloat(bn[3]))
            } else {
                rect = CGRect(x: 0.3, y: 0.25, width: 0.4, height: 0.4)
            }
            let crop = snapshot.dir.flatMap { d -> String? in
                let cp = d.appendingPathComponent("face_crops/\(r).jpg").path
                return fm.fileExists(atPath: cp) ? cp : nil
            }
            return FaceOverlayInfo(
                row: r,
                itemId: f.i,
                normRect: rect,
                personId: "",
                personLabel: "已忽略",
                isNamed: false,
                quality: f.q,
                ignored: true,
                pinned: false,
                cropPath: crop
            )
        }
        out.sort { $0.quality > $1.quality }
        return out
    }

    // MARK: - Resumable 500-Item / 30s Checkpointed Face Scan (with RAW Support & Thermal Governance)

    func scanLibrary(appState: AppState, forceRescan: Bool = false, limit: Int = 0) {
        guard !isScanning, let lib = appState.libHandle, let dir = lock.withLock({ cacheDir }) else { return }
        let packSpec = appState.aiModels.activeFaceSpec
        guard AIModelManager.isPackReady(packSpec.id) else {
            appState.showToast("请先在智能中心安装人物识别模型")
            appState.openAIStudio(tab: .models)
            return
        }

        let (libPathSnap, prevMeta, prevEmbs, prevVecIndex, capturedGen) = lock.withLock {
            let oldVec = forceRescan ? nil : faceVecIndex
            if forceRescan {
                faceVecIndex?.close()
                faceVecIndex = nil
            }
            return (libraryPath, meta, embsMatrix, oldVec, cacheGeneration)
        }
        resetIncrementalTracking()
        let restrictedAIFolders = appState.restrictedAIFolderIds()
        let th = clusterThreshold
        let minQ = minQuality
        let minW: Float = 32.0

        isScanning = true
        scanProgress = 0
        scannedCount = 0
        totalCandidates = 0

        let taskId = "ai.face.scan"
        let scheduler = TroveBackgroundScheduler.shared
        scheduler.registerTask(
            id: taskId,
            kind: .faceScan,
            title: "人物检测与聚类",
            detail: "正在扫描图片与 RAW 素材…",
            total: 0
        ) { [weak self] in
            self?.cancelScan()
        }

        let rt = self.runtime
        let onTotals: @MainActor @Sendable (Int, Int, Double) -> Void = { [weak self] total, done, prog in
            guard let self, self.lock.withLock({ self.cacheDir == dir }) else { return }
            self.totalCandidates = total
            self.scannedCount = done
            self.scanProgress = prog
            TroveBackgroundScheduler.shared.updateTask(
                id: taskId,
                detail: "\(done) / \(total) 项",
                processed: done,
                total: total,
                progress: prog
            )
        }
        let onProgress: @MainActor @Sendable (Int, Double) -> Void = { [weak self] count, prog in
            guard let self, self.lock.withLock({ self.cacheDir == dir }) else { return }
            self.scannedCount = count
            self.scanProgress = prog
            TroveBackgroundScheduler.shared.updateTask(
                id: taskId,
                detail: "\(count) / \(self.totalCandidates) 项",
                processed: count,
                total: self.totalCandidates,
                progress: prog
            )
        }

        struct ScanResult: Sendable {
            let meta: FaceIndexMeta
            let matrix: [Float]
            let vecIndex: TroveVecIndexHandle?
            let elapsed: Double
            let skippedPrivacyCount: Int
            let newlyScanned: Int
            let cancelled: Bool
            let embedError: String?
        }

        scanTask = Task { @MainActor [weak self, weak appState] in
            defer {
                TroveBackgroundScheduler.shared.finishTask(id: taskId)
            }
            let worker = Task.detached(priority: .utility) { () -> ScanResult? in
                let t0 = CFAbsoluteTimeGetCurrent()

                struct ScanJob: Sendable {
                    let id: String
                    let path: String
                    let size: Int64
                    let mtime: Int64
                }

                let imageExts = Self.supportedFaceExts
                let rawExts = Self.rawImageExts
                let totalItems = lib.itemCount
                var jobs: [ScanJob] = []
                var skippedPrivacyCount = 0
                jobs.reserveCapacity(limit > 0 ? min(limit, totalItems) : totalItems)
                for i in 0..<totalItems {
                    if Task.isCancelled { return nil }
                    if limit > 0 && jobs.count >= limit { break }
                    let idx = UInt32(i)
                    guard let brief = lib.itemBrief(itemIdx: idx), brief.isDeleted != true else { continue }
                    let extLower = AICoreMLSupport.normalizedExtension(brief.ext)
                    guard imageExts.contains(extLower) else { continue }
                    guard AppState.isAIIndexingAllowed(brief: brief, restrictedAIFolderIds: restrictedAIFolders) else {
                        skippedPrivacyCount += 1
                        continue
                    }
                    // For RAW formats, prefer thumbnail first (fast embedded JPEG preview), else original via ImageIO.
                    // Download-storm Gate 6: skip SF_DATALESS cloud-only files in background face scan.
                    let path: String? = rawExts.contains(extLower)
                        ? AICoreMLSupport.preferredLocalAssetPath(primary: lib.thumbPath(itemIdx: idx), fallback: lib.originalPath(itemIdx: idx))
                        : AICoreMLSupport.preferredLocalAssetPath(primary: lib.originalPath(itemIdx: idx), fallback: lib.thumbPath(itemIdx: idx))
                    guard let path else { continue }
                    let mtime = lib.itemMediaInfo(itemIdx: idx)?.mtimeNs ?? (brief.mtime ?? 0)
                    jobs.append(ScanJob(id: brief.id, path: path, size: brief.size ?? 0, mtime: mtime))
                }

                let vecDir = Self.vecDirectory(for: dir)
                let sameModelAndDim = !forceRescan
                    && prevMeta != nil
                    && prevMeta?.modelId == packSpec.id
                    && prevMeta?.dim == packSpec.dim

                let activeVec: TroveVecIndexHandle?
                if forceRescan || (prevMeta != nil && !sameModelAndDim) {
                    try? FileManager.default.removeItem(at: vecDir)
                    try? FileManager.default.removeItem(at: dir.appendingPathComponent("embs.bin"))
                    _ = TrovePaths.ensureDirectory(vecDir)
                    activeVec = TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(packSpec.dim))
                } else if let prevVecIndex, (prevVecIndex.stats()?.dim ?? 0) == packSpec.dim {
                    activeVec = prevVecIndex
                } else {
                    _ = TrovePaths.ensureDirectory(vecDir)
                    activeVec = TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(packSpec.dim))
                }

                // Materialize reusable face vectors transiently from Rust VecIndex (or legacy prevEmbs)
                let prevEmbsForReuse: [Float]
                if sameModelAndDim, let pm = prevMeta {
                    if !prevEmbs.isEmpty {
                        prevEmbsForReuse = prevEmbs
                    } else if let vh = activeVec, (vh.stats()?.aliveCount ?? 0) > 0 {
                        prevEmbsForReuse = Self.materializeMatrixFromVecIndex(meta: pm, vecIndex: vh, includeCentroids: true)
                    } else {
                        prevEmbsForReuse = []
                    }
                } else {
                    prevEmbsForReuse = []
                }

                let canReuse = sameModelAndDim && !prevEmbsForReuse.isEmpty

                let cropsDir = TrovePaths.ensureDirectory(dir.appendingPathComponent("crops", isDirectory: true))
                let faceCropsDir = TrovePaths.ensureDirectory(dir.appendingPathComponent("face_crops", isDirectory: true))

                var allFaces: [FaceRecord] = []
                var allFaceEmbs: [Float] = []
                var itemMap: [String: FaceItemRecord] = [:]
                var pendingThumbJPEGs: [Int: Data] = [:]
                var todo: [ScanJob] = []

                let fm = FileManager.default
                let prevFaceCount = prevMeta?.faces.count ?? 0
                for j in jobs {
                    if canReuse,
                       let pm = prevMeta,
                       let irec = pm.items[j.id],
                       irec.s == j.size,
                       irec.m == j.mtime,
                       irec.r.allSatisfy({ $0 >= 0 && $0 < prevFaceCount && ($0 + 1) * packSpec.dim <= prevEmbsForReuse.count })
                    {
                        var newRows: [Int] = []
                        for oldRow in irec.r {
                            let newRow = allFaces.count
                            var f = pm.faces[oldRow]
                            if f.fid == nil || f.fid?.isEmpty == true {
                                f.fid = f.resolvedFaceId(row: oldRow)
                            }
                            f.cover = nil
                            allFaces.append(f)
                            let s = oldRow * packSpec.dim
                            allFaceEmbs.append(contentsOf: prevEmbsForReuse[s..<(s + packSpec.dim)])
                            let oldCrop = faceCropsDir.appendingPathComponent("\(oldRow).jpg")
                            if oldRow != newRow, fm.fileExists(atPath: oldCrop.path),
                               let d = try? Data(contentsOf: oldCrop)
                            {
                                pendingThumbJPEGs[newRow] = d
                            }
                            newRows.append(newRow)
                        }
                        itemMap[j.id] = FaceItemRecord(m: j.mtime, s: j.size, r: newRows)
                    } else {
                        todo.append(j)
                    }
                }

                for (r, data) in pendingThumbJPEGs {
                    try? data.write(to: faceCropsDir.appendingPathComponent("\(r).jpg"), options: .atomic)
                }
                pendingThumbJPEGs.removeAll()

                var done = jobs.count - todo.count
                let total = jobs.count
                await onTotals(total, done, total > 0 ? Double(done) / Double(total) : 1.0)

                var pendingWalUids: [UInt64] = []
                var pendingWalVecs: [Float] = []
                pendingWalUids.reserveCapacity(128)
                pendingWalVecs.reserveCapacity(128 * packSpec.dim)

                func flushFaceWalBatch() {
                    guard let activeVec, !pendingWalUids.isEmpty else { return }
                    _ = activeVec.upsertBatch(itemUids: pendingWalUids, vectorsFlat: pendingWalVecs)
                    pendingWalUids.removeAll(keepingCapacity: true)
                    pendingWalVecs.removeAll(keepingCapacity: true)
                }

                func persistCheckpointSync() {
                    flushFaceWalBatch()
                    let partialPeople = prevMeta?.people ?? []
                    let checkpointMeta = FaceIndexMeta(
                        v: 2,
                        library: libPathSnap,
                        modelId: packSpec.id,
                        dim: packSpec.dim,
                        clusterThreshold: th,
                        minQuality: minQ,
                        minWidth: minW,
                        items: itemMap,
                        faces: allFaces,
                        people: partialPeople,
                        assign: FaceClustering.buildAssignMap(items: itemMap, faces: allFaces),
                        dismissedMerges: prevMeta?.dismissedMerges,
                        updatedAt: Date().timeIntervalSince1970
                    )
                    do {
                        if activeVec != nil {
                            try Self.writeMetaOnlyToDisk(dir: dir, meta: checkpointMeta)
                        } else {
                            try Self.writeFullToDisk(dir: dir, meta: checkpointMeta, matrix: allFaceEmbs)
                        }
                    } catch {
                        fputs("[FaceRecognitionEngine] checkpoint write failed: \(error.localizedDescription)\n", stderr)
                    }
                }

                var firstEmbedError: String? = nil
                var newlyScanned = 0
                var lastCheckpointCount = 0
                var lastCheckpointTime = t0

                await scheduler.runAdaptiveBatch(
                    items: todo,
                    baseConcurrency: 2,
                    kind: .faceScan,
                    work: { job -> FaceDetectionAligner.DetectOutcome in
                        FaceDetectionAligner.detectAlignAndEmbedSync(
                            itemId: job.id,
                            imagePath: job.path,
                            minQuality: minQ,
                            minWidth: minW,
                            runtime: rt,
                            spec: packSpec
                        )
                    },
                    onResult: { job, outcome in
                        if firstEmbedError == nil, let err = outcome.embedError {
                            firstEmbedError = err
                        }
                        var rows: [Int] = []
                        for (rawFace, emb, jpegData) in outcome.faces {
                            let r = allFaces.count
                            var fRec = rawFace
                            if fRec.fid == nil || fRec.fid?.isEmpty == true {
                                fRec.fid = Self.makeStableFaceId(itemId: job.id)
                            }
                            allFaces.append(fRec)
                            allFaceEmbs.append(contentsOf: emb)
                            if activeVec != nil && emb.count == packSpec.dim {
                                pendingWalUids.append(fRec.vecUid(row: r))
                                pendingWalVecs.append(contentsOf: emb)
                                if pendingWalUids.count >= 128 {
                                    flushFaceWalBatch()
                                }
                            }
                            rows.append(r)
                            if let jpegData {
                                try? jpegData.write(to: faceCropsDir.appendingPathComponent("\(r).jpg"), options: .atomic)
                            }
                        }
                        itemMap[job.id] = FaceItemRecord(m: job.mtime, s: job.size, r: rows)
                        done += 1
                        newlyScanned += 1

                        // Checkpoint every 500 newly scanned images OR every 30s so cancel/crash never loses work.
                        let now = CFAbsoluteTimeGetCurrent()
                        if newlyScanned - lastCheckpointCount >= 500
                            || (newlyScanned > lastCheckpointCount && now - lastCheckpointTime >= 30.0)
                        {
                            lastCheckpointCount = newlyScanned
                            lastCheckpointTime = now
                            persistCheckpointSync()
                        }

                        if done % 10 == 0 || done == total {
                            await onProgress(done, total > 0 ? Double(done) / Double(total) : 1.0)
                        }
                    }
                )

                flushFaceWalBatch()
                let wasCancelled = Task.isCancelled
                // On cancellation, still cluster & save all checkpointed progress so nothing is wasted!
                if wasCancelled && newlyScanned == 0 && prevMeta != nil {
                    return nil
                }

                let clustered = FaceClustering.clusterAndBuildMeta(
                    libraryPath: libPathSnap,
                    modelId: packSpec.id,
                    dim: packSpec.dim,
                    threshold: th,
                    minQuality: minQ,
                    minWidth: minW,
                    items: itemMap,
                    faces: allFaces,
                    faceEmbs: allFaceEmbs,
                    prevMeta: prevMeta,
                    prevEmbs: prevEmbsForReuse,
                    cropsDir: cropsDir,
                    faceCropsDir: faceCropsDir
                )

                Self.cleanupOrphanFaceCrops(in: faceCropsDir, validFaceCount: clustered.meta.faces.count)
                Self.cleanupOrphanPersonCrops(in: cropsDir, validPersonIds: Set(clustered.meta.people.map(\.id)))

                let stillValidToPersist = await MainActor.run { [weak self] () -> Bool in
                    guard let self else { return false }
                    return self.lock.withLock { self.cacheDir == dir && self.cacheGeneration == capturedGen }
                }
                if stillValidToPersist {
                    do {
                        if let activeVec {
                            // Remove stale face/centroid UIDs from previous scan before upserting final state.
                            if let pm = prevMeta {
                                let newFaceUids = Set(clustered.meta.faces.enumerated().map { $0.element.vecUid(row: $0.offset) })
                                let newCentUids = Set(clustered.meta.people.map { Self.centroidUid(forPersonId: $0.id) })
                                var staleUids: [UInt64] = []
                                for (r, f) in pm.faces.enumerated() {
                                    let u = f.vecUid(row: r)
                                    if !newFaceUids.contains(u) { staleUids.append(u) }
                                }
                                for p in pm.people {
                                    let u = Self.centroidUid(forPersonId: p.id)
                                    if !newCentUids.contains(u) { staleUids.append(u) }
                                }
                                if !staleUids.isEmpty {
                                    _ = activeVec.removeBatch(itemUids: staleUids)
                                }
                            }
                            Self.upsertFullMatrixToVecIndex(
                                meta: clustered.meta,
                                matrix: clustered.matrix,
                                vecIndex: activeVec,
                                compact: true
                            )
                            try Self.writeMetaOnlyToDisk(dir: dir, meta: clustered.meta)
                            try? FileManager.default.removeItem(at: dir.appendingPathComponent("embs.bin"))
                        } else {
                            try Self.writeFullToDisk(dir: dir, meta: clustered.meta, matrix: clustered.matrix)
                        }
                    } catch {
                        fputs("[FaceRecognitionEngine] scan write failed: \(error.localizedDescription)\n", stderr)
                    }
                }
                let dt = CFAbsoluteTimeGetCurrent() - t0
                return ScanResult(
                    meta: clustered.meta,
                    matrix: activeVec != nil ? [] : clustered.matrix,
                    vecIndex: activeVec,
                    elapsed: dt,
                    skippedPrivacyCount: skippedPrivacyCount,
                    newlyScanned: newlyScanned,
                    cancelled: wasCancelled,
                    embedError: firstEmbedError
                )
            }
            let result = await withTaskCancellationHandler {
                await worker.value
            } onCancel: {
                worker.cancel()
            }

            guard let self else { return }
            guard let res = result else {
                self.isScanning = false
                appState?.showToast("已暂停人物扫描")
                return
            }
            let stillCurrent: Bool = self.lock.withLock {
                guard self.cacheDir == dir && self.cacheGeneration == capturedGen else { return false }
                self.meta = res.meta
                self.faceVecIndex = res.vecIndex
                self.embsMatrix = res.matrix
                return true
            }
            guard stillCurrent else { return }

            self.isRustFaceVecIndexActive = (res.vecIndex != nil)
            self.isScanning = false
            self.scanProgress = res.cancelled
                ? (self.totalCandidates > 0 ? Double(self.scannedCount) / Double(self.totalCandidates) : 0.0)
                : 1.0
            self.publishMeta(res.meta, appState: appState)
            let privacySuffix = res.skippedPrivacyCount > 0
                ? "（已按隐私规则跳过 \(res.skippedPrivacyCount) 项）"
                : ""
            if res.cancelled {
                appState?.showToast("已暂停人物扫描（已保存 \(res.meta.items.count) 项进度与 \(res.meta.people.count) 位人物，下次自动续扫）\(privacySuffix)")
            } else if res.meta.faces.isEmpty, let err = res.embedError {
                appState?.showToast("人脸识别模型推理失败：\(err)\(privacySuffix)")
            } else if res.meta.items.isEmpty && res.skippedPrivacyCount > 0 {
                appState?.showToast("已按隐私规则跳过全部 \(res.skippedPrivacyCount) 项素材，未执行人脸扫描")
            } else {
                appState?.showToast(
                    String(
                        format: "人脸聚类完成：%d 张人脸 · %d 位人物 (%.1fs)%@",
                        res.meta.faces.count,
                        res.meta.people.count,
                        res.elapsed,
                        privacySuffix
                    )
                )
            }
        }
    }

    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
    }

    /// Silently scans and incrementally integrates a single asset into the face index when the
    /// active face model pack is already installed. Never prompts downloads or toasts (Anti-Goal #4).
    ///
    /// Scaling design:
    /// - For newly imported photos with faces, matches detected embeddings incrementally against
    ///   existing person centroids in O(P * dim) without reclustering the entire library.
    /// - Coalesces `embs.bin` + `index.json` disk writes across rapid import bursts via debounced
    ///   batching, and only triggers a throttled full recluster once `>= 24` unmatched new faces accumulate.
    func indexSingleItemSilently(itemIdx: UInt32, appState: AppState) async -> Bool {
        guard !isScanning,
              let lib = appState.libHandle,
              let dir = lock.withLock({ cacheDir })
        else { return false }

        let packSpec = appState.aiModels.activeFaceSpec
        guard AIModelManager.isPackReady(packSpec.id) else { return false }
        guard appState.isAIIndexingAllowed(itemIdx: itemIdx),
              let brief = lib.itemBrief(itemIdx: itemIdx),
              brief.isDeleted != true,
              !brief.id.isEmpty,
              Self.isFaceSupportedExtension(brief.ext)
        else { return false }

        let extLower = AICoreMLSupport.normalizedExtension(brief.ext)
        let path: String? = Self.rawImageExts.contains(extLower)
            ? AICoreMLSupport.preferredLocalAssetPath(primary: lib.thumbPath(itemIdx: itemIdx), fallback: lib.originalPath(itemIdx: itemIdx))
            : AICoreMLSupport.preferredLocalAssetPath(primary: lib.originalPath(itemIdx: itemIdx), fallback: lib.thumbPath(itemIdx: itemIdx))
        guard let path else { return false }

        let size = brief.size ?? 0
        let mtime = lib.itemMediaInfo(itemIdx: itemIdx)?.mtimeNs ?? (brief.mtime ?? 0)
        let (libPathSnap, initialMeta) = lock.withLock { (libraryPath, meta) }

        if let pm = initialMeta {
            if pm.modelId != packSpec.id || pm.dim != packSpec.dim {
                return false
            }
            if let existing = pm.items[brief.id], existing.s == size, existing.m == mtime {
                return false
            }
        }

        let th = clusterThreshold
        let minQ = minQuality
        let minW: Float = 32.0
        let rt = self.runtime
        let itemId = brief.id

        // Step 1: Run face detection + embedding purely off-main without copying the library embedding matrix.
        let detectWorker = Task.detached(priority: .background) { () -> FaceDetectionAligner.DetectOutcome? in
            if Task.isCancelled { return nil }
            let outcome = FaceDetectionAligner.detectAlignAndEmbedSync(
                itemId: itemId,
                imagePath: path,
                minQuality: minQ,
                minWidth: minW,
                runtime: rt,
                spec: packSpec
            )
            return Task.isCancelled ? nil : outcome
        }

        let outcome = await withTaskCancellationHandler {
            await detectWorker.value
        } onCancel: {
            detectWorker.cancel()
        }

        guard !Task.isCancelled,
              let outcome,
              !isScanning,
              appState.libHandle === lib,
              appState.isAIIndexingAllowed(itemIdx: itemIdx)
        else { return false }

        let dim = packSpec.dim
        let cropsDir = dir.appendingPathComponent("crops", isDirectory: true)
        let faceCropsDir = dir.appendingPathComponent("face_crops", isDirectory: true)

        // Step 2: Re-read latest in-memory state under lock so concurrent user curation is never overwritten.
        let latestState: (meta: FaceIndexMeta?, embs: [Float], vecIndex: TroveVecIndexHandle?)? = lock.withLock {
            guard self.cacheDir == dir else { return nil }
            if let cur = self.meta {
                if cur.modelId != packSpec.id || cur.dim != dim {
                    return nil
                }
                if let existing = cur.items[itemId], existing.s == size, existing.m == mtime {
                    return nil
                }
            }
            return (self.meta, self.embsMatrix, self.faceVecIndex)
        }
        guard let latest = latestState else { return false }

        let prevMeta = latest.meta
        let prevEmbs = latest.embs
        let oldRows = prevMeta?.items[itemId]?.r ?? []

        // Fast path A: 0 faces detected and item previously had no faces -> record stamp only (no embs rewrite).
        if outcome.faces.isEmpty && oldRows.isEmpty {
            let updatedMeta: FaceIndexMeta? = lock.withLock {
                guard self.cacheDir == dir else { return nil }
                var nextMeta = self.meta ?? FaceIndexMeta(
                    v: 2,
                    library: libPathSnap,
                    modelId: packSpec.id,
                    dim: dim,
                    clusterThreshold: th,
                    minQuality: minQ,
                    minWidth: minW,
                    items: [:],
                    faces: [],
                    people: [],
                    assign: [:],
                    dismissedMerges: nil,
                    updatedAt: Date().timeIntervalSince1970
                )
                nextMeta.items[itemId] = FaceItemRecord(m: mtime, s: size, r: [])
                nextMeta.updatedAt = Date().timeIntervalSince1970
                self.meta = nextMeta
                return nextMeta
            }
            guard let updatedMeta else { return false }
            scheduleDebouncedIncrementalPersist(dir: dir, writeEmbeddings: false)
            publishMeta(updatedMeta, appState: appState)
            return true
        }

        // Fast path B: Incremental append + O(P) centroid match via Rust VecIndex (zero full-library matrix copy!).
        let validNewFaces: [(FaceRecord, [Float], Data?)] = outcome.faces.compactMap { (rawFace, emb, jpegData) in
            guard emb.count == dim else { return nil }
            var f = rawFace
            if f.fid == nil || f.fid?.isEmpty == true {
                f.fid = Self.makeStableFaceId(itemId: itemId)
            }
            return (f, AICoreMLSupport.l2Normalize(emb), jpegData)
        }

        var activeVec = latest.vecIndex
        if activeVec == nil && oldRows.isEmpty && (prevMeta == nil || prevMeta?.faces.isEmpty == true) {
            let vecDir = Self.vecDirectory(for: dir)
            activeVec = await Task.detached(priority: .utility) {
                _ = TrovePaths.ensureDirectory(vecDir)
                return TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(dim))
            }.value
        }

        if oldRows.isEmpty, !validNewFaces.isEmpty, let vh = activeVec {
            // Load ONLY active person centroids via Rust VecIndex (O(P) instead of O(F)).
            let activePeopleForMatch = (prevMeta?.people ?? []).filter { !($0.hidden ?? false) && $0.n > 0 }
            let centroidMap: [UInt64: [Float]] = await Task.detached(priority: .background) {
                guard !activePeopleForMatch.isEmpty else { return [:] }
                return vh.getVectorsBatch(uids: activePeopleForMatch.map { Self.centroidUid(forPersonId: $0.id) })
            }.value

            guard !Task.isCancelled, !isScanning, appState.libHandle === lib else { return false }

            struct VecIncrementalCommit: Sendable {
                let meta: FaceIndexMeta
                let newFaceUids: [UInt64]
                let newFaceFlat: [Float]
                let touchedPids: Set<String>
                let faceCrops: [(row: Int, data: Data)]
                let personCovers: [(pid: String, data: Data)]
                let unmatchedAdded: Int
            }

            let vecCommit: VecIncrementalCommit? = lock.withLock {
                guard self.cacheDir == dir else { return nil }
                if self.faceVecIndex == nil {
                    self.faceVecIndex = vh
                }
                var m = self.meta ?? FaceIndexMeta(
                    v: 2,
                    library: libPathSnap,
                    modelId: packSpec.id,
                    dim: dim,
                    clusterThreshold: th,
                    minQuality: minQ,
                    minWidth: minW,
                    items: [:],
                    faces: [],
                    people: [],
                    assign: [:],
                    dismissedMerges: nil,
                    updatedAt: Date().timeIntervalSince1970
                )
                var centroidsByPid: [String: [Float]] = [:]
                for p in m.people {
                    if let c = centroidMap[Self.centroidUid(forPersonId: p.id)], c.count == dim {
                        centroidsByPid[p.id] = c
                    }
                }
                var nextNum = (m.people.compactMap { p -> Int? in
                    p.id.hasPrefix("p") ? Int(p.id.dropFirst()) : nil
                }.max() ?? 0) + 1
                var nextSeq = (m.people.map(\.seq).max() ?? 0) + 1

                var addedRows: [Int] = []
                var assignedPids: [String] = []
                var newFaceUids: [UInt64] = []
                var newFaceFlat: [Float] = []
                var touchedPids = Set<String>()
                var faceCrops: [(row: Int, data: Data)] = []
                var personCovers: [(pid: String, data: Data)] = []
                var unmatchedAdded = 0

                for (rawFace, normEmb, jpegData) in validNewFaces {
                    var bestIdx: Int? = nil
                    var bestSim: Float = th
                    for (pIdx, person) in m.people.enumerated() where !(person.hidden ?? false) && person.n > 0 {
                        guard let cVec = centroidsByPid[person.id], cVec.count == dim else { continue }
                        var dot: Float = 0
                        vDSP_dotpr(normEmb, 1, cVec, 1, &dot, vDSP_Length(dim))
                        if dot >= bestSim {
                            bestSim = dot
                            bestIdx = pIdx
                        }
                    }

                    let newRow = m.faces.count
                    addedRows.append(newRow)
                    newFaceUids.append(rawFace.vecUid(row: newRow))
                    newFaceFlat.append(contentsOf: normEmb)
                    if let jpegData {
                        faceCrops.append((newRow, jpegData))
                    }

                    if let matchIdx = bestIdx {
                        let pid = m.people[matchIdx].id
                        var fRec = rawFace
                        fRec.p = pid
                        fRec.cover = nil
                        m.faces.append(fRec)
                        m.people[matchIdx].n += 1
                        touchedPids.insert(pid)
                        if !assignedPids.contains(pid) { assignedPids.append(pid) }
                    } else {
                        let newPid = "p\(nextNum)"
                        nextNum += 1
                        let seq = nextSeq
                        nextSeq += 1
                        var fRec = rawFace
                        fRec.p = newPid
                        fRec.cover = true
                        m.faces.append(fRec)
                        m.people.append(FacePersonRecord(
                            id: newPid,
                            name: "",
                            seq: seq,
                            n: 1,
                            row: 0,
                            cover: newRow,
                            favorite: false,
                            hidden: false
                        ))
                        centroidsByPid[newPid] = normEmb
                        touchedPids.insert(newPid)
                        unmatchedAdded += 1
                        if let jpegData {
                            personCovers.append((newPid, jpegData))
                        }
                        if !assignedPids.contains(newPid) { assignedPids.append(newPid) }
                    }
                }

                let finalF = m.faces.count
                for idx in m.people.indices {
                    m.people[idx].row = finalF + idx
                }
                m.items[itemId] = FaceItemRecord(m: mtime, s: size, r: addedRows)
                m.assign[itemId] = assignedPids
                m.updatedAt = Date().timeIntervalSince1970

                self.meta = m
                self.embsMatrix = []
                return VecIncrementalCommit(
                    meta: m,
                    newFaceUids: newFaceUids,
                    newFaceFlat: newFaceFlat,
                    touchedPids: touchedPids,
                    faceCrops: faceCrops,
                    personCovers: personCovers,
                    unmatchedAdded: unmatchedAdded
                )
            }

            if let committed = vecCommit {
                // Upsert new face vectors + recompute ONLY touched person centroids in Rust VecIndex off-main.
                var metaSnapshot = committed.meta
                let touched = committed.touchedPids
                await Task.detached(priority: .utility) {
                    _ = vh.upsertBatch(itemUids: committed.newFaceUids, vectorsFlat: committed.newFaceFlat)
                    FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &metaSnapshot, vecIndex: vh, touchedPids: touched)
                    _ = TrovePaths.ensureDirectory(cropsDir)
                    _ = TrovePaths.ensureDirectory(faceCropsDir)
                    for (r, d) in committed.faceCrops {
                        try? d.write(to: faceCropsDir.appendingPathComponent("\(r).jpg"), options: .atomic)
                    }
                    for (pid, d) in committed.personCovers {
                        try? d.write(to: cropsDir.appendingPathComponent("\(pid).jpg"), options: .atomic)
                    }
                }.value

                guard !Task.isCancelled, appState.libHandle === lib else { return false }
                self.isRustFaceVecIndexActive = true
                pendingUnmatchedIncrementalFaces += committed.unmatchedAdded

                // Throttled full recluster: only run once >= 24 unmatched new faces have accumulated.
                if pendingUnmatchedIncrementalFaces >= Self.incrementalReclusterThreshold {
                    pendingUnmatchedIncrementalFaces = 0
                    let reclusterMeta: FaceIndexMeta? = lock.withLock {
                        guard self.cacheDir == dir else { return nil }
                        return self.meta
                    }
                    if let snapMeta = reclusterMeta, !snapMeta.faces.isEmpty {
                        let rebuilt = await Task.detached(priority: .background) { () -> FaceIndexMeta in
                            let prevFull = Self.materializeMatrixFromVecIndex(meta: snapMeta, vecIndex: vh, includeCentroids: true)
                            let faceEmbsOnly = Array(prevFull.prefix(snapMeta.faces.count * dim))
                            let res = FaceClustering.clusterAndBuildMeta(
                                libraryPath: snapMeta.library,
                                modelId: snapMeta.modelId,
                                dim: dim,
                                threshold: th,
                                minQuality: snapMeta.minQuality,
                                minWidth: snapMeta.minWidth,
                                items: snapMeta.items,
                                faces: snapMeta.faces,
                                faceEmbs: faceEmbsOnly,
                                prevMeta: snapMeta,
                                prevEmbs: prevFull,
                                cropsDir: cropsDir,
                                faceCropsDir: faceCropsDir
                            )
                            let oldCentUids = Set(snapMeta.people.map { Self.centroidUid(forPersonId: $0.id) })
                            let newCentUids = Set(res.meta.people.map { Self.centroidUid(forPersonId: $0.id) })
                            let removedCents = Array(oldCentUids.subtracting(newCentUids))
                            if !removedCents.isEmpty {
                                _ = vh.removeBatch(itemUids: removedCents)
                            }
                            Self.upsertFullMatrixToVecIndex(meta: res.meta, matrix: res.matrix, vecIndex: vh, compact: true)
                            Self.cleanupOrphanFaceCrops(in: faceCropsDir, validFaceCount: res.meta.faces.count)
                            Self.cleanupOrphanPersonCrops(in: cropsDir, validPersonIds: Set(res.meta.people.map(\.id)))
                            return res.meta
                        }.value
                        let applied: Bool = lock.withLock {
                            guard self.cacheDir == dir, !self.isScanning else { return false }
                            self.meta = rebuilt
                            self.embsMatrix = []
                            return true
                        }
                        if applied {
                            cancelPendingIncrementalPersistTimer()
                            enqueuePersist(dir: dir, meta: rebuilt, matrix: [], writeEmbeddings: false)
                            publishMeta(rebuilt, appState: appState)
                            return true
                        }
                    }
                }

                scheduleDebouncedIncrementalPersist(dir: dir, writeEmbeddings: false)
                publishMeta(committed.meta, appState: appState)
                return true
            }
        }

        // Legacy in-memory Fast Path B (only if Rust VecIndex could not be opened).
        let fOld = prevMeta?.faces.count ?? 0
        let pOld = prevMeta?.people.count ?? 0
        let embsConsistent = (fOld == 0 && pOld == 0) || prevEmbs.count >= (fOld + pOld) * dim

        if activeVec == nil && oldRows.isEmpty && !validNewFaces.isEmpty && embsConsistent {
            struct IncrementalCommitResult: Sendable {
                let meta: FaceIndexMeta
                let matrix: [Float]
                let faceCrops: [(row: Int, data: Data)]
                let personCovers: [(pid: String, data: Data)]
                let unmatchedAdded: Int
            }

            let commitResult: IncrementalCommitResult? = lock.withLock {
                guard self.cacheDir == dir else { return nil }
                var m = self.meta ?? FaceIndexMeta(
                    v: 2,
                    library: libPathSnap,
                    modelId: packSpec.id,
                    dim: dim,
                    clusterThreshold: th,
                    minQuality: minQ,
                    minWidth: minW,
                    items: [:],
                    faces: [],
                    people: [],
                    assign: [:],
                    dismissedMerges: nil,
                    updatedAt: Date().timeIntervalSince1970
                )
                let curF = m.faces.count
                let curP = m.people.count
                guard (curF == 0 && curP == 0) || self.embsMatrix.count >= (curF + curP) * dim else {
                    return nil
                }

                var faceEmbs: [Float] = curF > 0 ? Array(self.embsMatrix[0..<(curF * dim)]) : []
                faceEmbs.reserveCapacity((curF + validNewFaces.count) * dim)

                var centroids: [[Float]] = []
                centroids.reserveCapacity(curP + validNewFaces.count)
                for p in m.people {
                    let off = p.row * dim
                    if off >= 0 && off + dim <= self.embsMatrix.count {
                        centroids.append(Array(self.embsMatrix[off..<(off + dim)]))
                    } else {
                        let rowsForP = m.faces.indices.filter { m.faces[$0].p == p.id && !(m.faces[$0].ignored ?? false) }
                        centroids.append(FaceClustering.weightedCentroid(rows: rowsForP, faces: m.faces, embs: faceEmbs, dim: dim))
                    }
                }

                var nextNum = (m.people.compactMap { p -> Int? in
                    p.id.hasPrefix("p") ? Int(p.id.dropFirst()) : nil
                }.max() ?? 0) + 1
                var nextSeq = (m.people.map(\.seq).max() ?? 0) + 1

                var addedRows: [Int] = []
                var assignedPids: [String] = []
                var faceCrops: [(row: Int, data: Data)] = []
                var personCovers: [(pid: String, data: Data)] = []
                var unmatchedAdded = 0

                for (rawFace, normEmb, jpegData) in validNewFaces {
                    var bestIdx: Int? = nil
                    var bestSim: Float = th

                    for (pIdx, person) in m.people.enumerated() where !(person.hidden ?? false) && person.n > 0 {
                        var dot: Float = 0
                        vDSP_dotpr(normEmb, 1, centroids[pIdx], 1, &dot, vDSP_Length(dim))
                        if dot >= bestSim {
                            bestSim = dot
                            bestIdx = pIdx
                        }
                    }

                    let newRow = m.faces.count
                    faceEmbs.append(contentsOf: normEmb)
                    addedRows.append(newRow)
                    if let jpegData {
                        faceCrops.append((newRow, jpegData))
                    }

                    if let matchIdx = bestIdx {
                        let pid = m.people[matchIdx].id
                        var fRec = rawFace
                        fRec.p = pid
                        fRec.cover = nil
                        m.faces.append(fRec)
                        m.people[matchIdx].n += 1
                        let rowsForP = m.faces.indices.filter { m.faces[$0].p == pid && !(m.faces[$0].ignored ?? false) }
                        centroids[matchIdx] = FaceClustering.weightedCentroid(rows: rowsForP, faces: m.faces, embs: faceEmbs, dim: dim)
                        if !assignedPids.contains(pid) { assignedPids.append(pid) }
                    } else {
                        let newPid = "p\(nextNum)"
                        nextNum += 1
                        let seq = nextSeq
                        nextSeq += 1
                        var fRec = rawFace
                        fRec.p = newPid
                        fRec.cover = true
                        m.faces.append(fRec)
                        m.people.append(FacePersonRecord(
                            id: newPid,
                            name: "",
                            seq: seq,
                            n: 1,
                            row: 0,
                            cover: newRow,
                            favorite: false,
                            hidden: false
                        ))
                        centroids.append(normEmb)
                        unmatchedAdded += 1
                        if let jpegData {
                            personCovers.append((newPid, jpegData))
                        }
                        if !assignedPids.contains(newPid) { assignedPids.append(newPid) }
                    }
                }

                let finalF = m.faces.count
                for idx in m.people.indices {
                    m.people[idx].row = finalF + idx
                }
                m.items[itemId] = FaceItemRecord(m: mtime, s: size, r: addedRows)
                m.assign[itemId] = assignedPids
                m.updatedAt = Date().timeIntervalSince1970

                var nextMatrix = [Float]()
                nextMatrix.reserveCapacity((finalF + m.people.count) * dim)
                nextMatrix.append(contentsOf: faceEmbs)
                for c in centroids {
                    nextMatrix.append(contentsOf: c)
                }

                self.meta = m
                self.embsMatrix = nextMatrix
                return IncrementalCommitResult(
                    meta: m,
                    matrix: nextMatrix,
                    faceCrops: faceCrops,
                    personCovers: personCovers,
                    unmatchedAdded: unmatchedAdded
                )
            }

            if let committed = commitResult {
                await Task.detached(priority: .utility) {
                    _ = TrovePaths.ensureDirectory(cropsDir)
                    _ = TrovePaths.ensureDirectory(faceCropsDir)
                    for (r, d) in committed.faceCrops {
                        try? d.write(to: faceCropsDir.appendingPathComponent("\(r).jpg"), options: .atomic)
                    }
                    for (pid, d) in committed.personCovers {
                        try? d.write(to: cropsDir.appendingPathComponent("\(pid).jpg"), options: .atomic)
                    }
                }.value

                guard !Task.isCancelled, appState.libHandle === lib else { return false }
                pendingUnmatchedIncrementalFaces += committed.unmatchedAdded
                scheduleDebouncedIncrementalPersist(dir: dir, writeEmbeddings: true)
                publishMeta(committed.meta, appState: appState)
                return true
            }
        }

        // Slow/Compaction path C: Re-indexing an item that previously had face rows (or repairing inconsistent state).
        let compactVec = activeVec
        let compactWorker = Task.detached(priority: .background) { () -> (meta: FaceIndexMeta, matrix: [Float], vecIndex: TroveVecIndexHandle?)? in
            if Task.isCancelled { return nil }
            _ = TrovePaths.ensureDirectory(cropsDir)
            _ = TrovePaths.ensureDirectory(faceCropsDir)

            let oldFaces = prevMeta?.faces ?? []
            let oldItems = prevMeta?.items ?? [:]
            let fm = FileManager.default

            let prevEmbsResolved: [Float]
            if !prevEmbs.isEmpty {
                prevEmbsResolved = prevEmbs
            } else if let pm = prevMeta, let vh = compactVec {
                prevEmbsResolved = Self.materializeMatrixFromVecIndex(meta: pm, vecIndex: vh, includeCentroids: true)
            } else {
                prevEmbsResolved = []
            }

            var nextFaces: [FaceRecord] = []
            var nextFaceEmbs: [Float] = []
            var nextItems: [String: FaceItemRecord] = [:]
            var pendingThumbJPEGs: [Int: Data] = [:]

            for (otherId, irec) in oldItems where otherId != itemId {
                var newRows: [Int] = []
                for oldRow in irec.r where oldRow >= 0 && oldRow < oldFaces.count && (oldRow + 1) * dim <= prevEmbsResolved.count {
                    let newRow = nextFaces.count
                    var f = oldFaces[oldRow]
                    if f.fid == nil || f.fid?.isEmpty == true {
                        f.fid = f.resolvedFaceId(row: oldRow)
                    }
                    f.cover = nil
                    nextFaces.append(f)
                    let s = oldRow * dim
                    nextFaceEmbs.append(contentsOf: prevEmbsResolved[s..<(s + dim)])
                    if oldRow != newRow {
                        let oldCrop = faceCropsDir.appendingPathComponent("\(oldRow).jpg")
                        if fm.fileExists(atPath: oldCrop.path), let d = try? Data(contentsOf: oldCrop) {
                            pendingThumbJPEGs[newRow] = d
                        }
                    }
                    newRows.append(newRow)
                }
                nextItems[otherId] = FaceItemRecord(m: irec.m, s: irec.s, r: newRows)
            }
            for (r, d) in pendingThumbJPEGs {
                try? d.write(to: faceCropsDir.appendingPathComponent("\(r).jpg"), options: .atomic)
            }

            var addedRows: [Int] = []
            for (fRec, emb, jpegData) in validNewFaces {
                let r = nextFaces.count
                nextFaces.append(fRec)
                nextFaceEmbs.append(contentsOf: emb)
                addedRows.append(r)
                if let jpegData {
                    try? jpegData.write(to: faceCropsDir.appendingPathComponent("\(r).jpg"), options: .atomic)
                }
            }
            nextItems[itemId] = FaceItemRecord(m: mtime, s: size, r: addedRows)

            let clustered = FaceClustering.clusterAndBuildMeta(
                libraryPath: libPathSnap,
                modelId: packSpec.id,
                dim: dim,
                threshold: th,
                minQuality: minQ,
                minWidth: minW,
                items: nextItems,
                faces: nextFaces,
                faceEmbs: nextFaceEmbs,
                prevMeta: prevMeta,
                prevEmbs: prevEmbsResolved,
                cropsDir: cropsDir,
                faceCropsDir: faceCropsDir
            )
            Self.cleanupOrphanFaceCrops(in: faceCropsDir, validFaceCount: clustered.meta.faces.count)
            Self.cleanupOrphanPersonCrops(in: cropsDir, validPersonIds: Set(clustered.meta.people.map(\.id)))

            if let vh = compactVec {
                var staleUids: [UInt64] = []
                for oldRow in oldRows where oldRow >= 0 && oldRow < oldFaces.count {
                    staleUids.append(oldFaces[oldRow].vecUid(row: oldRow))
                }
                if let pm = prevMeta {
                    let newPids = Set(clustered.meta.people.map(\.id))
                    for p in pm.people where !newPids.contains(p.id) {
                        staleUids.append(Self.centroidUid(forPersonId: p.id))
                    }
                }
                if !staleUids.isEmpty {
                    _ = vh.removeBatch(itemUids: staleUids)
                }
                Self.upsertFullMatrixToVecIndex(meta: clustered.meta, matrix: clustered.matrix, vecIndex: vh, compact: true)
                return (clustered.meta, [], vh)
            }
            return (clustered.meta, clustered.matrix, nil)
        }

        let updated = await withTaskCancellationHandler {
            await compactWorker.value
        } onCancel: {
            compactWorker.cancel()
        }

        guard !Task.isCancelled,
              let updated,
              !isScanning,
              appState.libHandle === lib,
              appState.isAIIndexingAllowed(itemIdx: itemIdx)
        else { return false }

        let committed: Bool = lock.withLock {
            guard self.cacheDir == dir else { return false }
            self.meta = updated.meta
            self.faceVecIndex = updated.vecIndex ?? self.faceVecIndex
            self.embsMatrix = updated.matrix
            return true
        }
        guard committed else { return false }

        self.isRustFaceVecIndexActive = (updated.vecIndex != nil || self.faceVecIndex != nil)
        resetIncrementalTracking()
        enqueuePersist(dir: dir, meta: updated.meta, matrix: updated.matrix, writeEmbeddings: updated.vecIndex == nil)
        publishMeta(updated.meta, appState: appState)
        return true
    }

    // MARK: - Recluster (Zero Re-scan, Transient VecIndex Materialization)

    func recluster(threshold: Float, appState: AppState) {
        clusterThreshold = threshold
        let snap: (dir: URL, curMeta: FaceIndexMeta, prevEmbs: [Float], vecIndex: TroveVecIndexHandle?)? = lock.withLock {
            guard let d = cacheDir, let m = meta, (!embsMatrix.isEmpty || faceVecIndex != nil) else { return nil }
            return (d, m, embsMatrix, faceVecIndex)
        }
        guard let (dir, curMeta, prevEmbs, vecIndex) = snap else { return }

        let faceCount = curMeta.faces.count
        let dim = curMeta.dim
        guard faceCount > 0, dim > 0 else { return }
        if vecIndex == nil && prevEmbs.count < faceCount * dim { return }
        let cropsDir = dir.appendingPathComponent("crops", isDirectory: true)
        let faceCropsDir = dir.appendingPathComponent("face_crops", isDirectory: true)

        var resetFaces = curMeta.faces
        for idx in resetFaces.indices {
            if !(resetFaces[idx].pinned ?? false) && !(resetFaces[idx].ignored ?? false) {
                resetFaces[idx].p = ""
            }
            resetFaces[idx].cover = nil
        }

        Task { @MainActor [weak self, weak appState] in
            let rebuilt = await Task.detached(priority: .userInitiated) { () -> (meta: FaceIndexMeta, matrix: [Float]) in
                let fullEmbs: [Float]
                if !prevEmbs.isEmpty && prevEmbs.count >= faceCount * dim {
                    fullEmbs = prevEmbs
                } else if let vecIndex {
                    fullEmbs = Self.materializeMatrixFromVecIndex(meta: curMeta, vecIndex: vecIndex, includeCentroids: true)
                } else {
                    fullEmbs = []
                }
                let faceEmbs = Array(fullEmbs.prefix(faceCount * dim))
                let res = FaceClustering.clusterAndBuildMeta(
                    libraryPath: curMeta.library,
                    modelId: curMeta.modelId,
                    dim: dim,
                    threshold: threshold,
                    minQuality: curMeta.minQuality,
                    minWidth: curMeta.minWidth,
                    items: curMeta.items,
                    faces: resetFaces,
                    faceEmbs: faceEmbs,
                    prevMeta: curMeta,
                    prevEmbs: fullEmbs,
                    cropsDir: cropsDir,
                    faceCropsDir: faceCropsDir
                )
                Self.cleanupOrphanFaceCrops(in: faceCropsDir, validFaceCount: res.meta.faces.count)
                Self.cleanupOrphanPersonCrops(in: cropsDir, validPersonIds: Set(res.meta.people.map(\.id)))
                if let vecIndex {
                    let oldCentUids = Set(curMeta.people.map { Self.centroidUid(forPersonId: $0.id) })
                    let newCentUids = Set(res.meta.people.map { Self.centroidUid(forPersonId: $0.id) })
                    let stale = Array(oldCentUids.subtracting(newCentUids))
                    if !stale.isEmpty { _ = vecIndex.removeBatch(itemUids: stale) }
                    Self.upsertFullMatrixToVecIndex(meta: res.meta, matrix: res.matrix, vecIndex: vecIndex, compact: true)
                    return (res.meta, [])
                }
                return res
            }.value
            guard let self else { return }
            let stillCurrent: Bool = self.lock.withLock {
                guard self.cacheDir == dir else { return false }
                self.meta = rebuilt.meta
                self.embsMatrix = rebuilt.matrix
                return true
            }
            guard stillCurrent else { return }
            self.resetIncrementalTracking()
            self.enqueuePersist(dir: dir, meta: rebuilt.meta, matrix: rebuilt.matrix, writeEmbeddings: vecIndex == nil)
            let validLabels = Set(rebuilt.meta.people.map(\.displayLabel))
            appState?.fallbackFromRemovedPersonScope(validLabels: validLabels)
            self.publishMeta(rebuilt.meta, appState: appState)
            appState?.showToast(
                TroveL10n.f("people.toast.reclustered", fallback: "已按阈值 %.2f 重新聚类：%d 位人物", threshold, rebuilt.meta.people.count)
            )
        }
    }

    // MARK: - Person & Face Curation Operations

    /// Checks whether another person already owns `name` (case-insensitive) so callers can avoid silent merges.
    func existingPerson(matchingName name: String, excludingPid pid: String? = nil) -> FacePersonRecord? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return people.first {
            $0.id != pid && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }
    }

    /// Renames `pid` to `newName`. By default (`allowMergeOnCollision == false`), refuses accidental silent
    /// merges when another person already has the same name, surfacing an actionable warning toast with an
    /// explicit one-click merge button instead of silently fusing two identities.
    @discardableResult
    func renamePerson(
        pid: String,
        newName: String,
        appState: AppState,
        allowMergeOnCollision: Bool = false,
        showCollisionToast: Bool = true
    ) -> FaceRenameOutcome {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .unchanged }
        if let cur = people.first(where: { $0.id == pid }), cur.name.trimmingCharacters(in: .whitespacesAndNewlines) == trimmed {
            return .unchanged
        }

        if let existing = existingPerson(matchingName: trimmed, excludingPid: pid) {
            if allowMergeOnCollision {
                mergePeople(sourcePids: [pid], targetPid: existing.id, appState: appState)
                return .mergedInto(targetPid: existing.id, name: existing.displayLabel)
            }
            if showCollisionToast {
                appState.showToast(
                    TroveL10n.f(
                        "people.toast.name_collision",
                        fallback: "已存在名为「%@」的人物（%d 张），未自动合并；如需合并请点击右侧按钮或使用「合并」功能",
                        existing.displayLabel,
                        existing.n
                    ),
                    severity: .warning,
                    viewActionTitle: TroveL10n.t("people.merge.action", fallback: "合并到此人")
                ) { [weak self, weak appState] in
                    guard let self, let appState else { return }
                    self.mergePeople(sourcePids: [pid], targetPid: existing.id, appState: appState)
                }
            }
            return .nameCollision(
                existingPid: existing.id,
                existingName: existing.displayLabel,
                existingFaceCount: existing.n
            )
        }

        let oldLabel = people.first(where: { $0.id == pid })?.displayLabel
        let remap: [String: String] = (oldLabel != nil && oldLabel != trimmed) ? [oldLabel!: trimmed] : [:]

        mutateAndPersist(appState: appState, writeEmbeddings: false, scopeRemap: remap) { m, _ in
            guard let idx = m.people.firstIndex(where: { $0.id == pid }) else { return }
            m.people[idx].name = trimmed
            for fIdx in m.faces.indices where m.faces[fIdx].p == pid && !(m.faces[fIdx].ignored ?? false) {
                m.faces[fIdx].pinned = true
            }
        }
        appState.showToast(TroveL10n.f("people.toast.renamed", fallback: "已将人物命名为「%@」", trimmed))
        return .renamed(pid: pid, name: trimmed)
    }

    /// Clears a named person's custom name back to its unnamed fallback label (`人物 <seq>`),
    /// keeping `.person(...)` scope and navigation history in sync.
    @discardableResult
    func clearPersonName(pid: String, appState: AppState) -> FaceRenameOutcome {
        guard let current = people.first(where: { $0.id == pid }), current.isNamed else {
            return .unchanged
        }
        let oldLabel = current.displayLabel
        var updated = current
        updated.name = ""
        let fallbackLabel = updated.displayLabel

        let remap: [String: String] = (oldLabel != fallbackLabel) ? [oldLabel: fallbackLabel] : [:]
        mutateAndPersist(appState: appState, writeEmbeddings: false, scopeRemap: remap) { m, _ in
            guard let idx = m.people.firstIndex(where: { $0.id == pid }) else { return }
            m.people[idx].name = ""
        }
        appState.showToast(TroveL10n.f("people.toast.name_cleared", fallback: "已清除「%@」的姓名", oldLabel))
        return .cleared(pid: pid, fallbackLabel: fallbackLabel)
    }

    func mergePeople(sourcePids: [String], targetPid: String, appState: AppState) {
        let srcSet = Set(sourcePids).subtracting([targetPid])
        guard !srcSet.isEmpty else { return }

        var remap: [String: String] = [:]
        if let targetLabel = people.first(where: { $0.id == targetPid })?.displayLabel {
            for p in people where srcSet.contains(p.id) {
                remap[p.displayLabel] = targetLabel
            }
        }

        mutateAndPersist(appState: appState, writeEmbeddings: true, scopeRemap: remap) { m, embs, vh in
            guard m.people.contains(where: { $0.id == targetPid }) else { return }
            for idx in m.faces.indices where srcSet.contains(m.faces[idx].p) {
                m.faces[idx].p = targetPid
                m.faces[idx].pinned = true
            }
            if let vh {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, vecIndex: vh, touchedPids: srcSet.union([targetPid]))
            } else {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, embs: &embs)
            }
        }
        appState.showToast("已合并 \(srcSet.count) 位人物")
    }

    func splitFaces(fromPid: String, faceRows: [Int], newName: String = "", appState: AppState) {
        let rowSet = Set(faceRows)
        guard !rowSet.isEmpty else { return }
        var createdPid = ""
        let trimmedName = newName.trimmingCharacters(in: .whitespacesAndNewlines)

        mutateAndPersist(appState: appState, writeEmbeddings: true, fallbackRemovedPersonScope: true) { m, embs, vh in
            let nextNum = (m.people.compactMap { p -> Int? in
                p.id.hasPrefix("p") ? Int(p.id.dropFirst()) : nil
            }.max() ?? 0) + 1
            let nextSeq = (m.people.map(\.seq).max() ?? 0) + 1
            createdPid = "p\(nextNum)"

            var validRows: [Int] = []
            for r in rowSet where r >= 0 && r < m.faces.count && m.faces[r].p == fromPid {
                m.faces[r].p = createdPid
                // Always pin manually split faces (even when unnamed) so the next recluster never sucks them back.
                m.faces[r].pinned = true
                validRows.append(r)
            }
            guard !validRows.isEmpty else {
                createdPid = ""
                return
            }

            let cover = validRows.max { FaceClustering.coverScore(for: m.faces[$0]) < FaceClustering.coverScore(for: m.faces[$1]) } ?? validRows[0]
            m.people.append(FacePersonRecord(
                id: createdPid,
                name: trimmedName,
                seq: nextSeq,
                n: validRows.count,
                row: m.faces.count + m.people.count,
                cover: cover,
                favorite: false,
                hidden: false
            ))
            if !fromPid.isEmpty {
                let pairKey = fromPid < createdPid ? "\(fromPid)|\(createdPid)" : "\(createdPid)|\(fromPid)"
                var dismissed = m.dismissedMerges ?? []
                if !dismissed.contains(pairKey) {
                    dismissed.append(pairKey)
                }
                m.dismissedMerges = dismissed
            }
            if let vh {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, vecIndex: vh, touchedPids: [fromPid, createdPid])
            } else {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, embs: &embs)
            }
        }
        if !createdPid.isEmpty, let dir = lock.withLock({ cacheDir }) {
            ensureCoverCrop(pid: createdPid, dir: dir)
            appState.showToast("已拆分出新人物")
        }
    }

    func moveFaces(fromPid: String, faceRows: [Int], toPid: String, appState: AppState) {
        let rowSet = Set(faceRows)
        guard !rowSet.isEmpty, fromPid != toPid else { return }
        mutateAndPersist(appState: appState, writeEmbeddings: true, fallbackRemovedPersonScope: true) { m, embs, vh in
            let targetIsNamed = m.people.first(where: { $0.id == toPid })?.isNamed ?? false
            var touched: Set<String> = [fromPid, toPid]
            for r in rowSet where r >= 0 && r < m.faces.count {
                if !m.faces[r].p.isEmpty { touched.insert(m.faces[r].p) }
                m.faces[r].ignored = false
                m.faces[r].p = toPid
                if targetIsNamed { m.faces[r].pinned = true }
            }
            if let vh {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, vecIndex: vh, touchedPids: touched)
            } else {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, embs: &embs)
            }
        }
        appState.showToast("已移动 \(rowSet.count) 张人脸")
    }

    func assignFace(faceRow: Int, toNameOrExistingPid: String, appState: AppState) {
        let trimmed = toNameOrExistingPid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if let match = people.first(where: { $0.id == trimmed || $0.name.caseInsensitiveCompare(trimmed) == .orderedSame }) {
            let curPid = lock.withLock { () -> String? in
                guard let m = meta, faceRow >= 0 && faceRow < m.faces.count else { return nil }
                return m.faces[faceRow].p
            }
            if curPid == match.id { return }
            moveFaces(fromPid: curPid ?? "", faceRows: [faceRow], toPid: match.id, appState: appState)
            return
        }

        let (curPid, curCount) = lock.withLock { () -> (String, Int) in
            guard let m = meta, faceRow >= 0 && faceRow < m.faces.count else { return ("", 0) }
            let pid = m.faces[faceRow].p
            let pCount = m.people.first(where: { $0.id == pid })?.n ?? 0
            return (pid, pCount)
        }
        if curCount <= 1, !curPid.isEmpty {
            renamePerson(pid: curPid, newName: trimmed, appState: appState)
        } else {
            splitFaces(fromPid: curPid, faceRows: [faceRow], newName: trimmed, appState: appState)
        }
    }

    func ignoreFaces(faceRows: [Int], appState: AppState) {
        let rowSet = Set(faceRows)
        guard !rowSet.isEmpty else { return }
        mutateAndPersist(appState: appState, writeEmbeddings: true, fallbackRemovedPersonScope: true) { m, embs, vh in
            var touched = Set<String>()
            for r in rowSet where r >= 0 && r < m.faces.count {
                if !m.faces[r].p.isEmpty { touched.insert(m.faces[r].p) }
                m.faces[r].ignored = true
                m.faces[r].p = ""
                m.faces[r].pinned = false
            }
            if let vh {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, vecIndex: vh, touchedPids: touched)
            } else {
                FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, embs: &embs)
            }
        }
        appState.showToast("已忽略 \(rowSet.count) 张人脸（可在已忽略回收站随时恢复）")
    }

    /// Restores ignored faces either into `targetPid` or by matching to the closest person centroid
    /// (creating a new unnamed person when no centroid exceeds the clustering threshold).
    func restoreIgnoredFaces(faceRows: [Int], targetPid: String? = nil, appState: AppState) {
        let rowSet = Set(faceRows)
        guard !rowSet.isEmpty else { return }
        var createdPids: [String] = []
        var restoredCount = 0

        mutateAndPersist(appState: appState, writeEmbeddings: true) { m, embs, vh in
            var nextNum = (m.people.compactMap { p -> Int? in
                p.id.hasPrefix("p") ? Int(p.id.dropFirst()) : nil
            }.max() ?? 0) + 1
            var nextSeq = (m.people.map(\.seq).max() ?? 0) + 1
            let dim = m.dim
            let hasEmbs = dim > 0 && embs.count >= (m.faces.count + m.people.count) * dim

            // When Rust VecIndex is active, batch-fetch ONLY the restored face vectors + active person centroids.
            var vecMap: [UInt64: [Float]] = [:]
            if let vh, dim > 0 {
                var needUids: [UInt64] = []
                for r in rowSet where r >= 0 && r < m.faces.count {
                    needUids.append(m.faces[r].vecUid(row: r))
                }
                for p in m.people where !(p.hidden ?? false) {
                    needUids.append(Self.centroidUid(forPersonId: p.id))
                }
                vecMap = vh.getVectorsBatch(uids: needUids)
            }
            var touched = Set<String>()

            for r in rowSet.sorted() where r >= 0 && r < m.faces.count && (m.faces[r].ignored ?? false) {
                m.faces[r].ignored = false
                if let explicit = targetPid, m.people.contains(where: { $0.id == explicit }) {
                    m.faces[r].p = explicit
                    m.faces[r].pinned = true
                    touched.insert(explicit)
                    restoredCount += 1
                    continue
                }

                // Auto-match to closest existing person centroid if >= clusterThreshold.
                var bestPid: String?
                var bestSim: Float = m.clusterThreshold
                if let vh, dim > 0 {
                    _ = vh
                    if let fVec = vecMap[m.faces[r].vecUid(row: r)], fVec.count == dim {
                        for p in m.people where !(p.hidden ?? false) {
                            guard let pVec = vecMap[Self.centroidUid(forPersonId: p.id)], pVec.count == dim else { continue }
                            var dot: Float = 0
                            vDSP_dotpr(fVec, 1, pVec, 1, &dot, vDSP_Length(dim))
                            if dot >= bestSim {
                                bestSim = dot
                                bestPid = p.id
                            }
                        }
                    }
                } else if hasEmbs {
                    let fOff = r * dim
                    embs.withUnsafeBufferPointer { ep in
                        guard let base = ep.baseAddress else { return }
                        for p in m.people where !(p.hidden ?? false) {
                            let pOff = p.row * dim
                            guard pOff + dim <= embs.count else { continue }
                            var dot: Float = 0
                            vDSP_dotpr(base.advanced(by: fOff), 1, base.advanced(by: pOff), 1, &dot, vDSP_Length(dim))
                            if dot >= bestSim {
                                bestSim = dot
                                bestPid = p.id
                            }
                        }
                    }
                }

                if let matched = bestPid {
                    m.faces[r].p = matched
                    touched.insert(matched)
                } else {
                    let newPid = "p\(nextNum)"
                    nextNum += 1
                    m.faces[r].p = newPid
                    m.people.append(FacePersonRecord(
                        id: newPid,
                        name: "",
                        seq: nextSeq,
                        n: 1,
                        row: m.faces.count + m.people.count,
                        cover: r,
                        favorite: false,
                        hidden: false
                    ))
                    nextSeq += 1
                    createdPids.append(newPid)
                    touched.insert(newPid)
                }
                restoredCount += 1
            }

            if restoredCount > 0 {
                if let vh {
                    FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, vecIndex: vh, touchedPids: touched)
                } else {
                    FaceClustering.rebuildPeopleAndCentroidsInPlace(meta: &m, embs: &embs)
                }
            }
        }

        if let dir = lock.withLock({ cacheDir }) {
            for pid in createdPids {
                ensureCoverCrop(pid: pid, dir: dir)
            }
        }
        if restoredCount > 0 {
            appState.showToast("已恢复 \(restoredCount) 张人脸")
        }
    }

    func setCoverFace(pid: String, faceRow: Int, appState: AppState) {
        let canSetCover: Bool = lock.withLock {
            guard let m = meta,
                  m.people.contains(where: { $0.id == pid }),
                  faceRow >= 0 && faceRow < m.faces.count,
                  m.faces[faceRow].p == pid
            else { return false }
            return true
        }
        guard canSetCover else { return }

        // Write updated cover crop and bust avatar cache BEFORE publishMeta triggers SwiftUI reload,
        // preventing stale-image / missing-file races.
        if let dir = lock.withLock({ cacheDir }) {
            let cropsDir = dir.appendingPathComponent("crops", isDirectory: true)
            _ = TrovePaths.ensureDirectory(cropsDir)
            let src = dir.appendingPathComponent("face_crops/\(faceRow).jpg")
            let dst = cropsDir.appendingPathComponent("\(pid).jpg")
            if let data = try? Data(contentsOf: src) {
                try? data.write(to: dst, options: .atomic)
                PersonAvatarCache.shared.invalidate(path: dst.path)
            }
        }

        mutateAndPersist(appState: appState, writeEmbeddings: false) { m, _ in
            guard let pIdx = m.people.firstIndex(where: { $0.id == pid }),
                  faceRow >= 0 && faceRow < m.faces.count,
                  m.faces[faceRow].p == pid
            else { return }
            for i in m.faces.indices where m.faces[i].p == pid {
                m.faces[i].cover = (i == faceRow) ? true : nil
            }
            m.people[pIdx].cover = faceRow
        }
        appState.showToast("已更新人物封面头像")
    }

    func toggleFavorite(pid: String, appState: AppState) {
        mutateAndPersist(appState: appState, writeEmbeddings: false) { m, _ in
            guard let idx = m.people.firstIndex(where: { $0.id == pid }) else { return }
            m.people[idx].favorite = !(m.people[idx].favorite ?? false)
        }
    }

    func toggleHidden(pid: String, appState: AppState) {
        var didToggle = false
        var nowHidden = false
        var personLabel = ""
        mutateAndPersist(appState: appState, writeEmbeddings: false) { m, _ in
            guard let idx = m.people.firstIndex(where: { $0.id == pid }) else { return }
            nowHidden = !(m.people[idx].hidden ?? false)
            m.people[idx].hidden = nowHidden
            personLabel = m.people[idx].displayLabel
            didToggle = true
        }
        guard didToggle else { return }
        if nowHidden {
            appState.showToast(
                TroveL10n.f("people.toast.hidden_one", fallback: "已隐藏「%@」（可在「⋯ → 查看已隐藏人物」中恢复）", personLabel)
            )
        } else {
            appState.showToast(
                TroveL10n.f("people.toast.unhidden_one", fallback: "已恢复显示「%@」", personLabel)
            )
        }
    }

    /// Single-transaction batch hide/unhide across multiple selected people (eliminates N disk writes & N UI refreshes).
    func setHiddenBatch(pids: [String], hidden: Bool? = nil, appState: AppState) {
        let pidSet = Set(pids)
        guard !pidSet.isEmpty else { return }
        var targetState = hidden ?? true

        mutateAndPersist(appState: appState, writeEmbeddings: false) { m, _ in
            if hidden == nil {
                let anyVisible = m.people.contains { pidSet.contains($0.id) && !($0.hidden ?? false) }
                targetState = anyVisible
            }
            for idx in m.people.indices where pidSet.contains(m.people[idx].id) {
                m.people[idx].hidden = targetState
            }
        }
        appState.showToast(targetState ? "已隐藏 \(pidSet.count) 位人物" : "已恢复显示 \(pidSet.count) 位人物")
    }

    func dismissMergeSuggestion(pidA: String, pidB: String, appState: AppState) {
        let key = pidA < pidB ? "\(pidA)|\(pidB)" : "\(pidB)|\(pidA)"
        mutateAndPersist(appState: appState, writeEmbeddings: false) { m, _ in
            var arr = m.dismissedMerges ?? []
            if !arr.contains(key) {
                arr.append(key)
            }
            m.dismissedMerges = arr
        }
    }

    func writePersonTagToLibrary(pid: String, appState: AppState) {
        guard let person = people.first(where: { $0.id == pid }) else { return }
        let ids = itemIds(forPersonId: pid).filter { !appState.isItemHiddenInLockedVault(itemId: $0) }
        guard !ids.isEmpty else { return }
        appState.appendTags([person.displayLabel], toItemIds: ids)
    }

    func clearCache(appState: AppState) {
        resetIncrementalTracking()
        scanTask?.cancel()
        scanTask = nil
        mergeSuggestionTask?.cancel()
        mergeSuggestionTask = nil
        isScanning = false
        TroveBackgroundScheduler.shared.finishTask(id: "ai.face.scan")
        let dir = lock.withLock { () -> URL? in
            cacheGeneration &+= 1
            meta = nil
            faceVecIndex?.close()
            faceVecIndex = nil
            embsMatrix = []
            return cacheDir
        }
        if let dir {
            persistQueue.async {
                let fm = FileManager.default
                try? fm.removeItem(at: dir.appendingPathComponent("index.json"))
                try? fm.removeItem(at: dir.appendingPathComponent("embs.bin"))
                try? fm.removeItem(at: Self.vecDirectory(for: dir))
                try? fm.removeItem(at: dir.appendingPathComponent("crops"))
                try? fm.removeItem(at: dir.appendingPathComponent("face_crops"))
            }
        }
        people = []
        totalFaces = 0
        ignoredFacesCount = 0
        imagesWithFace = 0
        scannedItemsCount = 0
        lastScannedAt = nil
        mergeSuggestions = []
        isRustFaceVecIndexActive = false
        _ = appState.libHandle?.replacePeopleMap([:])
        appState.fallbackFromRemovedPersonScope(validLabels: [])
        if appState.scope == .people {
            appState.objectWillChange.send()
        } else {
            appState.runQueryAndLayout()
        }
    }

    func syncPeopleMapToLibrary(_ lib: TroveLibraryHandle) {
        let mOpt = lock.withLock { meta }
        if let m = mOpt {
            _ = lib.replacePeopleMap(FaceClustering.buildLibraryPeopleMap(meta: m))
        }
    }

    func diskUsageBytes() -> Int64 {
        guard let dir = lock.withLock({ cacheDir }) else { return 0 }
        return AIModelManager.directorySize(dir)
    }

    // MARK: - Internal Mutation & Serialized Persistence

    func replaceInMemoryState(dir: URL, libraryPath: String, meta: FaceIndexMeta, matrix: [Float]) {
        var normMeta = meta
        for idx in normMeta.faces.indices {
            if normMeta.faces[idx].fid == nil || normMeta.faces[idx].fid?.isEmpty == true {
                normMeta.faces[idx].fid = normMeta.faces[idx].resolvedFaceId(row: idx)
            }
        }
        var openedVec: TroveVecIndexHandle? = nil
        if normMeta.dim > 0 && !matrix.isEmpty {
            let vecDir = Self.vecDirectory(for: dir)
            try? FileManager.default.removeItem(at: vecDir)
            _ = TrovePaths.ensureDirectory(vecDir)
            if let vh = TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(normMeta.dim)) {
                Self.upsertFullMatrixToVecIndex(meta: normMeta, matrix: matrix, vecIndex: vh, compact: true)
                openedVec = vh
            }
        }
        lock.withLock {
            self.cacheDir = dir
            self.libraryPath = libraryPath
            self.meta = normMeta
            self.faceVecIndex = openedVec
            self.embsMatrix = openedVec != nil ? [] : matrix
        }
        self.isRustFaceVecIndexActive = (openedVec != nil)
    }

    private func mutateAndPersist(
        appState: AppState,
        writeEmbeddings: Bool,
        scopeRemap: [String: String] = [:],
        fallbackRemovedPersonScope: Bool = false,
        _ transform: (inout FaceIndexMeta, inout [Float]) -> Void
    ) {
        mutateAndPersist(
            appState: appState,
            writeEmbeddings: writeEmbeddings,
            scopeRemap: scopeRemap,
            fallbackRemovedPersonScope: fallbackRemovedPersonScope
        ) { m, embs, _ in
            transform(&m, &embs)
        }
    }

    private func mutateAndPersist(
        appState: AppState,
        writeEmbeddings: Bool,
        scopeRemap: [String: String] = [:],
        fallbackRemovedPersonScope: Bool = false,
        _ transform: (inout FaceIndexMeta, inout [Float], TroveVecIndexHandle?) -> Void
    ) {
        guard let dir = lock.withLock({ cacheDir }) else { return }
        let effectiveWriteEmbeddings = writeEmbeddings || pendingIncrementalPersistNeedsEmbs
        cancelPendingIncrementalPersistTimer()
        var didChange = false
        var snapMeta: FaceIndexMeta?
        var snapMatrix: [Float] = []
        var hasVecIndex = false

        lock.withLock {
            guard var m = meta else { return }
            var em = embsMatrix
            let vh = faceVecIndex
            hasVecIndex = (vh != nil)
            transform(&m, &em, vh)
            m.updatedAt = Date().timeIntervalSince1970
            meta = m
            embsMatrix = hasVecIndex ? [] : em
            snapMeta = m
            if effectiveWriteEmbeddings && !hasVecIndex {
                snapMatrix = em
            }
            didChange = true
        }

        guard didChange, let finalMeta = snapMeta else { return }
        if !scopeRemap.isEmpty {
            appState.syncPersonScopeLabels(scopeRemap)
        }
        if fallbackRemovedPersonScope {
            let validLabels = Set(finalMeta.people.map(\.displayLabel))
            appState.fallbackFromRemovedPersonScope(validLabels: validLabels)
        }
        publishMeta(finalMeta, appState: appState)
        enqueuePersist(dir: dir, meta: finalMeta, matrix: snapMatrix, writeEmbeddings: effectiveWriteEmbeddings && !hasVecIndex)
    }

    private func resetIncrementalTracking() {
        pendingUnmatchedIncrementalFaces = 0
        cancelPendingIncrementalPersistTimer()
    }

    private func cancelPendingIncrementalPersistTimer() {
        pendingIncrementalPersistTask?.cancel()
        pendingIncrementalPersistTask = nil
        pendingIncrementalPersistCount = 0
        pendingIncrementalPersistNeedsEmbs = false
        pendingIncrementalPersistDir = nil
    }

    /// Coalesces frequent incremental single-item persistence so rapid multi-photo imports do not
    /// rewrite the entire `embs.bin` matrix on every individual photo.
    private func scheduleDebouncedIncrementalPersist(dir: URL, writeEmbeddings: Bool) {
        pendingIncrementalPersistDir = dir
        pendingIncrementalPersistCount += 1
        if writeEmbeddings {
            pendingIncrementalPersistNeedsEmbs = true
        }
        if pendingIncrementalPersistCount >= Self.incrementalPersistBatchSize {
            flushPendingIncrementalPersistence(sync: false)
            return
        }
        pendingIncrementalPersistTask?.cancel()
        let debounceNs = Self.incrementalPersistDebounceNs
        pendingIncrementalPersistTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: debounceNs)
            guard !Task.isCancelled, let self else { return }
            self.flushPendingIncrementalPersistence(sync: false)
        }
    }

    func flushPendingIncrementalPersistence(sync: Bool = false) {
        guard pendingIncrementalPersistCount > 0, let targetDir = pendingIncrementalPersistDir else {
            cancelPendingIncrementalPersistTimer()
            return
        }
        let needsEmbs = pendingIncrementalPersistNeedsEmbs
        cancelPendingIncrementalPersistTimer()

        let snap: (meta: FaceIndexMeta, matrix: [Float])? = lock.withLock {
            guard self.cacheDir == targetDir, let m = self.meta else { return nil }
            return (m, needsEmbs ? self.embsMatrix : [])
        }
        guard let snap else { return }

        if sync {
            persistQueue.sync {
                do {
                    if needsEmbs {
                        try Self.writeFullToDisk(dir: targetDir, meta: snap.meta, matrix: snap.matrix)
                    } else {
                        try Self.writeMetaOnlyToDisk(dir: targetDir, meta: snap.meta)
                    }
                } catch {
                    fputs("[FaceRecognitionEngine] sync flush failed: \(error.localizedDescription)\n", stderr)
                }
            }
        } else {
            enqueuePersist(dir: targetDir, meta: snap.meta, matrix: snap.matrix, writeEmbeddings: needsEmbs)
        }
    }

    /// Removes orphaned `face_crops/<row>.jpg` thumbnails left behind after row compaction or deletion.
    nonisolated private static func cleanupOrphanFaceCrops(in faceCropsDir: URL, validFaceCount: Int) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: faceCropsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in urls where url.pathExtension.lowercased() == "jpg" {
            let stem = url.deletingPathExtension().lastPathComponent
            if let rowIdx = Int(stem), rowIdx < 0 || rowIdx >= validFaceCount {
                try? fm.removeItem(at: url)
            }
        }
    }

    /// Removes orphaned `crops/<pid>.jpg` person cover thumbnails for person IDs no longer in `meta.people`.
    nonisolated private static func cleanupOrphanPersonCrops(in cropsDir: URL, validPersonIds: Set<String>) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: cropsDir,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else { return }
        for url in urls {
            let ext = url.pathExtension.lowercased()
            guard ext == "jpg" || ext == "webp" || ext == "png" else { continue }
            let pid = url.deletingPathExtension().lastPathComponent
            if !validPersonIds.contains(pid) {
                try? fm.removeItem(at: url)
            }
        }
    }

    private func enqueuePersist(dir: URL, meta: FaceIndexMeta, matrix: [Float], writeEmbeddings: Bool) {
        persistQueue.async {
            do {
                if writeEmbeddings {
                    try Self.writeFullToDisk(dir: dir, meta: meta, matrix: matrix)
                } else {
                    try Self.writeMetaOnlyToDisk(dir: dir, meta: meta)
                }
            } catch {
                fputs("[FaceRecognitionEngine] persist failed: \(error.localizedDescription)\n", stderr)
            }
        }
    }

    private func publishMeta(_ m: FaceIndexMeta, appState: AppState?) {
        people = m.people.sorted {
            if $0.n != $1.n { return $0.n > $1.n }
            return $0.seq < $1.seq
        }
        var activeFaces = 0
        var ignored = 0
        for f in m.faces {
            if f.ignored ?? false { ignored += 1 } else { activeFaces += 1 }
        }
        totalFaces = activeFaces
        ignoredFacesCount = ignored
        imagesWithFace = m.assign.values.filter { !$0.isEmpty }.count
        scannedItemsCount = m.items.count
        lastScannedAt = m.updatedAt > 0 ? m.updatedAt : nil
        activeModelId = m.modelId
        clusterThreshold = m.clusterThreshold
        minQuality = m.minQuality
        isLoaded = true

        // Offload merge-suggestion similarity computation off @MainActor so UI never stalls.
        mergeSuggestionGeneration &+= 1
        let gen = mergeSuggestionGeneration
        let (em, vh) = lock.withLock { (embsMatrix, faceVecIndex) }
        let visiblePersonIds: Set<String>? = appState.map { st in
            Set(visiblePeople(excludingHiddenItem: { st.isItemHiddenInLockedVault(itemId: $0) }).map(\.id))
        }
        mergeSuggestionTask?.cancel()
        mergeSuggestionTask = Task { @MainActor [weak self] in
            let computed = await Task.detached(priority: .utility) { () -> [FaceMergeSuggestion] in
                if let vh {
                    return FaceClustering.computeMergeSuggestions(meta: m, vecIndex: vh)
                }
                return FaceClustering.computeMergeSuggestions(meta: m, embs: em)
            }.value
            guard !Task.isCancelled, let self, self.mergeSuggestionGeneration == gen else { return }
            if let visiblePersonIds {
                self.mergeSuggestions = computed.filter {
                    visiblePersonIds.contains($0.pidA) && visiblePersonIds.contains($0.pidB)
                }
            } else {
                self.mergeSuggestions = computed
            }
        }

        if let appState, let lib = appState.libHandle {
            let rawMap = FaceClustering.buildLibraryPeopleMap(meta: m)
            let pMap = rawMap.filter { !appState.isItemHiddenInLockedVault(itemId: $0.key) }
            _ = lib.replacePeopleMap(pMap)
            if let qh = appState.queryHandle, let fDict = lib.queryFacetsDict(query: qh) {
                appState.currentFacets = QueryFacets(dict: fDict)
            }
            if case .person = appState.scope {
                appState.runQueryAndLayout()
            } else if appState.scope == .people {
                appState.objectWillChange.send()
            }
        }
    }

    private func ensureCoverCrop(pid: String, dir: URL) {
        let p = lock.withLock { meta?.people.first { $0.id == pid } }
        guard let p else { return }
        let cropsDir = dir.appendingPathComponent("crops", isDirectory: true)
        _ = TrovePaths.ensureDirectory(cropsDir)
        let src = dir.appendingPathComponent("face_crops/\(p.cover).jpg")
        let dst = cropsDir.appendingPathComponent("\(pid).jpg")
        if let data = try? Data(contentsOf: src) {
            try? data.write(to: dst, options: .atomic)
            PersonAvatarCache.shared.invalidate(path: dst.path)
        }
    }

    // MARK: - Disk I/O & Smooth Rust mmap VecIndex Migration

    /// Loads `index.json` + partitioned Rust mmap `TroveVecIndexHandle` (`STATE_DIR/facecache/<libKey>/vec/`),
    /// seamlessly migrating legacy float32 `embs.bin` on first open and dropping 500k Swift heap matrices.
    nonisolated static func loadOrMigrateV2FromDisk(
        dir: URL
    ) -> (meta: FaceIndexMeta, matrix: [Float], vecIndex: TroveVecIndexHandle?)? {
        let idxURL = dir.appendingPathComponent("index.json")
        let binURL = dir.appendingPathComponent("embs.bin")
        guard let data = try? Data(contentsOf: idxURL),
              var meta = try? JSONDecoder().decode(FaceIndexMeta.self, from: data),
              meta.v >= 2,
              meta.dim > 0
        else { return nil }

        var assignedMissingFids = false
        for idx in meta.faces.indices {
            if meta.faces[idx].fid == nil || meta.faces[idx].fid?.isEmpty == true {
                meta.faces[idx].fid = meta.faces[idx].resolvedFaceId(row: idx)
                assignedMissingFids = true
            }
        }

        let vecDir = TrovePaths.ensureDirectory(Self.vecDirectory(for: dir))
        if let vh = TroveVecIndexHandle(indexDir: vecDir.path, dim: UInt32(meta.dim)) {
            let alive = vh.stats()?.aliveCount ?? 0
            if alive > 0 || meta.faces.isEmpty {
                if assignedMissingFids {
                    try? Self.writeMetaOnlyToDisk(dir: dir, meta: meta)
                }
                return (meta, [], vh)
            }
            // One-time smooth migration from legacy float32 `embs.bin` into partitioned Rust mmap VecIndex.
            let totalRows = meta.faces.count + meta.people.count
            if totalRows > 0,
               let legacyMat = AICoreMLSupport.readEmbeddingMatrix(from: binURL, expectedFloats: totalRows * meta.dim)
            {
                Self.upsertFullMatrixToVecIndex(meta: meta, matrix: legacyMat, vecIndex: vh, compact: true)
                if (vh.stats()?.aliveCount ?? 0) > 0 {
                    try? Self.writeMetaOnlyToDisk(dir: dir, meta: meta)
                    try? FileManager.default.removeItem(at: binURL)
                    return (meta, [], vh)
                }
                return (meta, legacyMat, nil)
            }
            return (meta, [], vh)
        }

        // Legacy fallback when Rust VecIndex cannot be opened.
        guard let legacy = readV2FromDisk(dir: dir) else { return nil }
        return (legacy.meta, legacy.matrix, nil)
    }

    nonisolated static func readV2FromDisk(dir: URL) -> (meta: FaceIndexMeta, matrix: [Float])? {
        let idxURL = dir.appendingPathComponent("index.json")
        let binURL = dir.appendingPathComponent("embs.bin")
        guard let data = try? Data(contentsOf: idxURL),
              let meta = try? JSONDecoder().decode(FaceIndexMeta.self, from: data),
              meta.v >= 2,
              meta.dim > 0
        else { return nil }

        let totalRows = meta.faces.count + meta.people.count
        let mat: [Float]
        if totalRows > 0 {
            mat = AICoreMLSupport.readEmbeddingMatrix(from: binURL, expectedFloats: totalRows * meta.dim) ?? []
        } else {
            mat = []
        }
        return (meta, mat)
    }

    nonisolated static func writeMetaOnlyToDisk(dir: URL, meta: FaceIndexMeta) throws {
        try AICoreMLSupport.writeAtomicJSON(meta, to: dir.appendingPathComponent("index.json"))
    }

    nonisolated static func writeFullToDisk(dir: URL, meta: FaceIndexMeta, matrix: [Float]) throws {
        try AICoreMLSupport.writeEmbeddingMatrix(matrix, to: dir.appendingPathComponent("embs.bin"))
        try AICoreMLSupport.writeAtomicJSON(meta, to: dir.appendingPathComponent("index.json"))
    }
}
